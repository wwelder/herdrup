#!/usr/bin/env python3
"""Decides ui-shard.sh's one retry of a failed UI test. Allowlist only: a round is retried, and
the retry accepted, only when every condition below is shown to hold. Anything unreadable,
missing or unexpected keeps the round red. Reader of herdrup#45 and the orchestrator: "Retry only
the single failed test case, never the suite; any crash, suite failure, build error or missing
bundle stays red without retry."

  retry-gate.py eligible EXIT SUMMARY_JSON BUNDLE ATTACHMENTS_DIR
      For the first run. Prints the one -only-testing:Bundle/Class/method to retry and exits 0
      only when: xcodebuild exited 65 (tests failed; a build error, a timeout or any other exit
      is not a test failure); the bundle's database records exactly one test case run that did
      not pass or skip, as a Failure of a Bundle/Class/method case, and every case run has its
      case; the summary (`xcresulttool get test-results summary`) says the same one case failed
      and nothing else; every issue is a Runtime Warning or an Assertion Failure owned by that
      case run (never by a suite; a UI automation failure can be the app dying, so it is not
      retried); the database records no test or build error; no issue field and no summary
      failure text shows any sign of a crash (signal, segmentation fault, abort, fatal error,
      exited or terminated, lost connection, ...); and no crash report (.ips) of any process is
      attached. A sign of a crash is never retried, even when it might have been something else.

  retry-gate.py recovered EXIT SUMMARY_JSON BUNDLE ATTACHMENTS_DIR SELECTOR
      For the retry. Exits 0 only when xcodebuild exited 0, the database and the summary record
      exactly the selected case and it passed, no issue other than a Runtime Warning is
      recorded, none mentions a crash, there is no test or build error and no crash report.

Every refusal prints its reason. Tests: Tools/ci/test_retry_gate.py.
"""
import glob
import json
import os
import re
import sqlite3
import sys

CASE = re.compile(r"\w+/\w+\(\)")
BUNDLE_NAME = re.compile(r"\w+")
# Only an XCTAssert-style failure. A UI automation failure (a tap, a launch, an app with no
# process) can be the app dying, so it is not retried (orchestrator, second read of #45).
FAILURE_TYPES = {"Assertion Failure"}
WARNING = "Runtime Warning"
NOT_RUN_OR_PASSED = {"Success", "Skipped"}
# Any sign of a process failure, in any issue field or the summary's failure text: never retried.
CRASH = re.compile(r"crash|segment|\bSIG[A-Z]{2,6}\b|signal|abort|fatal|EXC_[A-Z]|exception|"
                   r"exited|unexpected(ly)? exit|terminat|killed|jetsam|watchdog|hang|"
                   r"encountered an error|lost connection|connection interrupted|"
                   r"not have a process|no process|not running|process id|pid \d|bootstrap|"
                   r"no such (file|process)|failed to (launch|terminate|get)|"
                   r"memory|stack overflow|illegal instruction|bus error|trap", re.I)


class Refused(Exception):
    pass


def check(condition, reason):
    if not condition:
        raise Refused(reason)


def database(bundle):
    path = os.path.join(bundle, "database.sqlite3")
    check(os.path.isfile(path), "no database in %s" % bundle)
    try:
        connection = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
        runs = connection.execute(
            "SELECT tcr.rowid, tcr.result, tc.identifier, t.name"
            " FROM TestCaseRuns tcr LEFT JOIN TestCases tc ON tcr.testCase_fk = tc.rowid"
            " LEFT JOIN TestSuites ts ON tc.testSuite_fk = ts.rowid"
            " LEFT JOIN Testables t ON ts.testable_fk = t.rowid").fetchall()
        issues = connection.execute(
            "SELECT issueType, testCaseRun_fk, testSuiteRun_fk,"
            " coalesce(compactDescription, ''), coalesce(sanitizedDescription, ''),"
            " coalesce(detailedDescription, '') FROM TestIssues").fetchall()
        errors = connection.execute("SELECT count(*) FROM TestErrors").fetchone()[0]
        build = connection.execute("SELECT count(*) FROM BuildIssues").fetchone()[0]
    except sqlite3.Error as error:
        raise Refused("cannot read %s: %s" % (path, error))
    check(errors == 0, "%s records %d test error(s)" % (bundle, errors))
    check(build == 0, "%s records %d build issue(s)" % (bundle, build))
    for issue in issues:
        text = " ".join(issue[3:])
        check(not CRASH.search(text), "an issue mentions a crash: %s" % text.replace("\n", " ")[:300])
    return runs, issues


def summary(path):
    try:
        with open(path) as source:
            data = json.load(source)
    except (OSError, ValueError) as error:
        raise Refused("cannot read the summary %s: %s" % (path, error))
    check(isinstance(data, dict), "the summary %s is no object" % path)
    return data


def no_crash_reports(directory):
    check(os.path.isdir(directory), "no attachments directory %s" % directory)
    reports = glob.glob(os.path.join(directory, "**", "*.ips"), recursive=True)
    check(not reports, "crash report(s) attached: %s" % ", ".join(sorted(reports)))


def selector(bundle_name, identifier):
    return "-only-testing:%s/%s" % (bundle_name, identifier.removesuffix("()"))


def eligible(exit_status, summary_path, bundle, attachments):
    check(exit_status == "65", "xcodebuild exited %s, not 65 (tests failed)" % exit_status)
    runs, issues = database(bundle)
    failed = [run for run in runs if run[1] not in NOT_RUN_OR_PASSED]
    check(len(failed) == 1, "%d test case runs did not pass or skip: %s"
          % (len(failed), ", ".join("%s %s" % (run[2], run[1]) for run in failed)))
    rowid, result, identifier, bundle_name = failed[0]
    check(result == "Failure", "%s ended %s, not Failure" % (identifier, result))
    check(identifier is not None and CASE.fullmatch(identifier), "not a Class/method case: %s" % identifier)
    check(bundle_name is not None and BUNDLE_NAME.fullmatch(bundle_name),
          "no test bundle for %s: %s" % (identifier, bundle_name))
    owned = 0
    for issue_type, case_run, suite_run, *_ in issues:
        if issue_type == WARNING:
            continue
        check(case_run == rowid and suite_run is None,
              "a %s issue is not owned by %s's run (case run %s, suite run %s)"
              % (issue_type, identifier, case_run, suite_run))
        check(issue_type in FAILURE_TYPES, "%s has a %s issue" % (identifier, issue_type))
        owned += 1
    check(owned > 0, "%s failed with no failure issue" % identifier)
    data = summary(summary_path)
    failures = data.get("testFailures")
    check(data.get("failedTests") == 1 and isinstance(failures, list) and len(failures) == 1,
          "the summary does not record exactly one failed test: failedTests=%r testFailures=%r"
          % (data.get("failedTests"), failures))
    for failure in failures:
        text = json.dumps(failure)
        check(not CRASH.search(text), "the summary's failure mentions a crash: %s" % text[:300])
    check(failures[0].get("testIdentifierString") == identifier
          and failures[0].get("targetName") == bundle_name,
          "the summary's failure %r is not %s/%s" % (failures[0], bundle_name, identifier))
    no_crash_reports(attachments)
    print(selector(bundle_name, identifier))


def recovered(exit_status, summary_path, bundle, attachments, wanted):
    check(exit_status == "0", "the retry's xcodebuild exited %s" % exit_status)
    runs, issues = database(bundle)
    check(len(runs) == 1, "the retry ran %d test case runs, not 1" % len(runs))
    _, result, identifier, bundle_name = runs[0]
    check(identifier is not None and bundle_name is not None
          and selector(bundle_name, identifier) == wanted,
          "the retry ran %s/%s, not %s" % (bundle_name, identifier, wanted))
    check(result == "Success", "%s ended %s on the retry" % (identifier, result))
    others = [issue[0] for issue in issues if issue[0] != WARNING]
    check(not others, "the retry recorded issue(s): %s" % ", ".join(others))
    data = summary(summary_path)
    check(data.get("result") == "Passed" and data.get("totalTestCount") == 1
          and data.get("passedTests") == 1 and data.get("failedTests") == 0,
          "the retry's summary is not one passed test: result=%r total=%r passed=%r failed=%r"
          % (data.get("result"), data.get("totalTestCount"), data.get("passedTests"),
             data.get("failedTests")))
    no_crash_reports(attachments)


def main(argv):
    try:
        if len(argv) == 6 and argv[1] == "eligible":
            eligible(*argv[2:])
        elif len(argv) == 7 and argv[1] == "recovered":
            recovered(*argv[2:])
        else:
            print(__doc__, file=sys.stderr)
            return 64
    except Refused as refusal:
        print(refusal)
        return 1
    return 0


if __name__ == "__main__":
    try:
        status = main(sys.argv)
    except Exception as error:  # pylint: disable=broad-except
        # Never a retry by accident: any exception keeps the round red.
        print("%s: %s: %s" % (os.path.basename(sys.argv[0]), type(error).__name__, error))
        status = 1
    sys.exit(status)
