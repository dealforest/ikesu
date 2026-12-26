#!/usr/bin/env python3
"""coverage.py の試験。一時フォルダに、実物と同じ形の llvm-cov の JSON・xccov の JSON・
swift test の標準出力・ソースを置いて、判定が正しく落ちる・通ることを確かめる。"""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import coverage  # noqa: E402

PASS_LOG = (
    "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' started.\n"
    "Test Case '-[IkesuProtocolTests.B64Tests testEncode]' passed (0.002 seconds).\n"
    "\t Executed 1 test, with 0 failures (0 unexpected) in 0.002 (0.003) seconds\n"
)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.sources = os.path.join(self.root, "IkesuKit", "Sources")
        self.tests = os.path.join(self.root, "IkesuKit", "Tests")
        for m in coverage.MODULES:
            os.makedirs(os.path.join(self.sources, m), exist_ok=True)
        self.log = os.path.join(self.root, "test.log")
        write(self.log, PASS_LOG)

    def tearDown(self):
        self.tmp.cleanup()

    def add_source(self, module, rel, text):
        write(os.path.join(self.sources, module, rel), text)

    def codecov(self, entries):
        """entries: [(モジュール, 相対パス, 行数, 通った行数)]"""
        files = []
        for module, rel, count, covered in entries:
            files.append({
                "filename": os.path.join(self.sources, module, rel),
                "summary": {"lines": {"count": count, "covered": covered}},
            })
        path = os.path.join(self.root, "codecov.json")
        write(path, json.dumps({"data": [{"files": files}]}))
        return path

    def kit(self, codecov, modules=None, final=False, min_pct=90, log=None):
        argv = ["kit", "--json", codecov, "--sources", self.sources,
                "--test-log", log or self.log, "--min", str(min_pct)]
        if modules:
            argv += ["--modules", modules]
        if final:
            argv += ["--final"]
        return coverage.main(argv)


class KitTests(Base):
    def full(self):
        return [(m, "A.swift", 10, 10) for m in coverage.MODULES]

    def test_all_covered_passes(self):
        for m in coverage.MODULES:
            self.add_source(m, "A.swift", "func a() {}\n")
        self.assertEqual(self.kit(self.codecov(self.full()), final=True), 0)

    def test_module_below_minimum_fails(self):
        for m in coverage.MODULES:
            self.add_source(m, "A.swift", "func a() {}\n")
        entries = self.full()
        entries[1] = ("IkesuCore", "A.swift", 10, 8)  # 80%
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore"), 1)

    def test_module_at_minimum_passes(self):
        self.add_source("IkesuCore", "A.swift", "func a() {}\n")
        entries = [("IkesuCore", "A.swift", 10, 9)]  # ちょうど 90%
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore"), 0)

    def test_disk_file_missing_from_report_with_code_fails(self):
        self.add_source("IkesuCore", "Missing.swift", "func m() { print(1) }\n")
        self.assertEqual(self.kit(self.codecov([]), modules="IkesuCore"), 1)

    def test_declaration_only_file_missing_from_report_is_not_counted(self):
        self.add_source("IkesuCore", "Decl.swift", "public struct D {\n    public let x: Int\n}\n")
        self.assertEqual(self.kit(self.codecov([]), modules="IkesuCore"), 0)

    def test_protocol_only_file_missing_from_report_is_not_counted(self):
        self.add_source("IkesuLink", "Protocols.swift",
                        "public protocol Link {\n    func send(_ x: Int) async\n    var up: Bool { get }\n}\n")
        self.assertEqual(self.kit(self.codecov([]), modules="IkesuLink"), 0)

    def test_protocol_with_attributes_missing_from_report_is_not_counted(self):
        self.assertFalse(coverage.is_measurable(
            "@MainActor public protocol LinkMaking: AnyObject {\n    func makeLink(for m: Machine) throws -> any Link\n}\n"))
        self.assertFalse(coverage.is_measurable(
            "@available(iOS 26, *)\n@MainActor\nprotocol P {\n    var up: Bool { get }\n}\n"))
        # 属性つきの protocol があっても、その外の実行できる行は見逃さない
        self.assertTrue(coverage.is_measurable(
            "@MainActor public protocol P {\n    func a()\n}\nextension P {\n    func a() { print(1) }\n}\n"))
        self.assertTrue(coverage.is_measurable("@MainActor public final class C {\n    func a() { print(1) }\n}\n"))

    def test_report_file_missing_from_disk_fails(self):
        entries = [("IkesuCore", "Gone.swift", 10, 10)]
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore"), 1)

    def test_same_file_twice_in_report_fails(self):
        self.add_source("IkesuCore", "A.swift", "func a() {}\n")
        entries = [("IkesuCore", "A.swift", 10, 10), ("IkesuCore", "A.swift", 10, 10)]
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore"), 1)

    def test_failed_test_in_log_fails(self):
        self.add_source("IkesuCore", "A.swift", "func a() {}\n")
        log = os.path.join(self.root, "failed.log")
        write(log,
              "Test Case '-[IkesuProtocolTests.B64Tests testX]' started.\n"
              "Test Case '-[IkesuProtocolTests.B64Tests testX]' failed (0.001 seconds).\n"
              "\t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.002) seconds\n")
        entries = [("IkesuCore", "A.swift", 10, 10)]
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore", log=log), 1)

    def test_unfinished_log_fails(self):
        self.add_source("IkesuCore", "A.swift", "func a() {}\n")
        log = os.path.join(self.root, "cut.log")
        write(log, "Test Case '-[IkesuProtocolTests.B64Tests testX]' started.\n")
        entries = [("IkesuCore", "A.swift", 10, 10)]
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore", log=log), 1)

    def test_final_rejects_modules_option(self):
        with self.assertRaises(SystemExit) as cm:
            self.kit(self.codecov([]), modules="IkesuCore", final=True)
        self.assertNotEqual(cm.exception.code, 0)

    def test_final_fails_when_placeholder_remains(self):
        for m in coverage.MODULES:
            self.add_source(m, "A.swift", "func a() {}\n")
        self.assertEqual(self.kit(self.codecov(self.full()), final=True), 0)
        # Placeholder.swift を残したまま、最後の判定は失敗する
        write(os.path.join(self.sources, "IkesuCore", "Placeholder.swift"), "enum P {}\n")
        self.assertEqual(self.kit(self.codecov(self.full()), final=True), 1)

    def test_final_fails_with_only_three_modules(self):
        for m in coverage.MODULES[:3]:
            self.add_source(m, "A.swift", "func a() {}\n")
        import shutil
        shutil.rmtree(os.path.join(self.sources, "IkesuFeatures"))
        entries = [(m, "A.swift", 10, 10) for m in coverage.MODULES[:3]]
        self.assertEqual(self.kit(self.codecov(entries), final=True), 1)

    def test_final_fails_on_module_with_zero_lines(self):
        for m in coverage.MODULES[:3]:
            self.add_source(m, "A.swift", "func a() {}\n")
        self.add_source("IkesuFeatures", "A.swift", "public struct S { public let x: Int }\n")
        entries = [(m, "A.swift", 10, 10) for m in coverage.MODULES[:3]]
        self.assertEqual(self.kit(self.codecov(entries), final=True), 1)

    def test_final_fails_on_skipped_test(self):
        for m in coverage.MODULES:
            self.add_source(m, "A.swift", "func a() {}\n")
        log = os.path.join(self.root, "skip.log")
        write(log,
              "Test Case '-[IkesuProtocolTests.B64Tests testX]' started.\n"
              "Test Case '-[IkesuProtocolTests.B64Tests testX]' skipped (0.000 seconds).\n"
              "\t Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.0 (0.0) seconds\n")
        self.assertEqual(self.kit(self.codecov(self.full()), final=True, log=log), 1)

    def test_modules_mode_allows_zero_line_module(self):
        self.add_source("IkesuCore", "A.swift", "func a() {}\n")
        entries = [("IkesuCore", "A.swift", 10, 10)]
        self.assertEqual(self.kit(self.codecov(entries), modules="IkesuCore"), 0)


LINT_OK = """import XCTest
final class OkTests: XCTestCase {
    func testAdds() {
        XCTAssertEqual(1 + 1, 2)
    }
}
"""
LINT_EMPTY_ONE_LINE = """import XCTest
final class EmptyTests: XCTestCase {
    func testBuilds() {}
}
"""
LINT_EMPTY_MULTI = """import XCTest
final class EmptyTests: XCTestCase {
    func testBuilds() {
    }
}
"""
LINT_SKIP_ONLY = """import XCTest
final class SkipTests: XCTestCase {
    func testLater() throws {
        throw XCTSkip("later")
    }
}
"""
LINT_NO_ASSERT = """import XCTest
final class CallOnlyTests: XCTestCase {
    func testCalls() {
        _ = 1 + 1
    }
}
"""


class LintTests(Base):
    def lint(self, text):
        write(os.path.join(self.tests, "Sub", "T.swift"), text)
        return coverage.main(["lint-tests", self.tests])

    def test_asserting_test_passes(self):
        self.assertEqual(self.lint(LINT_OK), 0)

    def test_one_line_empty_test_fails(self):
        self.assertEqual(self.lint(LINT_EMPTY_ONE_LINE), 1)

    def test_multi_line_empty_test_fails(self):
        self.assertEqual(self.lint(LINT_EMPTY_MULTI), 1)

    def test_skip_only_test_fails(self):
        self.assertEqual(self.lint(LINT_SKIP_ONLY), 1)

    def test_test_without_comparison_fails(self):
        self.assertEqual(self.lint(LINT_NO_ASSERT), 1)


class StringAwareStripTests(Base):
    """文字列・コメントの中の // や /* や { } を、コードと取り違えないこと（lint-tests と is_measurable が使う）。"""

    def lint(self, text):
        write(os.path.join(self.tests, "Sub", "T.swift"), text)
        return coverage.main(["lint-tests", self.tests])

    HEAD = 'import XCTest\nfinal class A: XCTestCase {\n'

    def test_url_in_a_test_without_comparison_is_found(self):
        # (a) 文字列の // を行のコメントと取り違えると、testNoCompareWithUrl が消えて終了 0 になる
        text = (self.HEAD +
                '    func testNoCompareWithUrl() { let u = "https://a"; _ = u }\n'
                '    func testOk() { XCTAssertEqual(1, 1) }\n}\n')
        self.assertEqual(self.lint(text), 1)

    def test_url_in_compared_strings_passes(self):
        # (b) 文字列の // で本体を読み間違えて、正しい試験を失敗にしない
        text = (self.HEAD +
                '    func testOne() { XCTAssertEqual("https://a", "https://a") }\n'
                '    func testTwo() { XCTAssertEqual("https://b", "https://b") }\n}\n')
        self.assertEqual(self.lint(text), 0)

    def test_multiline_string_with_braces_then_no_comparison_is_found(self):
        # (c) 複数行の文字列の中の { } と http:// を読み間違えると、比べる文の無い testJson が見つからない
        text = (self.HEAD +
                '    func testJson() {\n'
                '        let j = """\n'
                '        { "a": "}", "b": "http://x" }\n'
                '        """\n'
                '        _ = j\n'
                '    }\n'
                '    func testOk() { XCTAssertTrue(true) }\n}\n')
        self.assertEqual(self.lint(text), 1)

    def test_star_slash_inside_strings_passes(self):
        text = (self.HEAD + '    func testStars() { XCTAssertEqual("*/*", "/*") }\n}\n')
        self.assertEqual(self.lint(text), 0)

    def test_nested_block_comment_hides_its_braces(self):
        # Swift のブロックコメントは入れ子になる。中の { は読まない
        text = (self.HEAD +
                '    /* outer /* inner */ still a comment { */\n'
                '    func testAfter() { XCTAssertTrue(true) }\n}\n')
        self.assertEqual(self.lint(text), 0)

    def test_raw_string_with_braces_and_quotes_passes(self):
        text = (self.HEAD + '    func testRaw() { XCTAssertEqual(#"{"a":1}"#, "x") }\n}\n')
        self.assertEqual(self.lint(text), 0)

    def test_interpolation_with_nested_string_passes(self):
        text = (self.HEAD +
                '    func testInterp() { let s = "\\(f("}"))"; XCTAssertEqual(s, "") }\n}\n')
        self.assertEqual(self.lint(text), 0)

    def test_comparison_name_inside_a_raw_string_does_not_count(self):
        text = (self.HEAD +
                '    func testNoCompareRaw() { let r = ##"XCTAssertTrue("##; _ = r }\n}\n')
        self.assertEqual(self.lint(text), 1)

    def test_strip_code_keeps_code_and_drops_comments_and_string_bodies(self):
        src = 'let s = "a // b" // c\nlet t = #"x"# /* y { */ + 1\n'
        lines = coverage.strip_code(src).split("\n")
        self.assertEqual(" ".join(lines[0].split()), 'let s = ""')
        self.assertEqual(" ".join(lines[1].split()), 'let t = "" + 1')
        self.assertNotIn("{", coverage.strip_code(src))

    def test_strings_and_comments_do_not_make_a_declaration_measurable(self):
        # 文字列の中の func・= と、コメントの中の init は、実行できる行に数えない
        src = ('@available(*, deprecated, message: "func f() = x")\n'
               'public struct S { public let t: String }  // init() = 1\n')
        self.assertFalse(coverage.is_measurable(src))


APP_FIXED = coverage.APP_FIXED_EXCLUSIONS


class AppTests(Base):
    def setUp(self):
        super().setUp()
        self.app_dir = os.path.join(self.root, "App")
        self.exclusions = os.path.join(self.root, "coverage-exclusions.txt")
        self.write_exclusions(APP_FIXED)
        for rel in ("Views/Root.swift", "Adapters/Keychain.swift", "IkesuApp.swift"):
            write(os.path.join(self.app_dir, rel), "struct X { var a: Int { 1 } }\n")
        for rel, _ in APP_FIXED:
            write(os.path.join(self.app_dir, rel), "func f() { print(1) }\n")
        write(os.path.join(self.app_dir, "TestHooks", "Hook.swift"), "func h() { print(1) }\n")

    def write_exclusions(self, pairs):
        write(self.exclusions, "".join(f"{p}\t{r}\n" for p, r in pairs))

    def report(self, files, name="Ikesu.app"):
        path = os.path.join(self.root, "xccov.json")
        write(path, json.dumps([{"name": name, "files": [
            {"path": os.path.join(self.app_dir, rel), "executableLines": n, "coveredLines": c}
            for rel, n, c in files]}]))
        return path

    def app(self, report, max_excluded=10, min_pct=90, also=None):
        argv = ["app", "--json", report, "--sources", self.app_dir, "--exclusions", self.exclusions,
                "--min", str(min_pct), "--max-excluded", str(max_excluded)]
        if also:
            argv += ["--also", *also]
        return coverage.main(argv)

    def good_files(self):
        files = [("Views/Root.swift", 100, 100), ("Adapters/Keychain.swift", 100, 100),
                 ("IkesuApp.swift", 100, 100)]
        files += [(rel, 1, 1) for rel, _ in APP_FIXED]
        return files

    def test_full_coverage_passes(self):
        self.assertEqual(self.app(self.report(self.good_files())), 0)

    def test_test_hooks_are_not_counted(self):
        files = self.good_files() + [("TestHooks/Hook.swift", 50, 0)]
        self.assertEqual(self.app(self.report(files)), 0)

    def test_missing_app_file_in_report_fails(self):
        files = [f for f in self.good_files() if f[0] != "Views/Root.swift"]
        self.assertEqual(self.app(self.report(files)), 1)

    def test_new_folder_file_missing_from_report_fails(self):
        write(os.path.join(self.app_dir, "Viewers", "New.swift"), "struct N { var a: Int { 1 } }\n")
        self.assertEqual(self.app(self.report(self.good_files())), 1)

    def test_changed_exclusion_reason_fails(self):
        changed = [(p, r + "。") for p, r in APP_FIXED]
        self.write_exclusions(changed)
        self.assertEqual(self.app(self.report(self.good_files())), 1)

    def test_swapped_exclusion_file_fails(self):
        swapped = [("Views/Root.swift", APP_FIXED[0][1])] + APP_FIXED[1:]
        self.write_exclusions(swapped)
        self.assertEqual(self.app(self.report(self.good_files())), 1)

    def test_too_many_excluded_lines_fails(self):
        files = [f for f in self.good_files() if f[0] not in dict(APP_FIXED)]
        files += [(APP_FIXED[0][0], 300, 300)]
        self.assertEqual(self.app(self.report(files)), 1)

    def test_low_remaining_coverage_fails(self):
        files = [("Views/Root.swift", 100, 50), ("Adapters/Keychain.swift", 100, 100),
                 ("IkesuApp.swift", 100, 100)]
        files += [(rel, 1, 1) for rel, _ in APP_FIXED]
        self.assertEqual(self.app(self.report(files)), 1)

    def test_also_reports_do_not_judge(self):
        also = self.report(self.good_files())
        bad = self.report([("Views/Root.swift", 10, 0)])
        self.assertEqual(self.app(self.report(self.good_files()), also=[bad]), 0)


class MergeTests(Base):
    def test_merge_counts_line_covered_on_either_device(self):
        iphone = os.path.join(self.root, "iphone.json")
        ipad = os.path.join(self.root, "ipad.json")
        write(iphone, json.dumps({"App/V.swift": {"3": 1, "4": 0}}))
        write(ipad, json.dumps({"App/V.swift": {"4": 2, "5": 0}}))
        out = os.path.join(self.root, "merged.json")
        self.assertEqual(coverage.main(["app-merge", "--lines", iphone, ipad, "--out", out]), 0)
        merged = json.load(open(out, encoding="utf-8"))
        f = merged[0]["files"][0]
        # 行は 3,4,5 の3つ。3 と 4 は片方の端末で通ったので通った、5 は両方で通らなかった
        self.assertEqual((f["executableLines"], f["coveredLines"]), (3, 2))


if __name__ == "__main__":
    unittest.main(buffer=True)
