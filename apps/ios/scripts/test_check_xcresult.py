#!/usr/bin/env python3
"""check-xcresult.py の試験。小さな結果の木と一覧を使い、合格する形と、落ちる形を確かめる。
落ちる形: 空の一覧・ターゲットだけの行・クラスだけの行（UI の一覧）・欠け・余分・落ち・スキップ・
期待された失敗・時間の超過・一覧が結果に無い（2つの一覧を渡し、UI は通っても単体が 0 件）。
"""

import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import durations  # noqa: E402


def _load_module():
    import importlib.util

    spec = importlib.util.spec_from_file_location("check_xcresult", os.path.join(HERE, "check-xcresult.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


cx = _load_module()

APP = ("IkesuAppTests", "SmokeAppTests", "testKeychainServiceFollowsBundleIdentifier")
UI = ("IkesuUITests", "SmokeUITests", "testLaunchShowsRootContent")


def t(triple, result="Passed", secs=0.5):
    return (triple[0], triple[1], triple[2], result, secs)


class Base(unittest.TestCase):
    def setUp(self):
        # 一時ファイルは .build の中に作る（worktree の外へ書かない）。
        build = os.path.join(HERE, "..", ".build")
        os.makedirs(build, exist_ok=True)
        self._tmp = tempfile.TemporaryDirectory(dir=build)
        self.dir = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, name, text):
        path = os.path.join(self.dir, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path

    def lists(self, app_rows=(), ui_rows=()):
        # 一覧の名前が .build/app-classes.txt で終わるものだけ、クラスだけの行を許す（check.d/_project.sh と同じ）。
        app = self.write(".build/app-classes.txt", "\n".join(app_rows) + "\n")
        ui = self.write("required-ui.txt", "\n".join(ui_rows) + "\n")
        return app, ui

    def run_analyze(self, results, app_rows, ui_rows, record_only=False, slow=None):
        app_path, ui_path = self.lists(app_rows, ui_rows)
        required = {}
        errors = []
        for path in (app_path, ui_path):
            rows, errs = cx.load_required(path)
            required[path] = rows
            errors.extend(errs)
        fails, over = cx.analyze(results, required, slow or {}, record_only)
        return errors + fails, over


class ParseTests(Base):
    def test_walks_bundles_suites_and_cases(self):
        tree = {"testNodes": [{"nodeType": "Test Plan", "name": "p", "children": [
            {"nodeType": "Unit test bundle", "name": "IkesuAppTests", "children": [
                {"nodeType": "Test Suite", "name": "SmokeAppTests", "children": [
                    {"nodeType": "Test Case", "name": "testKeychainServiceFollowsBundleIdentifier()",
                     "result": "Passed", "duration": "0.042s"}]}]},
            {"nodeType": "UI test bundle", "name": "IkesuUITests", "children": [
                {"nodeType": "Test Suite", "name": "SmokeUITests", "children": [
                    {"nodeType": "Test Case", "name": "testLaunchShowsRootContent()",
                     "result": "Passed", "duration": "3.1s"}]}]}]}]}
        got = cx.tests_from_tree(tree)
        self.assertEqual(got, [
            ("IkesuAppTests", "SmokeAppTests", "testKeychainServiceFollowsBundleIdentifier", "Passed", 0.042),
            ("IkesuUITests", "SmokeUITests", "testLaunchShowsRootContent", "Passed", 3.1),
        ])

    def test_empty_list_file_fails(self):
        errors, _ = self.run_analyze([t(UI)], [], [])
        self.assertTrue(errors)

    def test_target_only_row_is_rejected(self):
        errors, _ = self.run_analyze([t(UI)], [], ["IkesuUITests"])
        self.assertTrue(any("形が違う" in e for e in errors))

    def test_class_only_row_is_rejected_in_ui_list(self):
        errors, _ = self.run_analyze([t(UI)], [], ["IkesuUITests/SmokeUITests"])
        self.assertTrue(any("形が違う" in e for e in errors))

    def test_class_only_row_is_allowed_in_app_classes(self):
        errors, _ = self.run_analyze([t(APP)], ["IkesuAppTests/SmokeAppTests"], [])
        self.assertFalse(any("形が違う" in e for e in errors), errors)
        self.assertFalse(any("欠けたクラス" in e for e in errors), errors)


class AnalyzeTests(Base):
    def test_passes_when_everything_listed_passes(self):
        errors, over = self.run_analyze([t(APP), t(UI)], [ "/".join(APP)], ["/".join(UI)])
        self.assertEqual(errors, [])
        self.assertEqual(over, [])

    def test_missing_required_test_fails(self):
        errors, _ = self.run_analyze([t(APP)], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("欠けた試験" in e for e in errors))

    def test_extra_unlisted_test_fails(self):
        extra = ("IkesuUITests", "SmokeUITests", "testExtra")
        errors, _ = self.run_analyze([t(APP), t(UI), t(extra)], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("一覧に無い試験が流れた" in e for e in errors))

    def test_failed_test_fails(self):
        errors, _ = self.run_analyze([t(APP), t(UI, "Failed")], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("落ちた" in e for e in errors))

    def test_skipped_test_fails(self):
        errors, _ = self.run_analyze([t(APP), t(UI, "Skipped")], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("スキップ" in e for e in errors))

    def test_expected_failure_fails(self):
        errors, _ = self.run_analyze([t(APP), t(UI, "Expected Failure")], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("期待された失敗" in e for e in errors))

    def test_ui_time_over_standard_fails(self):
        errors, over = self.run_analyze([t(APP), t(UI, secs=31.0)], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("標準の上限" in e for e in errors))
        self.assertTrue(over)

    def test_unit_time_over_standard_fails(self):
        errors, _ = self.run_analyze([t(APP, secs=5.5), t(UI)], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("標準の上限" in e for e in errors))

    def test_slow_list_overrides_standard(self):
        slow = {"IkesuUITests.SmokeUITests/testLaunchShowsRootContent": (40.0, "x.txt")}
        errors, over = self.run_analyze([t(APP), t(UI, secs=35.0)], ["/".join(APP)], ["/".join(UI)], slow=slow)
        self.assertEqual(errors, [])
        self.assertEqual(over, [])

    def test_record_only_does_not_fail_on_time(self):
        errors, over = self.run_analyze([t(APP), t(UI, secs=31.0)], ["/".join(APP)], ["/".join(UI)], record_only=True)
        self.assertEqual(errors, [])
        self.assertTrue(over)

    def test_ui_green_but_no_unit_tests_fails(self):
        errors, _ = self.run_analyze([t(UI)], ["/".join(APP)], ["/".join(UI)])
        self.assertTrue(any("結果に1件も無い" in e for e in errors))


class SlowListTests(unittest.TestCase):
    def test_slow_list_reader_is_the_durations_reader(self):
        self.assertIs(cx.durations, durations)


if __name__ == "__main__":
    unittest.main()
