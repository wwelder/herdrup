#!/usr/bin/env python3
"""Fixture tests for Tools/ci/retry-gate.py: `python3 Tools/ci/test_retry_gate.py`, seconds, no
simulator (CI's font job runs it). Each refusal case is one the reader of herdrup#45 reproduced
against the earlier gates, or an edge of the same rule."""
import json
import os
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import unittest

GATE = pathlib.Path(__file__).resolve().parent / "retry-gate.py"
SELECTOR = "-only-testing:HerdrUITests/A/testOne"


def gate(*args):
    result = subprocess.run([sys.executable, str(GATE), *args], capture_output=True, text=True)
    return result.returncode, result.stdout


class Bundle:
    """A result bundle directory with the database tables and columns the gate reads."""

    def __init__(self, root, name):
        self.path = os.path.join(root, name + ".xcresult")
        os.makedirs(self.path)
        self.db = sqlite3.connect(os.path.join(self.path, "database.sqlite3"))
        self.db.executescript("""
            CREATE TABLE Testables (name TEXT);
            CREATE TABLE TestSuites (testable_fk INTEGER, name TEXT);
            CREATE TABLE TestCases (testSuite_fk INTEGER, identifier TEXT);
            CREATE TABLE TestSuiteRuns (testSuite_fk INTEGER);
            CREATE TABLE TestCaseRuns (testCase_fk INTEGER, testSuiteRun_fk INTEGER, result TEXT);
            CREATE TABLE TestIssues (issueType TEXT, compactDescription TEXT, sanitizedDescription TEXT,
                                     detailedDescription TEXT, testCaseRun_fk INTEGER, testSuiteRun_fk INTEGER);
            CREATE TABLE TestErrors (domain TEXT);
            CREATE TABLE BuildIssues (message TEXT);
            INSERT INTO Testables VALUES ('HerdrUITests');
            INSERT INTO TestSuites VALUES (1, 'A');
            INSERT INTO TestSuites VALUES (1, 'B');
            INSERT INTO TestSuiteRuns VALUES (1);
            INSERT INTO TestSuiteRuns VALUES (2);
        """)

    def case(self, identifier, result, suite=1):
        self.db.execute("INSERT INTO TestCases VALUES (?, ?)", (suite, identifier))
        case = self.db.execute("SELECT max(rowid) FROM TestCases").fetchone()[0]
        self.db.execute("INSERT INTO TestCaseRuns VALUES (?, ?, ?)", (case, suite, result))
        return self.db.execute("SELECT max(rowid) FROM TestCaseRuns").fetchone()[0]

    def issue(self, kind, run=None, suite_run=None, compact="XCTAssertTrue failed", sanitized="",
              detailed=""):
        self.db.execute("INSERT INTO TestIssues VALUES (?, ?, ?, ?, ?, ?)",
                        (kind, compact, sanitized, detailed, run, suite_run))

    def close(self):
        self.db.commit()
        self.db.close()
        return self.path


class RetryGateTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.root = self.dir.name
        self.attachments = os.path.join(self.root, "attachments")
        os.makedirs(self.attachments)

    def tearDown(self):
        self.dir.cleanup()

    def summary(self, **fields):
        path = os.path.join(self.root, "summary-%d.json" % len(os.listdir(self.root)))
        with open(path, "w") as out:
            json.dump(fields, out)
        return path

    def first_summary(self, identifier="A/testOne()", failed=1):
        return self.summary(result="Failed", failedTests=failed, testFailures=[
            {"testIdentifierString": identifier, "targetName": "HerdrUITests"}][:failed] or [])

    def one_failure(self, name="first"):
        """The clean case: A/testOne failed on its own assertion, A/testTwo passed."""
        bundle = Bundle(self.root, name)
        run = bundle.case("A/testOne()", "Failure")
        bundle.issue("Assertion Failure", run=run)
        bundle.case("A/testTwo()", "Success")
        return bundle, run

    def eligible(self, bundle_path, summary=None, exit_status="65"):
        return gate("eligible", exit_status, summary or self.first_summary(), bundle_path, self.attachments)

    def test_a_single_failed_case_is_retried(self):
        bundle, _ = self.one_failure()
        code, out = self.eligible(bundle.close())
        self.assertEqual((code, out.strip()), (0, SELECTOR))

    def test_a_runtime_warning_elsewhere_does_not_block_the_retry(self):
        bundle, _ = self.one_failure()
        other = bundle.case("B/testThree()", "Success", suite=2)
        bundle.issue("Runtime Warning", run=other, compact="Modifying state during view update")
        self.assertEqual(self.eligible(bundle.close())[0], 0)

    def test_no_retry_for_anything_but_a_test_failure_exit(self):
        bundle, _ = self.one_failure()
        path = bundle.close()
        for status in ("0", "1", "70", "124", "130"):
            code, out = self.eligible(path, exit_status=status)
            self.assertEqual(code, 1, status)
            self.assertIn("not 65", out)

    def test_no_retry_for_two_failed_cases(self):
        bundle, _ = self.one_failure()
        run = bundle.case("B/testThree()", "Failure", suite=2)
        bundle.issue("Assertion Failure", run=run)
        code, out = self.eligible(bundle.close())
        self.assertEqual(code, 1)
        self.assertIn("2 test case runs did not pass or skip", out)

    def test_no_retry_when_a_second_failure_is_only_in_the_database(self):
        # The summary says one failure; the database records a second failed case run.
        bundle, _ = self.one_failure()
        bundle.case("B/testThree()", "Failure", suite=2)
        self.assertEqual(self.eligible(bundle.close())[0], 1)

    def test_no_retry_for_a_suite_failure_beside_the_case(self):
        # Reader's case: A/testOne failed and suite B independently failed its teardown.
        bundle, _ = self.one_failure()
        bundle.issue("Assertion Failure", suite_run=2, compact="tearDown failed")
        code, out = self.eligible(bundle.close())
        self.assertEqual(code, 1)
        self.assertIn("not owned by", out)

    def test_no_retry_for_another_kind_of_issue_on_the_case(self):
        for kind in ("UI Automation Failure", "Uncaught Exception", "Thrown Error", "System Failure",
                     "Unmatched Expected Failure"):
            with self.subTest(kind=kind):
                bundle, run = self.one_failure(kind.replace(" ", ""))
                bundle.issue(kind, run=run, compact="x")
                self.assertEqual(self.eligible(bundle.close())[0], 1)

    def test_no_retry_when_any_issue_field_mentions_a_crash(self):
        for field in ("compact", "sanitized", "detailed"):
            with self.subTest(field=field):
                bundle, run = self.one_failure(field)
                bundle.issue("Assertion Failure", run=run, **{field: "Herdr crashed with signal SIGABRT"})
                self.assertEqual(self.eligible(bundle.close())[0], 1)
        bundle, _ = self.one_failure("warning")
        bundle.issue("Runtime Warning", run=None, detailed="the app crashed")
        self.assertEqual(self.eligible(bundle.close())[0], 1)

    def test_no_retry_for_any_sign_of_a_crash_in_the_issue(self):
        # Reader, second round: a segmentation fault with no .ips attached was retried.
        texts = ("Herdr exited unexpectedly (Segmentation fault: 11)", "Fatal error: index out of range",
                 "Application terminated: signal 6", "Thread 1: EXC_BAD_ACCESS", "abort() called",
                 "Lost connection to the test runner", "Herdr is not running (no process)",
                 "Failed to terminate com.example.Herdr", "Killed by watchdog")
        for index, text in enumerate(texts):
            for field in ("compact", "sanitized", "detailed"):
                with self.subTest(text=text, field=field):
                    bundle, run = self.one_failure("sign%d%s" % (index, field))
                    bundle.issue("Assertion Failure", run=run, **{field: text})
                    self.assertEqual(self.eligible(bundle.close())[0], 1)

    def test_no_retry_for_a_crash_only_in_the_summary(self):
        bundle, _ = self.one_failure()
        path = bundle.close()
        for text in ("Herdr crashed with signal SIGABRT", "Segmentation fault: 11"):
            with self.subTest(text=text):
                summary = self.summary(result="Failed", failedTests=1, testFailures=[
                    {"testIdentifierString": "A/testOne()", "targetName": "HerdrUITests", "failureText": text}])
                code, out = self.eligible(path, summary)
                self.assertEqual(code, 1)
                self.assertIn("crash", out)

    def test_no_retry_for_a_case_run_without_its_case(self):
        # A second failed run whose TestCases row is missing must not vanish in a join.
        bundle, _ = self.one_failure()
        bundle.db.execute("INSERT INTO TestCaseRuns VALUES (99, 1, 'Failure')")
        self.assertEqual(self.eligible(bundle.close())[0], 1)
        bundle, _ = self.one_failure("orphan-success")
        bundle.db.execute("INSERT INTO TestCaseRuns VALUES (99, 1, 'Success')")
        self.assertEqual(self.eligible(bundle.close())[0], 0)

    def test_no_retry_with_any_crash_report_attached(self):
        bundle, _ = self.one_failure()
        path = bundle.close()
        nested = os.path.join(self.attachments, "x")
        os.makedirs(nested)
        with open(os.path.join(nested, "SpringBoard.ips"), "w") as report:
            report.write(json.dumps({"bundleID": " "}) + "\n{}\n")
        code, out = self.eligible(path)
        self.assertEqual(code, 1)
        self.assertIn("crash report", out)

    def test_no_retry_for_a_test_or_build_error(self):
        for table in ("TestErrors", "BuildIssues"):
            with self.subTest(table=table):
                bundle, _ = self.one_failure(table)
                bundle.db.execute("INSERT INTO %s VALUES ('x')" % table)
                self.assertEqual(self.eligible(bundle.close())[0], 1)

    def test_no_retry_when_the_summary_disagrees(self):
        bundle, _ = self.one_failure()
        path = bundle.close()
        self.assertEqual(self.eligible(path, self.first_summary(failed=2))[0], 1)
        self.assertEqual(self.eligible(path, self.first_summary("A/testTwo()"))[0], 1)
        self.assertEqual(self.eligible(path, self.summary(failedTests=1))[0], 1)

    def test_no_retry_without_a_readable_bundle_or_summary(self):
        self.assertEqual(self.eligible(os.path.join(self.root, "missing.xcresult"))[0], 1)
        bundle, _ = self.one_failure()
        path = bundle.close()
        self.assertEqual(self.eligible(path, os.path.join(self.root, "nope.json"))[0], 1)
        broken = os.path.join(self.root, "broken.json")
        with open(broken, "w") as out:
            out.write("not json")
        self.assertEqual(self.eligible(path, broken)[0], 1)
        self.assertEqual(gate("eligible", "65", self.first_summary(), path,
                              os.path.join(self.root, "no-attachments"))[0], 1)

    def test_no_retry_for_a_case_outside_a_test_bundle_or_not_class_method(self):
        bundle = Bundle(self.root, "runner")
        run = bundle.case("HerdrUITests-Runner (21391) encountered an error", "Failure")
        bundle.issue("Assertion Failure", run=run)
        self.assertEqual(self.eligible(bundle.close(), self.first_summary(
            "HerdrUITests-Runner (21391) encountered an error"))[0], 1)
        bundle = Bundle(self.root, "nobundle")
        bundle.db.execute("UPDATE TestSuites SET testable_fk = NULL")
        run = bundle.case("A/testOne()", "Failure")
        bundle.issue("Assertion Failure", run=run)
        self.assertEqual(self.eligible(bundle.close())[0], 1)

    # The retry.

    def retry_summary(self, **override):
        fields = dict(result="Passed", totalTestCount=1, passedTests=1, failedTests=0)
        fields.update(override)
        return self.summary(**fields)

    def recovered(self, bundle_path, summary=None, exit_status="0"):
        return gate("recovered", exit_status, summary or self.retry_summary(), bundle_path,
                    self.attachments, SELECTOR)

    def test_a_clean_pass_of_the_one_case_recovers(self):
        bundle = Bundle(self.root, "retry")
        bundle.case("A/testOne()", "Success")
        self.assertEqual(self.recovered(bundle.close())[0], 0)

    def test_a_retry_that_fails_or_exits_nonzero_does_not_recover(self):
        bundle = Bundle(self.root, "retry")
        run = bundle.case("A/testOne()", "Failure")
        bundle.issue("Assertion Failure", run=run)
        self.assertEqual(self.recovered(bundle.close())[0], 1)
        bundle = Bundle(self.root, "retry2")
        bundle.case("A/testOne()", "Success")
        self.assertEqual(self.recovered(bundle.close(), exit_status="65")[0], 1)

    def test_a_retry_running_anything_else_does_not_recover(self):
        bundle = Bundle(self.root, "extra")
        bundle.case("A/testOne()", "Success")
        bundle.case("A/testTwo()", "Success")
        self.assertEqual(self.recovered(bundle.close(), self.retry_summary(totalTestCount=2, passedTests=2))[0], 1)
        bundle = Bundle(self.root, "other")
        bundle.case("A/testTwo()", "Success")
        self.assertEqual(self.recovered(bundle.close())[0], 1)

    def test_a_contradictory_retry_does_not_recover(self):
        # Exit 0 and a passing summary, but the database records a second, failed run.
        bundle = Bundle(self.root, "contradiction")
        bundle.case("A/testOne()", "Success")
        bundle.case("A/testOne()", "Failure")
        self.assertEqual(self.recovered(bundle.close())[0], 1)
        bundle = Bundle(self.root, "summary")
        bundle.case("A/testOne()", "Success")
        self.assertEqual(self.recovered(bundle.close(), self.retry_summary(result="Failed"))[0], 1)

    def test_a_retry_with_an_issue_crash_text_or_report_does_not_recover(self):
        bundle = Bundle(self.root, "issue")
        run = bundle.case("A/testOne()", "Success")
        bundle.issue("Assertion Failure", run=run)
        self.assertEqual(self.recovered(bundle.close())[0], 1)
        bundle = Bundle(self.root, "crashtext")
        run = bundle.case("A/testOne()", "Success")
        bundle.issue("Runtime Warning", run=run, sanitized="app crashed")
        self.assertEqual(self.recovered(bundle.close())[0], 1)
        bundle = Bundle(self.root, "report")
        bundle.case("A/testOne()", "Success")
        path = bundle.close()
        with open(os.path.join(self.attachments, "Herdr.ips"), "w") as report:
            report.write("{}\n")
        self.assertEqual(self.recovered(path)[0], 1)

    def test_bad_arguments_never_retry(self):
        self.assertEqual(gate("eligible")[0], 64)
        self.assertEqual(gate("whatever", "65", "a", "b", "c")[0], 64)


if __name__ == "__main__":
    unittest.main()
