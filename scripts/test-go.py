#!/usr/bin/env python3
"""Run real Go tests with bounded parallelism and per-package JSON timings.

On mini: python3 scripts/test-go.py --output /tmp/ikesu-test-results
During edits: python3 scripts/test-go.py --changed origin/main
Repeat changed tests: add --mode race --run REGEXP --repeat 10.
Unfiltered/full runs share ~/bench-terrace.noindex/.locks/test-go.lock.
Use --label TASK to identify the lock owner; --changed/--run selections stay light.
A host without ~/bench-terrace.noindex reports TEST_QUEUE no-lock-dir and stays unlocked.
"""
import argparse
import ctypes
import fcntl
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import shutil
import tempfile
import traceback
import uuid
import sys
import time


POLL_INTERVAL_SECONDS = 0.1
# A process that is already ending when its test ends is not a leftover.
LEFTOVER_GRACE_SECONDS = 3


class RunInterrupted(BaseException):
    """A signal ends the run. InterruptedError is an OSError: arriving while
    the process list is read, it was dropped with the unreadable processes."""


def ps(*arguments):
    """What ps says of one process, empty if it ended. The fixed language
    matters: a Japanese lstart has a field less."""
    return subprocess.run(['ps', *arguments], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          text=True, errors='replace', env=dict(os.environ, LC_ALL='C')).stdout


def start_time(pid):
    """The start of a process as exactly as the system knows it, or None.

    ps tells seconds, in which a PID could end and go to another process."""
    if sys.platform.startswith('linux'):
        try:
            # Clock ticks since boot; the name before it can hold spaces.
            return Path(f'/proc/{pid}/stat').read_text(errors='replace').rsplit(')', 1)[1].split()[19]
        except (OSError, IndexError):
            return None
    # CTL_KERN / KERN_PROC / KERN_PROC_PID: kinfo_proc begins with p_starttime.
    mib = (ctypes.c_int * 4)(1, 14, 1, pid)
    data = ctypes.create_string_buffer(1024)
    size = ctypes.c_size_t(len(data))
    if ctypes.CDLL(None).sysctl(mib, 4, data, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0 or size.value < 16:
        return None
    return f"{int.from_bytes(data.raw[:8], sys.byteorder)}.{int.from_bytes(data.raw[8:12], sys.byteorder):06}"


def list_processes():
    """{pid: (parent, state, start)} of this user, or an error.

    A list cut short would look like nothing left, so a failed ps or a line of
    another shape is never skipped."""
    result = subprocess.run(['ps', '-U', str(os.getuid()), '-o', 'pid=,ppid=,stat=,lstart='],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, env=dict(os.environ, LC_ALL='C'))
    rows = {}
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) != 8 or not (parts[0].isdigit() and parts[1].isdigit()):
            raise RuntimeError(f'cannot read the process list: unexpected line {line!r}')
        pid = int(parts[0])
        exact = start_time(pid)
        if exact is None:
            # Recorded without its start, a process would look like another
            # one the next time. One that ended meanwhile is no longer listed.
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            exact = start_time(pid)
            if exact is None:
                raise RuntimeError(f'cannot read the process list: no start time of process {pid}')
        rows[pid] = (int(parts[1]), parts[2], (*parts[3:], exact))
    if result.returncode != 0 or os.getpid() not in rows:
        raise RuntimeError(f'cannot read the process list: exit {result.returncode}, {len(rows)} lines, '
                           + result.stderr.strip()[:200])
    return rows


class ProcessEnvironment:
    def __init__(self):
        if sys.platform == 'darwin':
            self.libc = ctypes.CDLL(None, use_errno=True)
            self.libc.sysctl.argtypes = [ctypes.POINTER(ctypes.c_int), ctypes.c_uint,
                                        ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t),
                                        ctypes.c_void_p, ctypes.c_size_t]
            self.buffer = ctypes.create_string_buffer(os.sysconf('SC_ARG_MAX'))
        elif not sys.platform.startswith('linux'):
            raise RuntimeError('process environment inspection requires macOS or Linux')

    def read(self, pid):
        if sys.platform.startswith('linux'):
            data = Path(f'/proc/{pid}/environ').read_bytes()
        else:
            # CTL_KERN / KERN_PROCARGS2 from the Darwin sys/sysctl.h ABI.
            mib = (ctypes.c_int * 3)(1, 49, pid)
            size = ctypes.c_size_t(len(self.buffer))
            if self.libc.sysctl(mib, 3, self.buffer, ctypes.byref(size), None, 0) != 0:
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code))
            data = self.buffer.raw[:size.value]
            argc = int.from_bytes(data[:4], sys.byteorder)
            position = data.index(b'\0', 4) + 1  # executable path, then padding
            while position < len(data) and data[position] == 0:
                position += 1
            for _ in range(argc):
                position = data.index(b'\0', position) + 1
            data = data[position:]
        return dict(entry.split(b'=', 1) for entry in data.split(b'\0') if b'=' in entry)


class OwnedProcesses:
    """Track observed descendants and environment tokens without argv matching."""
    def __init__(self):
        self.before = {pid: row[2] for pid, row in list_processes().items()}
        self.root = Path(tempfile.mkdtemp(prefix='ikesu-test-run-', dir='/tmp')).resolve()
        self.token = uuid.uuid4().hex
        self.stopped = []
        self.environment_reader = ProcessEnvironment()
        self.identities, self.seen, self.candidates, self.unverified = {}, {}, {}, {}
        (self.root / 'tmp').mkdir()

    def unidentified(self):
        """Orphans that began during the run and carry no run's token.

        macOS hides the environment of its own programs (sleep, cat, sh), and
        a test may start a program with an environment of its own. Whose they
        are cannot be told once their parent ended. They may be another
        task's: they are listed, not stopped. One that shows this run's token
        after all is a leftover the cleanup could not read."""
        listed = []
        for pid, (parent, _, started) in list_processes().items():
            if parent != 1 or self.before.get(pid) == started or self.identities.get(pid) == started:
                continue
            try:
                token = self.environment_reader.read(pid).get(b'GO_TEST_RUN_OWNER')
            except (OSError, ValueError):
                token = None
            if token == self.token.encode():
                raise RuntimeError(f'a process of this run is still running: {pid}')
            command = ps('-p', str(pid), '-o', 'comm=').strip()
            if not command:
                try:
                    os.kill(pid, 0)
                except OSError:
                    continue
                command = '(unknown)'
            # launchd starts the system's own services at any time.
            if token is None and not command.startswith(('/System/', '/usr/libexec/')):
                listed.append(dict(pid=pid, started=list(started), executable=command))
        return listed

    def environment(self):
        return dict(os.environ, GO_TEST_RUN_OWNER=self.token,
                    TMPDIR=str(self.root / 'tmp'), GOTMPDIR=str(self.root / 'tmp'))

    def can_stop(self, pid, identity):
        if start_time(pid) != identity[-1]:
            return False
        try:
            token = self.environment_reader.read(pid).get(b'GO_TEST_RUN_OWNER')
        except (OSError, ValueError):
            token = None
        if token is not None and token != self.token.encode():
            return False
        return token == self.token.encode() or self.candidates.get(pid) == identity

    def scan(self, roots=()):
        rows, environments = list_processes(), {}
        for pid in rows:
            try:
                environments[pid] = self.environment_reader.read(pid)
            except (OSError, ValueError):
                pass
        # Processes this one started and has not waited for are always listed.
        unseen = set(roots) - set(rows)
        if unseen:
            raise RuntimeError(f'cannot read the process list: {len(rows)} usable lines, missing {sorted(unseen)}')
        owned = {pid for pid, env in environments.items()
                 if env.get(b'GO_TEST_RUN_OWNER') == self.token.encode()}
        # Retain observed PID/start-time pairs across parent exit. A different
        # readable token excludes a process even when ancestry was observed.
        candidates = set(owned) | {pid for pid in roots if pid in rows}
        candidates.update(pid for pid, identity in self.candidates.items()
                          if pid in rows and rows[pid][2] == identity)
        different = {pid for pid, env in environments.items()
                     if env.get(b'GO_TEST_RUN_OWNER') not in (None, self.token.encode())}
        while True:
            children = {pid for pid, row in rows.items() if row[0] in candidates - different}
            if children <= candidates:
                break
            candidates |= children
        owned |= candidates - different
        self.unverified = {}
        for pid in candidates:
            self.candidates[pid] = rows[pid][2]
            if pid not in owned and not rows[pid][1].startswith('Z'):
                self.unverified[pid] = dict(pid=pid, started=list(rows[pid][2]),
                                             reason='ownership environment token not verified')
        for pid in owned:
            row = rows[pid]
            self.identities[pid] = row[2]
            key = (pid, row[2])
            if key not in self.seen:
                executable = ps('-p', str(pid), '-o', 'comm=').strip()
                state = environments.get(pid, {}).get(b'IKESU_STATE_DIR')
                self.seen[key] = dict(pid=pid, started=list(row[2]), executable=executable,
                                      state_dir=os.fsdecode(state) if state else None)
        return {pid: rows[pid] for pid in owned}

    def cleanup(self, processes, grace=0):
        while time.monotonic() < grace and self.scan():
            time.sleep(POLL_INTERVAL_SECONDS)
        deadline = time.monotonic() + 10  # Existing server fixture shutdown limit.
        while True:
            live = self.scan([p.pid for p in processes if p.poll() is None])
            for pid, row in live.items():
                if row[1].startswith('Z'):
                    continue
                try:
                    command = ps('-p', str(pid), '-o', 'command=').strip()[:300]
                    # Recheck PID/start time and any readable token right
                    # before kill: nothing may run in between.
                    if self.can_stop(pid, row[2]):
                        os.kill(pid, signal.SIGKILL)
                        event = dict(pid=pid, started=list(row[2]), signal='SIGKILL', command=command,
                                     state_dir=self.seen[(pid, row[2])]['state_dir'],
                                     reason='owned-process cleanup', at=time.time())
                        self.stopped.append(event)
                        print('PROCESS_STOP=' + json.dumps(event), flush=True)
                except (OSError, ValueError):
                    pass
            for process in processes:
                if process.poll() is not None:
                    process.wait()
            remaining = self.scan()
            if not remaining:
                if self.unverified:
                    raise RuntimeError('unverified descendants were not stopped: ' + str(sorted(self.unverified)))
                shutil.rmtree(self.root)
                return []
            if time.monotonic() >= deadline:
                raise RuntimeError('owned processes remain: ' + str(sorted(remaining)))
            time.sleep(POLL_INTERVAL_SECONDS)


def changed_packages(base):
    paths = subprocess.check_output(['git', 'diff', '--name-only', base, '--'], text=True).splitlines()
    paths += subprocess.check_output(['git', 'ls-files', '--others', '--exclude-standard'], text=True).splitlines()
    if any(p in ('go.mod', 'go.sum') for p in paths):
        return ['./...']
    return sorted({'./' + str(Path(p).parent) for p in paths if p.endswith('.go')})


def summarize(path, mode, iteration):
    rows = []
    with path.open() as stream:
        for line in stream:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get('Action') in ('pass', 'fail', 'skip') and not row.get('Test'):
                rows.append(dict(mode=mode, iteration=iteration, package=row['Package'],
                                 status=row['Action'], elapsed=row.get('Elapsed', 0)))
    return rows


def is_heavy_run(packages, changed=None, selected_test=None):
    return any('...' in package or package in ('all', 'work', 'std', 'cmd') for package in packages) or not (changed or selected_test)


@contextmanager
def heavy_test_slot(path, worktree, label):
    """One host-wide flock; descriptors are never inherited by Go children."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    owner_path = path.with_name(path.name + '.owner.json')
    started = time.monotonic()
    with path.open('a+') as lock:
        previous_owner = None
        while True:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                try:
                    owner = json.loads(owner_path.read_text())
                except (FileNotFoundError, ValueError):
                    owner = dict(worktree='initializing', label='initializing', started_at='initializing')
                if owner != previous_owner:
                    print('TEST_QUEUE waiting ' + json.dumps(owner, ensure_ascii=False), flush=True)
                    previous_owner = owner
                time.sleep(POLL_INTERVAL_SECONDS)
        owner = dict(pid=os.getpid(), worktree=str(worktree), label=label,
                     started_at=datetime.now(timezone.utc).isoformat(timespec='seconds'))
        # Atomic publication keeps waiters from reading a half-written record.
        temporary = owner_path.with_name(owner_path.name + '.' + str(os.getpid()))
        try:
            temporary.write_text(json.dumps(owner, ensure_ascii=False) + '\n')
            temporary.replace(owner_path)
            waited = time.monotonic() - started
            print('TEST_QUEUE acquired ' + json.dumps(dict(owner, waited_seconds=waited), ensure_ascii=False), flush=True)
            yield waited
        finally:
            temporary.unlink(missing_ok=True)
            try:
                if json.loads(owner_path.read_text()).get('pid') == os.getpid():
                    owner_path.unlink()
            except (FileNotFoundError, ValueError):
                pass
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('packages', nargs='*')
    parser.add_argument('--changed', metavar='BASE')
    parser.add_argument('--label', help='label shown to other worktrees waiting for heavy tests')
    parser.add_argument('--mode', choices=['both', 'normal', 'race'], default='both')
    parser.add_argument('-p', '--packages-at-once', type=int, default=4)
    parser.add_argument('--parallel', type=int, default=4)
    parser.add_argument('--gomaxprocs', type=int, default=2)
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--run')
    parser.add_argument('--output', type=Path, default=Path('.artifacts/go-tests'))
    # Repository policy: 2 min/package and 10 min/full are targets; stop at 2x.
    parser.add_argument('--package-timeout', default='4m')
    parser.add_argument('--total-timeout', type=float, default=1200)
    args = parser.parse_args()
    if min(args.packages_at_once, args.parallel, args.gomaxprocs, args.repeat) < 1:
        parser.error('parallelism and repeat must be positive')
    os.chdir(Path(__file__).resolve().parent.parent)
    packages = args.packages or (changed_packages(args.changed) if args.changed else ['./...'])
    if not packages:
        print('No changed Go packages.')
        return 0
    label = args.label or str(args.output)
    lock_root = Path.home() / 'bench-terrace.noindex'
    slot = nullcontext(0.0)
    if is_heavy_run(packages, args.changed, args.run):
        if lock_root.is_dir():
            slot = heavy_test_slot(lock_root / '.locks/test-go.lock', Path.cwd(), label)
        else:
            print('TEST_QUEUE no-lock-dir ' + str(lock_root), flush=True)
    with slot as queue_wait:
        return run_tests(args, packages, queue_wait)


def run_tests(args, packages, queue_wait):
    args.output.mkdir(parents=True, exist_ok=True)
    modes = ['normal', 'race'] if args.mode == 'both' else [args.mode]
    baseline = len(list_processes())
    # Explicit resource budget: 32 child processes per concurrently running test.
    requested = baseline + 32 * len(modes) * args.packages_at_once * args.parallel
    soft, hard = resource.getrlimit(resource.RLIMIT_NPROC)
    cap = requested if hard == resource.RLIM_INFINITY else min(requested, hard)
    resource.setrlimit(resource.RLIMIT_NPROC, (cap, hard))
    print(f'packages={packages} process_baseline={baseline} process_limit={cap}', flush=True)
    owner = OwnedProcesses()
    processes, results, timings, errors = [], [], [], []
    print("OWNERSHIP_ROOT=" + str(owner.root), flush=True)
    started = time.monotonic()
    def interrupted(signum, frame):
        raise RunInterrupted(f'signal {signum}')
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, interrupted)
    try:
        for iteration in range(1, args.repeat + 1):
            active, logs, reported = [], [], set()
            for mode in modes:
                path = args.output / f'{iteration:02}-{mode}.jsonl'
                command = ['go', 'test', '-json', '-count=1', '-p', str(args.packages_at_once),
                           '-parallel', str(args.parallel), '-timeout', args.package_timeout]
                if mode == 'race':
                    command.append('-race')
                if args.run:
                    command += ['-run', args.run]
                command += packages
                env = dict(owner.environment(), GOMAXPROCS=str(args.gomaxprocs))
                with path.open('w') as log:
                    process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)
                processes.append(process)
                active.append(process)
                logs.append((mode, path))
                owner.scan([process.pid])
            while any(process.poll() is None for process in active):
                owner.scan([process.pid for process in active if process.poll() is None])
                (args.output / 'processes.json').write_text(json.dumps(dict(ownership_root=str(owner.root), owned_processes=list(owner.seen.values())), indent=2) + '\n')
                # A failing mode must not kill a still-running sibling. Both
                # results remain independently observable until their own caps.
                for process, (mode, _) in zip(active, logs):
                    code = process.poll()
                    if code is not None and mode not in reported:
                        reported.add(mode)
                        print('MODE_EXIT=' + json.dumps(dict(mode=mode, exit=code)), flush=True)
                if time.monotonic() - started >= args.total_timeout:
                    raise TimeoutError(f'total timeout {args.total_timeout}s')
                time.sleep(POLL_INTERVAL_SECONDS)
            for process, (mode, path) in zip(active, logs):
                code = process.wait()
                results.append(dict(mode=mode, iteration=iteration, exit=code, log=str(path)))
                timings += summarize(path, mode, iteration)
            if any(process.returncode != 0 for process in active):
                raise RuntimeError('go test failed: ' + str([p.returncode for p in active]))
    except BaseException as error:
        errors.append(dict(type=type(error).__name__, message=str(error), traceback=traceback.format_exc()))
    finally:
        remaining = None
        def interrupted_during_cleanup(signum, frame):
            errors.append(dict(type='InterruptedError', message=f'signal {signum} during cleanup',
                               traceback=f'InterruptedError: signal {signum} during cleanup'))
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, interrupted_during_cleanup)
        completed = not errors and all(process.poll() is not None for process in processes)
        try:
            remaining = owner.cleanup(processes, time.monotonic() + LEFTOVER_GRACE_SECONDS if completed else 0)
            if completed and owner.stopped:
                raise RuntimeError(f'tests left {len(owner.stopped)} processes running: '
                                   + '; '.join(event['command'] for event in owner.stopped))
        except BaseException as error:
            errors.append(dict(type=type(error).__name__, message=str(error), traceback=traceback.format_exc()))
    unidentified, unidentified_count = [], 'unreadable'
    try:
        unidentified = owner.unidentified()
        unidentified_count = len(unidentified)
    except (OSError, RuntimeError) as error:
        errors.append(dict(type=type(error).__name__, message=str(error), traceback=traceback.format_exc()))
    elapsed = time.monotonic() - started
    summary = dict(elapsed_seconds=elapsed, queue_wait_seconds=queue_wait, process_baseline=baseline, process_limit=cap,
                   configuration=dict(modes=modes, packages_at_once=args.packages_at_once,
                                      tests_at_once=args.parallel, gomaxprocs=args.gomaxprocs,
                                      package_timeout=args.package_timeout, total_timeout=args.total_timeout),
                   results=results, packages=timings, errors=errors,
                   owned_processes=list(owner.seen.values()), stopped_processes=owner.stopped, remaining_processes=remaining, unverified_processes=list(owner.unverified.values()),
                   unidentified_processes=unidentified,
                   ownership_root=str(owner.root))
    try:
        (args.output / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
        print('mode\titeration\tpackage\tstatus\tseconds')
        for row in sorted(timings, key=lambda r: -r['elapsed']):
            print('{mode}\t{iteration}\t{package}\t{status}\t{elapsed:.3f}'.format(**row))
    except BaseException as error:
        errors.append(dict(type=type(error).__name__, message=str(error), traceback=traceback.format_exc()))
    for error in errors:
        print(error['traceback'], file=sys.stderr)
    print(f'LEFTOVERS stopped={len(owner.stopped)} unidentified={unidentified_count}', flush=True)
    print('LEFTOVERS_LIMIT 確かめられない種類があります: OS 付属のプログラム（sleep など）や、環境変数を渡さずに起動した物は、親が先に終わると、'
          'このテストの物か分かりません。unidentified は、その候補の数です（止めていません）。', flush=True)
    for item in unidentified[:20]:
        print('UNIDENTIFIED=' + json.dumps(item), flush=True)
    if len(unidentified) > 20:
        print(f'UNIDENTIFIED ほか {len(unidentified) - 20} 件は {args.output}/summary.json', flush=True)
    print('RUN_SUMMARY=' + json.dumps(dict(summary, unidentified_processes=unidentified_count)), flush=True)
    print(f'TOTAL_SECONDS={elapsed:.3f}', flush=True)
    return int(bool(errors) or any(r['exit'] != 0 for r in results))


if __name__ == '__main__':
    sys.exit(main())
