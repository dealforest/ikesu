#!/usr/bin/env python3
"""durations.py の試験。実物の swift test の出力の形（Test Case の行・Executed の行）と、
go test -json の形を使い、落ちた・飛ばした・0 件・終わっていない、の4つを見分けることと、
時間の判定（一覧・標準の上限・--record-only・--strict）を確かめる。"""

import os
import sys
import tempfile
import textwrap
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import durations  # noqa: E402


def swift_log(*lines):
    return "\n".join(textwrap.dedent(l) for l in lines) + "\n"


OK_LOG = swift_log(
    "Test Suite 'All tests' started at 2026-12-26 10:00:00.000.",
    "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' started.",
    "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' passed (0.002 seconds).",
    "Test Case '-[IkesuProtocolTests.B64Tests testSlow]' started.",
    "Test Case '-[IkesuProtocolTests.B64Tests testSlow]' passed (7.500 seconds).",
    "Test Suite 'B64Tests' passed at 2026-12-26 10:00:08.000.",
    "\t Executed 2 tests, with 0 failures (0 unexpected) in 7.502 (7.503) seconds",
    "Test Suite 'All tests' passed at 2026-12-26 10:00:08.001.",
    "\t Executed 2 tests, with 0 failures (0 unexpected) in 7.502 (7.504) seconds",
)


class SwiftLogReadingTests(unittest.TestCase):
    def test_passed_log_reads_every_duration(self):
        r = durations.read_swift_log(OK_LOG)
        self.assertEqual(r["failed"], [])
        self.assertEqual(r["skipped"], [])
        self.assertFalse(r["unfinished"])
        self.assertEqual(r["ran"], 2)
        self.assertAlmostEqual(r["durations"]["IkesuProtocolTests.B64Tests/testSlow"], 7.5)
        self.assertAlmostEqual(r["durations"]["IkesuProtocolTests.B64Tests/testEncode"], 0.002)

    def test_failed_test_is_reported(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testBad]' started.",
            "/x/B64Tests.swift:10: error: -[IkesuProtocolTests.B64Tests testBad] : XCTAssertEqual failed",
            "Test Case '-[IkesuProtocolTests.B64Tests testBad]' failed (0.001 seconds).",
            "\t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.002) seconds",
        )
        r = durations.read_swift_log(log)
        self.assertEqual(r["failed"], ["IkesuProtocolTests.B64Tests/testBad"])

    def test_skipped_test_is_counted_with_singular_summary(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testSkip]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testSkip]' skipped (0.000 seconds).",
            "Test Case '-[IkesuProtocolTests.B64Tests testOk]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testOk]' passed (0.001 seconds).",
            "\t Executed 2 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.001 (0.002) seconds",
        )
        r = durations.read_swift_log(log)
        self.assertEqual(r["skipped"], ["IkesuProtocolTests.B64Tests/testSkip"])
        self.assertFalse(r["unfinished"])

    def test_zero_tests_is_not_unfinished_but_runs_zero(self):
        log = swift_log(
            "Test Suite 'All tests' passed at 2026-12-26 10:00:00.000.",
            "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds",
        )
        r = durations.read_swift_log(log)
        self.assertEqual(r["ran"], 0)
        self.assertFalse(r["unfinished"])

    def test_no_matching_tests_warning_is_zero_run_not_unfinished(self):
        """試験の関数が1つも無い（または --skip で全部外れた）時の swift test の出力。終わっている。"""
        log = swift_log("warning: No matching test cases were run")
        r = durations.read_swift_log(log)
        self.assertEqual(r["ran"], 0)
        self.assertFalse(r["unfinished"])

    def test_cut_off_log_without_executed_line_is_still_unfinished(self):
        """試験が途中で切れた出力には、0 件の警告が無いので、終わっていないと読む。"""
        log = swift_log("Test Case '-[P.A t]' started.")
        self.assertTrue(durations.read_swift_log(log)["unfinished"])

    def test_log_without_executed_line_is_unfinished(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' passed (0.002 seconds).",
        )
        self.assertTrue(durations.read_swift_log(log)["unfinished"])

    def test_started_without_end_is_unfinished(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' passed (0.002 seconds).",
            "Test Case '-[IkesuProtocolTests.B64Tests testB]' started.",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 0.002 (0.003) seconds",
        )
        self.assertTrue(durations.read_swift_log(log)["unfinished"])

    def test_last_test_line_after_last_executed_line_is_unfinished(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' passed (0.002 seconds).",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 0.002 (0.003) seconds",
            "Test Case '-[IkesuProtocolTests.B64Tests testB]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testB]' passed (0.002 seconds).",
        )
        self.assertTrue(durations.read_swift_log(log)["unfinished"])

    def test_single_test_summary_counts_as_finished(self):
        log = swift_log(
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' started.",
            "Test Case '-[IkesuProtocolTests.B64Tests testA]' passed (0.002 seconds).",
            "\t Executed 1 test, with 0 failures (0 unexpected) in 0.002 (0.003) seconds",
        )
        r = durations.read_swift_log(log)
        self.assertFalse(r["unfinished"])
        self.assertEqual(r["ran"], 1)

    def test_four_shapes_are_told_apart(self):
        """親が確かめる4つの形（落ちた・飛ばした・0 件・終わっていない）が、別々に分かれること。"""
        failed = durations.read_swift_log(swift_log(
            "Test Case '-[P.A t]' started.",
            "Test Case '-[P.A t]' failed (0.001 seconds).",
            "\t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.002) seconds",
        ))
        skipped = durations.read_swift_log(swift_log(
            "Test Case '-[P.A t]' started.",
            "Test Case '-[P.A t]' skipped (0.000 seconds).",
            "\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.0 (0.0) seconds",
        ))
        zero = durations.read_swift_log(swift_log(
            "\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds",
        ))
        unfinished = durations.read_swift_log(swift_log(
            "Test Case '-[P.A t]' started.",
        ))
        self.assertEqual((len(failed["failed"]), len(skipped["skipped"]), zero["ran"], unfinished["unfinished"]),
                         (1, 1, 0, True))
        self.assertFalse(failed["unfinished"] or skipped["unfinished"] or zero["unfinished"])


class GoJsonReadingTests(unittest.TestCase):
    def test_go_json_results(self):
        log = "\n".join([
            '{"Action":"run","Package":"p","Test":"TestA"}',
            '{"Action":"pass","Package":"p","Test":"TestA","Elapsed":0.5}',
            '{"Action":"skip","Package":"p","Test":"TestB","Elapsed":0}',
            '{"Action":"fail","Package":"p","Test":"TestC","Elapsed":6.25}',
            '{"Action":"fail","Package":"p","Elapsed":7}',
        ]) + "\n"
        r = durations.read_go_json(log)
        # 最後の行は、テストの無いパッケージの fail。失敗として数える（個別の失敗と同じ扱い）
        self.assertEqual(r["failed"], ["TestC", "パッケージ p"])
        self.assertEqual(r["skipped"], ["TestB"])
        self.assertEqual(r["ran"], 3)
        self.assertAlmostEqual(r["durations"]["TestC"], 6.25)
        self.assertFalse(r["unfinished"])

    def test_go_json_without_package_result_is_unfinished(self):
        log = '{"Action":"pass","Package":"p","Test":"TestA","Elapsed":0.5}\n'
        self.assertTrue(durations.read_go_json(log)["unfinished"])

    def test_package_fail_without_a_failed_test_counts_as_failed(self):
        # 個別の試験は全部 pass、パッケージだけ fail（テストの無い行の fail）
        log = "\n".join([
            '{"Action":"pass","Package":"p","Test":"TestA","Elapsed":0.5}',
            '{"Action":"fail","Package":"p","Elapsed":1}',
        ]) + "\n"
        r = durations.read_go_json(log)
        self.assertEqual(r["failed"], ["パッケージ p"])
        self.assertFalse(r["unfinished"])


class MainTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.lists = os.path.join(self.dir, "slow-tests.d")
        os.mkdir(self.lists)
        self.log = os.path.join(self.dir, "test.log")

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, path, text):
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def run_main(self, *extra, limit="5", log_text=OK_LOG):
        self.write(self.log, log_text)
        argv = ["--lists", self.lists, "--limit", limit, "--test-log", self.log, *extra]
        return durations.main(argv)

    def test_over_standard_limit_without_list_fails(self):
        self.assertEqual(self.run_main(), 1)  # testSlow は 7.5 秒で、一覧に無い

    def test_over_standard_limit_with_record_only_passes(self):
        self.assertEqual(self.run_main("--record-only"), 0)

    def test_listed_slow_test_within_its_limit_passes(self):
        self.write(os.path.join(self.lists, "T99.txt"),
                   "# 説明\nIkesuProtocolTests.B64Tests/testSlow\t10\t試し用の理由\n")
        self.assertEqual(self.run_main(), 0)

    def test_listed_test_over_its_own_limit_fails(self):
        self.write(os.path.join(self.lists, "T99.txt"),
                   "IkesuProtocolTests.B64Tests/testSlow\t7\t試し用の理由\n")
        self.assertEqual(self.run_main(), 1)

    def test_same_test_in_two_files_fails(self):
        self.write(os.path.join(self.lists, "T01.txt"), "X/y\t10\tわけ\n")
        self.write(os.path.join(self.lists, "T02.txt"), "X/y\t10\tわけ\n")
        self.assertEqual(self.run_main("--record-only"), 1)

    def test_empty_reason_fails_even_with_record_only(self):
        self.write(os.path.join(self.lists, "T01.txt"), "X/y\t10\t\n")
        self.assertEqual(self.run_main("--record-only"), 1)

    def test_bad_limit_fails_even_with_record_only(self):
        self.write(os.path.join(self.lists, "T01.txt"), "X/y\tabc\tわけ\n")
        self.assertEqual(self.run_main("--record-only"), 1)

    def test_failed_test_in_log_fails(self):
        log = swift_log(
            "Test Case '-[P.A t]' started.",
            "Test Case '-[P.A t]' failed (0.001 seconds).",
            "\t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.002) seconds",
        )
        self.assertEqual(self.run_main(log_text=log), 1)

    def test_package_fail_in_go_json_fails_even_when_every_test_passed(self):
        path = os.path.join(self.dir, "go.json")
        self.write(path, "\n".join([
            '{"Action":"pass","Package":"p","Test":"TestA","Elapsed":0.5}',
            '{"Action":"fail","Package":"p","Elapsed":1}',
        ]) + "\n")
        self.assertEqual(durations.main(["--lists", self.lists, "--limit", "5", "--gojson", path]), 1)

    def test_unfinished_log_fails(self):
        self.assertEqual(self.run_main(log_text="Test Case '-[P.A t]' started.\n"), 1)

    def test_strict_fails_on_zero_run_and_on_skip(self):
        zero = swift_log("\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.1) seconds")
        self.assertEqual(self.run_main("--strict", log_text=zero), 1)
        self.assertEqual(self.run_main("--strict", "--record-only", log_text=zero), 1)
        skip = swift_log(
            "Test Case '-[P.A t]' started.",
            "Test Case '-[P.A t]' skipped (0.000 seconds).",
            "\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.0 (0.0) seconds",
        )
        self.assertEqual(self.run_main("--strict", log_text=skip), 1)

    def test_zero_run_is_allowed_without_strict(self):
        zero = swift_log("\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.1) seconds")
        self.assertEqual(self.run_main(log_text=zero), 0)

    def test_missing_lists_folder_fails(self):
        self.write(self.log, OK_LOG)
        self.assertEqual(durations.main(["--lists", os.path.join(self.dir, "nope"), "--limit", "5",
                                         "--test-log", self.log]), 1)


if __name__ == "__main__":
    unittest.main(buffer=True)
