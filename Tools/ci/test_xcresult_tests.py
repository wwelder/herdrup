#!/usr/bin/env python3
"""Fixture tests for Tools/ci/xcresult-tests.py, the result-bundle gates of ui-shard.sh's
retry of a failed test (from upstream's Tools/ci/test_ci_helpers.py, its XcresultTests).
Seconds, no simulator: `python3 Tools/ci/test_xcresult_tests.py`; CI's Linux job runs it."""
import json
import os
import pathlib
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

HERE = pathlib.Path(__file__).resolve().parent


def run(script, args, stdin=""):
    result = subprocess.run([sys.executable, str(HERE / script), *args], input=stdin,
                            capture_output=True, text=True)
    return result.returncode, result.stdout, result.stderr



def bundle(cases):
    """xcresulttool-shaped tree: one UI test bundle, suites holding (class, method, result, messages)."""
    suites = {}
    for cls, method, result, messages in cases:
        suites.setdefault(cls, []).append({
            "nodeType": "Test Case", "name": method + "()", "nodeIdentifier": "%s/%s()" % (cls, method),
            "result": result,
            "children": [{"nodeType": "Failure Message", "name": m} for m in messages]})
    return json.dumps({"testNodes": [{"nodeType": "Test Plan", "name": "Herdr", "children": [{
        "nodeType": "UI test bundle", "name": "HerdrUITests", "children": [
            {"nodeType": "Test Suite", "name": cls, "children": children}
            for cls, children in suites.items()]}]}]})


class XcresultTests(unittest.TestCase):
    def test_failed_tests_lists_only_class_method_cases(self):
        data = json.loads(bundle([("A", "testOne", "Failed", ["x"]), ("A", "testTwo", "Passed", [])]))
        data["testNodes"][0]["children"][0]["children"].append({"nodeType": "Test Case", "result": "Failed",
            "nodeIdentifier": "HerdrUITests-Runner (21391) encountered an error"})
        code, out, _ = run("xcresult-tests.py", ["failed-tests"], json.dumps(data))
        self.assertEqual((code, out), (0, "-only-testing:HerdrUITests/A/testOne\n"))

    def test_ran_none(self):
        self.assertEqual(run("xcresult-tests.py", ["ran-none"], json.dumps({"testNodes": []}))[0], 0)
        self.assertEqual(run("xcresult-tests.py", ["ran-none"], bundle([("A", "testOne", "Passed", [])]))[0], 1)
        self.assertEqual(run("xcresult-tests.py", ["ran-none"], "not json")[0], 1)

    def test_check_classes_messages(self):
        ok = bundle([("A", "testOne", "Passed", []), ("B", "testTwo", "Failed", ["x"])])
        self.assertEqual(run("xcresult-tests.py", ["check-classes", "R/r-first.xcresult", "failed", "A", "B"], ok)[0], 0)
        code, out, _ = run("xcresult-tests.py", ["check-classes", "R/r-first.xcresult", "timeout", "A", "C"], ok)
        self.assertEqual(code, 1)
        self.assertIn("r ran out of its budget before C ran", out)
        code, out, _ = run("xcresult-tests.py", ["check-classes", "R/r-first.xcresult", "passed", "A", "C"], ok)
        self.assertIn("C executed no tests in this round", out)
        code, out, _ = run("xcresult-tests.py", ["check-classes", "R/r-first.xcresult", "unstarted", "A"], "")
        self.assertEqual(code, 1)
        self.assertIn("r left no readable result bundle", out)
        code, out, _ = run("xcresult-tests.py", ["check-classes", "R/r-first.xcresult", "unstarted", "A"],
                           json.dumps({"testNodes": []}))
        self.assertIn("r executed no test case", out)

    def issues_bundle(self, cases):
        """A result bundle whose database.sqlite3 holds the tables infra-only reads, in the
        columns Xcode 27.1 writes (runs 42770272602, 42815902188): (class/method, result,
        [(issue type, description)])."""
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        db = sqlite3.connect(os.path.join(directory, "database.sqlite3"))
        db.executescript(
            "CREATE TABLE TestCases (testSuite_fk INTEGER, identifier TEXT, identifierURL TEXT,"
            " orderInTestSuite INTEGER, name TEXT, summary TEXT);"
            "CREATE TABLE TestCaseRuns (testSuiteRun_fk INTEGER, skipNotice_fk INTEGER,"
            " dynamicTestParameters_fk INTEGER, repetitionPolicy_fk INTEGER, orderInTestSuiteRun INTEGER,"
            " testCase_fk INTEGER, duration REAL, identifierURL TEXT, result TEXT);"
            "CREATE TABLE TestIssues (orderInOwner INTEGER, associatedError_fk INTEGER,"
            " detailedDescription TEXT, expression_fk INTEGER, testSuiteRun_fk INTEGER,"
            " sourceCodeContext_fk INTEGER, isTopLevel INTEGER, timestamp REAL, testCaseRun_fk INTEGER,"
            " compactDescription TEXT, sanitizedDescription TEXT, issueType TEXT, uuid TEXT);")
        for identifier, result, issues in cases:
            case = db.execute("INSERT INTO TestCases (identifier) VALUES (?)", (identifier + "()",)).lastrowid
            run_id = db.execute("INSERT INTO TestCaseRuns (testCase_fk, result) VALUES (?, ?)",
                                (case, result)).lastrowid
            for issue_type, description in issues:
                db.execute("INSERT INTO TestIssues (testCaseRun_fk, issueType, compactDescription)"
                           " VALUES (?, ?, ?)", (run_id, issue_type, description))
        db.commit()
        db.close()
        return directory

    def test_infra_only_goes_by_who_raised_the_failure(self):
        auto, assertion = "UI Automation Failure", "Assertion Failure"
        spring = "Critical process SpringBoard crashed in (null)"
        no_pid = "Application 'com.jerryfane.herdr' does not have a process ID"
        pid0 = "Failed to get background assertion for target app with pid 0: No failure details provided"
        # Run 42770272602's iPadResize and iPadGramColumn, as their bundles recorded them.
        infra = self.issues_bundle([
            ("DuoTransitionTests/testGramDraft", "Failure", [(auto, spring)]),
            ("DuoTransitionTests/testGramSearch", "Failure", [(auto, pid0)]),
            ("GramColumnTests/testDragging", "Failure", [(auto, no_pid)]),
            ("DuoTransitionTests/testTerminalDraft", "Success",
             [("Runtime Warning", "Modifying state during view update")])])
        code, out, _ = run("xcresult-tests.py", ["infra-only", infra])
        self.assertEqual(code, 0, out)
        # An assertion whose text merely reads like infrastructure is the test's own failure
        # (review of #649): XCTFail("Critical process SpringBoard crashed") must stay red.
        for text in (spring, no_pid, "XCTAssertTrue failed - " + no_pid):
            fake = self.issues_bundle([("A/testOne", "Failure", [(assertion, text)])])
            code, out, _ = run("xcresult-tests.py", ["infra-only", fake])
            self.assertEqual(code, 1, text)
            self.assertIn("TEST FAILURE A/testOne: [Assertion Failure]", out)
        # Any other issue on a failed case, an automation failure the app may cause included.
        mixed = self.issues_bundle([("A/testOne", "Failure", [(auto, spring)]),
                                    ("A/testTwo", "Failure", [(assertion, "XCTAssertTrue failed")])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", mixed])[0], 1)
        focus = self.issues_bundle([("A/testOne", "Failure", [(auto, "Failed to synthesize event: "
                                                               "Neither element nor any descendant has keyboard focus.")])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", focus])[0], 1)
        # The runner crashing (run 42808627997) is recorded as an assertion: no rerun.
        killed = self.issues_bundle([("A/testOne", "Failure", [(assertion, "Test crashed with signal kill.")])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", killed])[0], 1)
        # A signature that is not where the description starts is not that signature.
        quoted = self.issues_bundle([("A/testOne", "Failure", [(auto, "Expected: " + spring)])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", quoted])[0], 1)
        # Nothing to judge: no failed case, a failed case without an issue, no database.
        passed = self.issues_bundle([("A/testOne", "Success", [])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", passed])[0], 1)
        silent = self.issues_bundle([("A/testOne", "Failure", [])])
        self.assertEqual(run("xcresult-tests.py", ["infra-only", silent])[0], 1)
        self.assertEqual(run("xcresult-tests.py", ["infra-only", tempfile.gettempdir() + "/no-such.xcresult"])[0], 1)

    def test_no_app_crash_is_a_positive_check(self):
        herdr = "com.jerryfane.herdr"
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(run("xcresult-tests.py", ["no-app-crash", directory, herdr])[0], 0)
            with open(os.path.join(directory, "a.ips"), "w") as report:
                report.write(json.dumps({"bundleID": "com.apple.springboard"}) + "\n{}\n")
            self.assertEqual(run("xcresult-tests.py", ["no-app-crash", directory, herdr])[0], 0)
            with open(os.path.join(directory, "b.ips"), "w") as report:
                report.write(json.dumps({"bundleID": herdr}) + "\n{}\n")
            code, out, _ = run("xcresult-tests.py", ["no-app-crash", directory, herdr])
            self.assertEqual(code, 1)
            self.assertIn("crash report of %s" % herdr, out)
        with tempfile.TemporaryDirectory() as directory:
            # Unreadable: a report whose header is no JSON, a missing directory, no bundle id.
            with open(os.path.join(directory, "c.ips"), "w") as report:
                report.write("not json\n")
            self.assertEqual(run("xcresult-tests.py", ["no-app-crash", directory, herdr])[0], 1)
            self.assertEqual(run("xcresult-tests.py", ["no-app-crash", directory + "/missing", herdr])[0], 1)
            self.assertEqual(run("xcresult-tests.py", ["no-app-crash", directory, ""])[0], 1)
            # A header that is JSON but no object names no bundle: it may be the app's.
            with open(os.path.join(directory, "c.ips"), "w") as report:
                report.write("[1]\n")
            code, out, _ = run("xcresult-tests.py", ["no-app-crash", directory, herdr])
            self.assertEqual(code, 1)
            self.assertIn("names no bundleID", out)

    def json_file(self, text):
        handle, path = tempfile.mkstemp(suffix=".json")
        self.addCleanup(os.remove, path)
        with os.fdopen(handle, "w") as target:
            target.write(text)
        return path

    def test_no_runner_error_is_a_positive_check(self):
        data = json.loads(bundle([("A", "testOne", "Failed", ["x"])]))
        self.assertEqual(run("xcresult-tests.py", ["no-runner-error", self.json_file(json.dumps(data))])[0], 0)
        data["testNodes"][0]["children"][0]["children"].append({"nodeType": "Test Case", "result": "Failed",
            "nodeIdentifier": "HerdrUITests-Runner (21391) encountered an error"})
        code, out, _ = run("xcresult-tests.py", ["no-runner-error", self.json_file(json.dumps(data))])
        self.assertEqual(code, 1)
        self.assertIn("runner error", out)
        for garbage in ("not json", "", "[]", '{"testNodes": []}', '{"testNodes": {}}'):
            self.assertEqual(run("xcresult-tests.py", ["no-runner-error", self.json_file(garbage)])[0], 1, garbage)
        self.assertEqual(run("xcresult-tests.py", ["no-runner-error", tempfile.gettempdir() + "/no-such.json"])[0], 1)
        code, out, _ = run("xcresult-tests.py", ["no-runner-error", self.json_file('{"testNodes": ["x"]}')])
        self.assertEqual(code, 1)
        self.assertIn("AttributeError", out)

    def test_no_crash_issues_is_a_positive_check(self):
        assertion, auto = "Assertion Failure", "UI Automation Failure"
        plain = self.issues_bundle([("A/testOne", "Failure", [(assertion, "XCTAssertTrue failed")]),
                                    ("A/testTwo", "Failure", [])])
        self.assertEqual(run("xcresult-tests.py", ["no-crash-issues", plain])[0], 0)
        crashed = self.issues_bundle([("A/testOne", "Failure", [(auto, "Herdr crashed in Foo.bar()")])])
        code, out, _ = run("xcresult-tests.py", ["no-crash-issues", crashed])
        self.assertEqual(code, 1)
        self.assertIn("A/testOne()", out)
        # Unreadable: no database, or one that records no failed case.
        self.assertEqual(run("xcresult-tests.py", ["no-crash-issues", tempfile.gettempdir() + "/no-such.xcresult"])[0], 1)
        passed = self.issues_bundle([("A/testOne", "Success", [])])
        self.assertEqual(run("xcresult-tests.py", ["no-crash-issues", passed])[0], 1)
        # An exception: a description stored as a blob, which the text pattern cannot search.
        odd = self.issues_bundle([("A/testOne", "Failure", [(assertion, b"crash")])])
        code, out, _ = run("xcresult-tests.py", ["no-crash-issues", odd])
        self.assertEqual(code, 1)
        self.assertIn("TypeError", out)

    def test_all_passed_needs_every_retried_case_passed_and_nothing_else(self):
        one, two = "-only-testing:HerdrUITests/A/testOne", "-only-testing:HerdrUITests/A/testTwo"
        def all_passed(text, *selectors):
            return run("xcresult-tests.py", ["all-passed", self.json_file(text), *selectors])[0]
        self.assertEqual(all_passed(bundle([("A", "testOne", "Passed", []), ("A", "testTwo", "Passed", [])]), one, two), 0)
        # A case that did not run, failed, or was skipped keeps the failure.
        self.assertEqual(all_passed(bundle([("A", "testOne", "Passed", [])]), one, two), 1)
        self.assertEqual(all_passed(bundle([("A", "testOne", "Passed", []), ("A", "testTwo", "Failed", ["x"])]),
                                    one, two), 1)
        self.assertEqual(all_passed(bundle([("A", "testOne", "Skipped", [])]), one), 1)
        # A runner error next to passing cases, no test case at all, or no readable bundle.
        data = json.loads(bundle([("A", "testOne", "Passed", [])]))
        data["testNodes"][0]["children"][0]["children"].append({"nodeType": "Test Case", "result": "Failed",
            "nodeIdentifier": "HerdrUITests-Runner (21391) encountered an error"})
        self.assertEqual(all_passed(json.dumps(data), one), 1)
        self.assertEqual(all_passed(json.dumps({"testNodes": []}), one), 1)
        self.assertEqual(all_passed("not json", one), 1)
        self.assertEqual(run("xcresult-tests.py", ["all-passed", tempfile.gettempdir() + "/no-such.json", one])[0], 1)
        # An exception: a node that is no object.
        self.assertEqual(all_passed('{"testNodes": [{"children": ["x"]}]}', one), 1)



    def test_failures_are_needs_every_failure_retried_and_nothing_else(self):
        def write(text):
            handle = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
            handle.write(text)
            handle.close()
            self.addCleanup(os.unlink, handle.name)
            return handle.name
        a, b = "-only-testing:HerdrUITests/A/testA", "-only-testing:HerdrUITests/B/testB"
        two = write(bundle([("A", "testA", "Failed", ["x"]), ("B", "testB", "Failed", ["y"]),
                            ("C", "testC", "Passed", [])]))
        self.assertEqual(run("xcresult-tests.py", ["failures-are", two, a, b])[0], 0)
        code, out, _ = run("xcresult-tests.py", ["failures-are", two, a])
        self.assertEqual(code, 1)
        self.assertIn("HerdrUITests/B/testB failed and is not retried", out)
        self.assertEqual(run("xcresult-tests.py", ["failures-are", two, a, b,
                                                   "-only-testing:HerdrUITests/C/testC"])[0], 1)
        # Review of the fork's port: a failed case under a suite with no test bundle above it
        # is not a selector failed-tests prints, and must keep the failure.
        stray = json.loads(bundle([("A", "testA", "Failed", ["x"])]))
        stray["testNodes"].append({"nodeType": "Test Suite", "name": "B", "children": [{
            "nodeType": "Test Case", "name": "testB()", "nodeIdentifier": "B/testB()", "result": "Failed"}]})
        code, out, _ = run("xcresult-tests.py", ["failures-are", write(json.dumps(stray)), a])
        self.assertEqual(code, 1)
        self.assertIn("None/B/testB failed and is not retried", out)
        runner = write(bundle([("A", "testA", "Failed", ["x"]),
                               ("HerdrUITests", "HerdrUITests-Runner (21391) encountered an error", "Failed", [])]))
        self.assertEqual(run("xcresult-tests.py", ["failures-are", runner, a])[0], 1)
        none = write(bundle([("A", "testA", "Passed", [])]))
        self.assertEqual(run("xcresult-tests.py", ["failures-are", none, a])[0], 1)
        self.assertEqual(run("xcresult-tests.py", ["failures-are", "/no/such.json", a])[0], 1)

    def test_a_crash_report_naming_no_bundle_may_be_the_apps(self):
        with tempfile.TemporaryDirectory() as directory:
            with open(os.path.join(directory, "c.ips"), "w") as report:
                report.write(json.dumps({"app_name": "Herdr"}) + "\n{}\n")
            code, out, _ = run("xcresult-tests.py", ["no-app-crash", directory, "inc.simcast.herdrup"])
            self.assertEqual(code, 1)
            self.assertIn("names no bundleID", out)


if __name__ == "__main__":
    unittest.main()
