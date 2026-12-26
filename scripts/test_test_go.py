#!/usr/bin/env python3
"""Integration tests for the runner: real Go E2E, real independent server."""
import importlib.util
import json
import os
from pathlib import Path
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('test_go', ROOT / 'scripts/test-go.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def rpc(state, method='ping'):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(1)
        connection.connect(str(Path(state) / 'e2e' / 'ikesu.sock'))
        connection.sendall((json.dumps(dict(id='runner-proof', method=method, params={})) + '\n').encode())
        return json.loads(connection.makefile('rb').readline())


class RunnerCleanup(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixture = tempfile.TemporaryDirectory(prefix='ikesu-runner-proof-', dir='/tmp')
        cls.root = Path(cls.fixture.name)
        cls.binary = cls.root / 'ikesu'
        subprocess.run(['go', 'build', '-o', str(cls.binary), './cmd/ikesu'], cwd=ROOT, check=True)
        home = cls.root / 'home'
        home.mkdir()
        config = cls.root / 'config.toml'
        config.write_text('onboarding=false\n[session]\nresume_agents_on_restore=false\n')
        cls.state = cls.root / 'foreign'
        env = dict(os.environ, HOME=str(home), IKESU_STATE_DIR=str(cls.state),
                   IKESU_CONFIG=str(config), SHELL='/bin/sh')
        cls.log = (cls.root / 'foreign.log').open('w')
        cls.foreign = subprocess.Popen([str(cls.binary), '--session', 'e2e', 'server'], env=env,
                                       stdout=cls.log, stderr=cls.log)
        cls.addClassCleanup(cls.stop_foreign)
        deadline = time.monotonic() + 10
        while True:
            try:
                response = rpc(cls.state)
                if response.get('result', {}).get('type') == 'pong':
                    break
            except (OSError, ValueError):
                pass
            if time.monotonic() >= deadline:
                raise RuntimeError('independent server did not start')
            time.sleep(0.05)

    @classmethod
    def stop_foreign(cls):
        try:
            rpc(cls.state, 'server.stop')
            cls.foreign.wait(timeout=10)
        finally:
            if cls.foreign.poll() is None:
                cls.foreign.kill()
                cls.foreign.wait()
            cls.log.close()
            cls.fixture.cleanup()

    def exercise(self, name, extra, wait_for_server=False, interrupt=False, log_directory=False, success=False):
        output = self.root / name
        output.mkdir()
        if log_directory:
            (output / '01-race.jsonl').mkdir()
        # Several handoffs in a row outlast every limit below; one alone does
        # not on a fast machine.
        test_name = '^TestLastPaneExitFinalWorkspaceShowsHomeWithViewers$' if success else '^Test(LiveHandoff|GuardHandoff|Jobs)'
        command = [sys.executable, 'scripts/test-go.py', '--output', str(output),
                   '--run', test_name,
                   '--mode', 'both' if log_directory else 'normal',
                   '--parallel', '1', '-p', '1', './tests/e2e'] + extra
        with (output / 'runner.log').open('w') as log:
            process = subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.addCleanup(lambda: process.wait() if process.poll() is not None else (process.terminate(), process.wait(timeout=15)))
            first = process.stdout.readline()
            log.write(first)
            while first and not first.startswith('OWNERSHIP_ROOT='):
                first = process.stdout.readline()
                log.write(first)
            self.assertTrue(first.startswith('OWNERSHIP_ROOT='), first)
            # Keep reading: the summary can be longer than the pipe holds.
            rest = []
            reader = threading.Thread(target=lambda: rest.append(process.stdout.read()), daemon=True)
            reader.start()
            ownership_root = Path(first.strip().split('=', 1)[1])
            watched = ownership_root / 'unrelated-reader.log'
            watched.write_text('unrelated reader must survive\n')
            tail = subprocess.Popen(['tail', '-f', str(watched)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            self.addCleanup(lambda: tail.wait() if tail.poll() is not None else (tail.terminate(), tail.wait()))
            self.assertIsNone(process.poll(), 'runner finished before unrelated reader was started')
            if wait_for_server:
                deadline = time.monotonic() + 30
                observed = False
                while process.poll() is None and time.monotonic() < deadline:
                    try:
                        seen = json.loads((output / 'processes.json').read_text())['owned_processes']
                    except (OSError, ValueError):
                        seen = []
                    for item in seen:
                        if item['state_dir'] and item['state_dir'] != str(self.state):
                            try:
                                if rpc(item['state_dir']).get('result', {}).get('type') == 'pong':
                                    observed = True
                                    break
                            except (OSError, ValueError):
                                pass
                    if observed:
                        break
                    time.sleep(0.05)
                if not observed:
                    process.terminate()
                    process.wait(timeout=15)
                self.assertTrue(observed, (output / 'runner.log').read_text())
            if interrupt:
                process.send_signal(signal.SIGTERM)
            code = process.wait(timeout=60)
            reader.join()
            log.write(rest[0])
            process.stdout.close()
        self.assertTrue((output / 'summary.json').exists(), rest[0][-3000:])
        summary = json.loads((output / 'summary.json').read_text())
        self.assertEqual(code, 0) if success else self.assertNotEqual(code, 0)
        self.assertFalse(summary['errors']) if success else self.assertTrue(summary['errors'])
        self.assertEqual(summary['unverified_processes'], [])
        self.assertIsNone(tail.poll(), 'unrelated reader of the same temporary path was killed')
        self.assertEqual(summary['remaining_processes'], [])
        self.assertFalse(Path(summary['ownership_root']).exists())
        self.assertTrue(summary['owned_processes'])
        self.assertIsNone(self.foreign.poll(), 'unrelated session stopped')
        self.assertEqual(rpc(self.state)['result']['type'], 'pong')
        # Revalidate retained PID identities after the wrapper itself exited.
        owner = runner.OwnedProcesses()
        try:
            owner.candidates = {item['pid']: tuple(item['started']) for item in summary['owned_processes']}
            self.assertEqual(owner.scan(), {})
            self.assertEqual(owner.unverified, {})
        finally:
            owner.cleanup([])
        report = dict(case=name, exit=code, observed_real_e2e=wait_for_server,
                      owned_count=len(summary['owned_processes']), remaining=0,
                      unrelated_server_alive=True, unrelated_tail_alive=tail.poll() is None,
                      watched_path=str(watched), tail_pid=tail.pid, errors=summary['errors'])
        print('CASE_RESULT=' + json.dumps(report), flush=True)
        if log_directory:
            self.assertEqual(summary['errors'][0]['type'], 'IsADirectoryError')
        return summary

    def test_different_token_excludes_observed_descendant(self):
        owner = runner.OwnedProcesses()
        process = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'],
                                   env=dict(os.environ, GO_TEST_RUN_OWNER='different-run'))
        try:
            self.assertNotIn(process.pid, owner.scan([process.pid]))
            with self.assertRaisesRegex(RuntimeError, 'unverified descendants'):
                owner.cleanup([])
            self.assertIsNone(process.poll(), 'a different environment token was ignored')
            print('DIFFERENT_TOKEN_RESULT=not_stopped', flush=True)
        finally:
            process.terminate()
            process.wait()
            owner.candidates.clear()
            owner.cleanup([])

    def test_normal_completion(self):
        self.exercise('normal', [], success=True)

    def test_package_timeout(self):
        self.exercise('package-timeout', ['--package-timeout', '5s'], wait_for_server=True)

    def test_total_timeout(self):
        self.exercise('total-timeout', ['--total-timeout', '15'], wait_for_server=True)

    def test_interrupt(self):
        self.exercise('interrupt', [], wait_for_server=True, interrupt=True)

    def test_second_log_open_exception(self):
        self.exercise('log-directory', [], log_directory=True)


class RunnerLeftovers(unittest.TestCase):
    """The runner must see leftovers whatever language ps answers in."""

    def run_with(self, body, **environment):
        temporary = tempfile.TemporaryDirectory(prefix='ikesu-leftover-proof-', dir='/tmp')
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / 'scripts').mkdir()
        shutil.copy2(ROOT / 'scripts/test-go.py', root / 'scripts/test-go.py')
        (root / 'go.mod').write_text('module leftoverproof\n\ngo 1.25\n')
        (root / 'proof_test.go').write_text('package proof\nimport ("os"; "os/exec"; "strconv"; "syscall"; "testing"; "time")\n'
                                            'func TestLeftover(t *testing.T) { n, _ := strconv.Atoi(os.Getenv("LEFTOVER")); time.Sleep(time.Duration(n)*time.Second) }\n'
                                            'func TestProof(t *testing.T) {\n' + body + '\n}\n')
        env = dict(os.environ, LANG='ja_JP.UTF-8', PROOF_PID=str(root / 'pid'), **environment)
        env.pop('LC_ALL', None)
        result = subprocess.run([sys.executable, str(root / 'scripts/test-go.py'), '--mode', 'normal', '--label', 'leftover-proof',
                                 '--run', 'TestProof', '--output', str(root / 'results'), '.'], cwd=root, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
        return result, json.loads((root / 'results/summary.json').read_text()), root / 'pid'

    # Like a leftover ikesu server: its own session, and its parent is gone.
    # (macOS hides the environment of its own programs, such as sleep; those
    # are found only while their parent is still seen.)
    LEAVE = ('c := exec.Command(os.Args[0], "-test.run=^TestLeftover$"); c.Env = append(os.Environ(), "LEFTOVER="+os.Getenv("PROOF_SECONDS"))\n'
             'c.SysProcAttr = &syscall.SysProcAttr{Setsid: true}\n'
             'if err := c.Start(); err != nil { t.Fatal(err) }\n'
             'if err := os.WriteFile(os.Getenv("PROOF_PID"), []byte(strconv.Itoa(c.Process.Pid)), 0600); err != nil { t.Fatal(err) }\n')

    def check_left(self, body):
        result, summary, pid_file = self.run_with(body, PROOF_SECONDS='347')
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertEqual(len(summary['stopped_processes']), 1, result.stdout)
        self.assertIn('-test.run=^TestLeftover$', summary['stopped_processes'][0]['command'])
        self.assertEqual(summary['remaining_processes'], [])
        with self.assertRaises(ProcessLookupError):
            os.kill(int(pid_file.read_text()), 0)
        return summary

    def test_passing_test_that_leaves_a_process_fails_the_run(self):
        summary = self.check_left(self.LEAVE)
        self.assertRegex(summary['errors'][0]['message'], r'tests left 1 processes running: .*TestLeftover')

    def test_failing_test_leaves_nothing_behind(self):
        self.check_left(self.LEAVE + 't.Fatal("intentional failure")')

    def test_process_that_ends_by_itself_is_no_leftover(self):
        result, summary, _ = self.run_with(self.LEAVE, PROOF_SECONDS='1')
        self.assertEqual((result.returncode, summary['stopped_processes']), (0, []), result.stdout)
        self.assertGreater(len(summary['owned_processes']), 0, 'the runner did not even see go test')

    @unittest.skipUnless(sys.platform == 'darwin', 'only macOS hides the environment of its programs')
    def test_programs_of_the_system_are_named_when_they_cannot_be_checked(self):
        body = ('c := exec.Command("sleep", "9"); c.SysProcAttr = &syscall.SysProcAttr{Setsid: true}\n'
                'if err := c.Start(); err != nil { t.Fatal(err) }\n'
                'if err := os.WriteFile(os.Getenv("PROOF_PID"), []byte(strconv.Itoa(c.Process.Pid)), 0600); err != nil { t.Fatal(err) }\n')
        result, summary, pid_file = self.run_with(body)
        pid = int(pid_file.read_text())
        self.assertIn('確かめられない種類があります', result.stdout)
        stopped = [event['pid'] for event in summary['stopped_processes']]
        if pid not in stopped:  # found when its parent was still seen
            self.assertIn(pid, [item['pid'] for item in summary['unidentified_processes']], result.stdout)
            os.kill(pid, 0)  # listed, not stopped

    def test_interrupt_while_reading_processes_is_not_dropped(self):
        owner = runner.OwnedProcesses()
        self.addCleanup(shutil.rmtree, owner.root)
        original = owner.environment_reader.read

        def interrupted(pid):
            owner.environment_reader.read = original
            raise runner.RunInterrupted('signal 15')
        owner.environment_reader.read = interrupted
        with self.assertRaises(runner.RunInterrupted):
            owner.scan()
        self.assertFalse(issubclass(runner.RunInterrupted, Exception))

    def test_unreadable_process_list_is_not_an_empty_one(self):
        owner = runner.OwnedProcesses()
        self.addCleanup(shutil.rmtree, owner.root)
        me = f'{os.getpid()} 1 S Sat Dec 26 14:52:25 2026\n'
        original = runner.subprocess.run
        self.addCleanup(setattr, runner.subprocess, 'run', original)
        for output, code in ((me + '1 0 S 土 12/26 14:52:25 2026\n', 0), (me + '77 1 S\n', 0),
                             (me, 1), ('', 0), ('1 0 S Sat Dec 26 14:52:25 2026\n', 0)):
            with self.subTest(output=output, code=code):
                runner.subprocess.run = lambda *arguments, **options: subprocess.CompletedProcess(arguments, code, output, '')
                with self.assertRaisesRegex(RuntimeError, 'cannot read the process list'):
                    owner.cleanup([])
                with self.assertRaisesRegex(RuntimeError, 'cannot read the process list'):
                    owner.unidentified()
        runner.subprocess.run = lambda *arguments, **options: subprocess.CompletedProcess(arguments, 0, me, '')
        with self.assertRaisesRegex(RuntimeError, 'cannot read the process list'):
            owner.scan([os.getpid() + 1])

    def test_nothing_runs_between_the_last_check_and_the_kill(self):
        owner = runner.OwnedProcesses()
        process = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], env=owner.environment())
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        steps, ps, can_stop, kill = [], runner.ps, owner.can_stop, os.kill
        for target, name, value in ((runner, 'ps', ps), (runner.os, 'kill', kill)):
            self.addCleanup(setattr, target, name, value)
        runner.ps = lambda *arguments: (steps.append('ps'), ps(*arguments))[1]

        def checked(*arguments):
            answer = can_stop(*arguments)
            steps.append('checked')
            return answer
        owner.can_stop = checked
        runner.os.kill = lambda pid, number: (number and steps.append('kill'), kill(pid, number))[1]
        owner.cleanup([process])
        self.assertEqual(steps[steps.index('kill') - 1], 'checked', steps)

    def test_orphan_without_the_token_is_listed(self):
        owner = runner.OwnedProcesses()
        self.addCleanup(shutil.rmtree, owner.root)
        # Its parent ends at once and it gets an environment of its own. It
        # lives until this end of its input closes: nobody has to signal it.
        code = ('import subprocess, sys; print(subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], '
                'env={"PATH": "/usr/bin:/bin"}, start_new_session=True, stdout=subprocess.DEVNULL).pid)')
        source, sink = os.pipe()
        with open(sink, 'w'):
            with open(source) as alive:
                pid = int(subprocess.run([sys.executable, '-c', code], stdin=alive, stdout=subprocess.PIPE,
                                         check=True, text=True).stdout)
            if runner.list_processes()[pid][0] != 1:
                self.skipTest('orphans of this machine go to another process than 1')
            self.assertIn(pid, [item['pid'] for item in owner.unidentified()])
            original = runner.ps
            self.addCleanup(setattr, runner, 'ps', original)
            runner.ps = lambda *arguments: ''
            self.assertIn((pid, '(unknown)'), [(item['pid'], item['executable']) for item in owner.unidentified()])

    def test_start_time_missed_once_does_not_change_a_process(self):
        owner = runner.OwnedProcesses()
        process = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], env=owner.environment())
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        original, missed = runner.start_time, []
        self.addCleanup(setattr, runner, 'start_time', original)

        def once(pid):
            if pid == process.pid and not missed:
                missed.append(pid)
                return None
            return original(pid)
        runner.start_time = once
        first = runner.list_processes()[process.pid]
        self.assertEqual((missed, first[2]), ([process.pid], runner.list_processes()[process.pid][2]))
        runner.start_time = lambda pid: None if pid == process.pid else original(pid)
        with self.assertRaisesRegex(RuntimeError, 'no start time of process'):
            runner.list_processes()
        runner.start_time = original
        began = time.monotonic()
        owner.cleanup([process])
        self.assertLess(time.monotonic() - began, 5)
        self.assertEqual([event['pid'] for event in owner.stopped], [process.pid])

    def test_ended_process_keeps_its_start_time_until_it_is_waited_for(self):
        process = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
        running = runner.start_time(process.pid)
        process.kill()
        deadline = time.monotonic() + 5
        while not runner.list_processes()[process.pid][1].startswith('Z'):
            self.assertLess(time.monotonic(), deadline)
        self.assertEqual(runner.start_time(process.pid), running)
        process.wait()
        self.assertIsNone(runner.start_time(process.pid))
        self.assertNotIn(process.pid, runner.list_processes())

    def test_reused_pid_is_not_stopped(self):
        # A process of this run ended, and in the same second its PID went to
        # another task's process, which carries no token.
        owner = runner.OwnedProcesses()
        source, sink = os.pipe()
        with open(sink, 'w'):
            with open(source) as alive:
                other = subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'], stdin=alive,
                                         env={'PATH': '/usr/bin:/bin'})
            now = runner.list_processes()[other.pid][2]
            seen = now[:5] + ('1.000000',) * (len(now) - 5)
            owner.candidates[other.pid] = owner.identities[other.pid] = seen
            self.assertFalse(owner.can_stop(other.pid, seen))
            owner.cleanup([])
            self.assertEqual(owner.stopped, [])
            self.assertIsNone(other.poll())
        self.assertEqual(other.wait(), 0, 'it did not end by itself')

    def test_orphan_test_signals_no_saved_pid(self):
        # The orphan can end and its PID can go to another task's process.
        sent, kill = [], os.kill
        self.addCleanup(setattr, os, 'kill', kill)

        def watched(pid, number):
            if number != 0:
                sent.append((pid, number))
            kill(pid, number)
        os.kill = watched
        result = unittest.TestResult()
        RunnerLeftovers('test_orphan_without_the_token_is_listed').run(result)
        self.assertTrue(result.wasSuccessful(), result.failures + result.errors)
        self.assertEqual(sent, [])

    def test_own_process_seen_only_at_the_end_is_an_error(self):
        owner = runner.OwnedProcesses()
        self.addCleanup(shutil.rmtree, owner.root)
        original = runner.list_processes
        self.addCleanup(setattr, runner, 'list_processes', original)
        started = ('Sat', 'Dec', '26', '14:52:25', '2026')
        runner.list_processes = lambda: {os.getpid(): (0, 'S', ('me',)), 77: (1, 'S', started)}
        for token, answer in ((owner.token, None), ('another-run', [])):
            owner.environment_reader.read = lambda pid: {b'GO_TEST_RUN_OWNER': token.encode()}
            if answer is None:
                with self.assertRaisesRegex(RuntimeError, 'still running: 77'):
                    owner.unidentified()
            else:
                runner_ps, runner.ps = runner.ps, lambda *arguments: '/tmp/program'
                self.addCleanup(setattr, runner, 'ps', runner_ps)
                self.assertEqual(owner.unidentified(), answer)


class RunnerModeIsolation(unittest.TestCase):
    def test_failed_normal_mode_does_not_kill_race_mode(self):
        with tempfile.TemporaryDirectory(prefix='ikesu-mode-proof-', dir='/tmp') as temporary:
            root = Path(temporary)
            (root / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/test-go.py', root / 'scripts/test-go.py')
            (root / 'go.mod').write_text('module runnerproof\n\ngo 1.25\n')
            (root / 'race.go').write_text('//go:build race\n\npackage proof\nconst raceMode = true\n')
            (root / 'normal.go').write_text('//go:build !race\n\npackage proof\nconst raceMode = false\n')
            (root / 'proof_test.go').write_text(r'''package proof
import ("os"; "path/filepath"; "testing"; "time")
func wait(t *testing.T, name string) {
 t.Helper()
 deadline := time.Now().Add(20*time.Second)
 for { if _,err := os.Stat(name); err == nil { return }
  if time.Now().After(deadline) { t.Fatal("gate not released", name) }
  time.Sleep(time.Millisecond)
 }
}
func TestModes(t *testing.T) {
 root := os.Getenv("RUNNER_PROOF_GATE")
 if !raceMode { wait(t, filepath.Join(root,"race-started")); t.Fatal("intentional normal-mode failure") }
 if err := os.WriteFile(filepath.Join(root,"race-started"),[]byte("started"),0600); err != nil { t.Fatal(err) }
 wait(t, filepath.Join(root,"release"))
}
''')
            output = root / 'results'
            command = [sys.executable, str(root / 'scripts/test-go.py'), '--mode', 'both',
                       '--package-timeout', '30s', '--total-timeout', '60', '--output', str(output)]
            process = subprocess.Popen(command, cwd=root, env=dict(os.environ, RUNNER_PROOF_GATE=str(root)),
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            try:
                transcript = []
                for line in process.stdout:
                    transcript.append(line)
                    if line.startswith('MODE_EXIT='):
                        mode = json.loads(line.split('=',1)[1])
                        if mode == dict(mode='normal', exit=1):
                            (root / 'release').write_text('normal exit observed by runner')
                code = process.wait(timeout=60)
                summary = json.loads((output / 'summary.json').read_text())
                self.assertEqual(code, 1, ''.join(transcript))
                self.assertEqual([(row['mode'], row['exit']) for row in summary['results']],
                                 [('normal',1),('race',0)], ''.join(transcript))
                self.assertEqual(summary['remaining_processes'], [])
                self.assertEqual(summary['stopped_processes'], [])
                print('MODE_ISOLATION_RESULT=normal_failed_race_completed', flush=True)
            finally:
                process.stdout.close()
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=15)


if __name__ == '__main__':
    unittest.main(verbosity=2)
