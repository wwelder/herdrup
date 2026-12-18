#!/usr/bin/env python3
"""Whether a failed round failed ONLY because XCTest lost track of the app's launches.

python3 -I Tools/ci/launch-loss.py TESTS_JSON SUMMARY_JSON BUNDLE_ID TIMED_OUT
TESTS_JSON / SUMMARY_JSON: `xcresulttool get test-results tests` / `... summary` output.
TIMED_OUT: 1 when the round ran out of its budget, else 0.
Exit 0 (and print why) only when the round may get its one infra retry; exit 1 otherwise.

In main run 50204289206 XCTest lost one launch (the app ran; XCTest never got its pid),
and every later case of the round failed at launch until the budget ran out. Eligible
only when ALL of this holds, fail-closed:
  - the tests tree holds only node types seen in such bundles (a skipped case's Skip
    Message and Runtime Warnings included, with no failure inside them), and every Test
    Case result is Passed, Skipped or Failed;
  - every Failure Message, anywhere in the tree, sits directly under a failed Test Case,
    has no detail children, and is EXACTLY one of XCTest's launch diagnostics for the
    app under test (`Application '<bundle id>' does not have a process ID`, `Failed to get
    background assertion for target app with pid <n>: No failure details provided`), or
    `Testing was canceled` when the round timed out;
  - every failed Test Case has at least one such message, and at least one message is a
    launch diagnostic (a timeout alone is not a lost launch);
  - the summary agrees: result Failed, its failedTests equals the failed cases counted in
    the tree, and every summary failure is an allowed message from HerdrUITests for one of
    those cases.
Anything else (an assertion, an app crash, a runner error, a suite-level failure, an
unreadable or inconsistent bundle) is not eligible.
"""
import json
import re
import sys

NODE_TYPES = {"Test Plan", "UI test bundle", "Test Suite", "Test Case", "Failure Message",
              "Device", "Test Plan Configuration"}
# Not failures, and common in these rounds (main runs 50077591562, 50105362896): a skipped
# case's reason and a runtime warning. Accepted only with no Failure Message inside.
BENIGN = {"Skip Message", "Runtime Warning"}
TARGET = "HerdrUITests"


def classify(tests, summary, bundle_id, timed_out):
    """(True, why) when eligible, else (False, why)."""
    lost = [re.compile(r"Application '%s' does not have a process ID" % re.escape(bundle_id)),
            re.compile(r"Failed to get background assertion for target app with pid [0-9]+: "
                       r"No failure details provided")]

    def ok_message(text):
        if any(p.fullmatch(text) for p in lost):
            return "lost"
        if timed_out and text == "Testing was canceled":
            return "canceled"
        return None

    if not isinstance(tests, dict) or not isinstance(summary, dict):
        return False, "unreadable result"
    failed_cases = set()
    seen_lost = False

    def walk(node, parent):
        nonlocal seen_lost
        if not isinstance(node, dict):
            raise ValueError("node is not an object")
        kind = node.get("nodeType")
        if kind in BENIGN:
            if '"Failure Message"' in json.dumps(node):
                raise ValueError(f"a failure inside a {kind}")
            if kind == "Skip Message" and (parent is None or parent.get("result") != "Skipped"):
                raise ValueError("a skip message outside a skipped test case")
            return
        if kind not in NODE_TYPES:
            raise ValueError(f"unexpected node type {kind!r}")
        children = node.get("children", [])
        if not isinstance(children, list):
            raise ValueError("children is not a list")
        if kind == "Failure Message":
            if parent is None or parent.get("nodeType") != "Test Case" or parent.get("result") != "Failed":
                raise ValueError("a failure outside a failed test case")
            if children:
                raise ValueError("a failure message with details")
            what = ok_message(node.get("name", ""))
            if what is None:
                raise ValueError(f"failure not a lost launch: {node.get('name', '')[:120]!r}")
            seen_lost = seen_lost or what == "lost"
        if kind == "Test Case":
            result = node.get("result")
            if result not in ("Passed", "Skipped", "Failed"):
                raise ValueError(f"test case result {result!r}")
            if result == "Failed":
                if not any(isinstance(c, dict) and c.get("nodeType") == "Failure Message" for c in children):
                    raise ValueError("a failed test case without a message")
                failed_cases.add(node.get("nodeIdentifier"))
        for child in children:
            walk(child, node)

    try:
        roots = tests.get("testNodes")
        if not isinstance(roots, list) or not roots:
            raise ValueError("no test nodes")
        for root in roots:
            walk(root, None)
    except ValueError as error:
        return False, str(error)
    if not seen_lost:
        return False, "no launch diagnostic"
    if summary.get("result") != "Failed" or summary.get("failedTests") != len(failed_cases):
        return False, "summary disagrees with the tests tree"
    failures = summary.get("testFailures")
    if not isinstance(failures, list) or not failures:
        return False, "summary lists no failures"
    for failure in failures:
        if not isinstance(failure, dict):
            return False, "unreadable summary failure"
        if (failure.get("targetName") != TARGET
                or failure.get("testIdentifierString") not in failed_cases
                or ok_message(failure.get("failureText", "")) is None):
            return False, f"summary failure not a lost launch: {str(failure.get('failureText'))[:120]!r}"
    return True, f"{len(failed_cases)} failed cases, all lost launches"


def main():
    try:
        with open(sys.argv[1]) as f:
            tests = json.load(f)
        with open(sys.argv[2]) as f:
            summary = json.load(f)
    except (OSError, ValueError, IndexError) as error:
        print(f"not eligible: unreadable result ({error})")
        return 1
    eligible, why = classify(tests, summary, sys.argv[3], sys.argv[4] == "1")
    print(("eligible: " if eligible else "not eligible: ") + why)
    return 0 if eligible else 1


if __name__ == "__main__":
    sys.exit(main())
