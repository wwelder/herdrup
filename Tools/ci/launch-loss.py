#!/usr/bin/env python3
"""Whether a failed round failed ONLY because XCTest lost track of the app's launches.

python3 -I Tools/ci/launch-loss.py TESTS_JSON SUMMARY_JSON LEGACY_JSON BUNDLE_ID TIMED_OUT
TESTS_JSON / SUMMARY_JSON: `xcresulttool get test-results tests` / `... summary` output;
LEGACY_JSON: `xcresulttool get object --legacy --format json` (the action record).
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
  - no node carries `details`; every failed case is a Class/method() test of HerdrUITests;
    every failed container holds a failed case;
  - the summary agrees both ways: result Failed, failedTests equals the failed cases, and
    its failure records (case, message) are exactly the tree's, all from HerdrUITests;
  - the action record agrees: one action, no action-level error, status failed (or
    cancelled after a timeout), and its failure summaries are exactly the tree's.
Anything else (an assertion, an app crash, a runner error, a suite-level failure, an
unreadable or inconsistent bundle) is not eligible.
"""
import json
import re
import sys
from collections import Counter

NODE_TYPES = {"Test Plan", "UI test bundle", "Test Suite", "Test Case", "Failure Message",
              "Device", "Test Plan Configuration"}
# Not failures, and common in these rounds (main runs 50077591562, 50105362896): a skipped
# case's reason and a runtime warning. Accepted only with no Failure Message inside.
BENIGN = {"Skip Message", "Runtime Warning"}
TARGET = "HerdrUITests"


CASE_ID = re.compile(r"[A-Za-z_]\w*/[A-Za-z_]\w*\(\)")
MESSAGE_KEYS = {"name", "nodeType", "sourceLocation"}


def classify(tests, summary, legacy, bundle_id, timed_out):
    """(True, why) when eligible, else (False, why)."""
    lost = [re.compile(r"Application '%s' does not have a process ID" % re.escape(bundle_id)),
            re.compile(r"Failed to get background assertion for target app with pid [0-9]+: "
                       r"No failure details provided")]

    def ok_message(text):
        if isinstance(text, str) and any(p.fullmatch(text) for p in lost):
            return "lost"
        if timed_out and text == "Testing was canceled":
            return "canceled"
        return None

    if not all(isinstance(x, dict) for x in (tests, summary, legacy)):
        return False, "unreadable result"
    failures = Counter()   # (case id, message) in the tests tree
    failed_cases = set()
    seen_lost = False

    def walk(node, parent, bundle):
        """Walks NODE; returns whether its subtree holds a failed test case."""
        nonlocal seen_lost
        if not isinstance(node, dict):
            raise ValueError("node is not an object")
        if node.get("details"):
            raise ValueError(f"details on a {node.get('nodeType')!r} node")
        kind = node.get("nodeType")
        if kind in BENIGN:
            if '"Failure Message"' in json.dumps(node):
                raise ValueError(f"a failure inside a {kind}")
            if kind == "Skip Message" and (parent is None or parent.get("result") != "Skipped"):
                raise ValueError("a skip message outside a skipped test case")
            return False
        if kind not in NODE_TYPES:
            raise ValueError(f"unexpected node type {kind!r}")
        children = node.get("children", [])
        if not isinstance(children, list):
            raise ValueError("children is not a list")
        if kind == "UI test bundle":
            bundle = node.get("name")
        if kind == "Failure Message":
            if set(node) - MESSAGE_KEYS:
                raise ValueError(f"failure message fields {sorted(set(node) - MESSAGE_KEYS)}")
            if parent is None or parent.get("nodeType") != "Test Case" or parent.get("result") != "Failed":
                raise ValueError("a failure outside a failed test case")
            if children:
                raise ValueError("a failure message with details")
            what = ok_message(node.get("name"))
            if what is None:
                raise ValueError(f"failure not a lost launch: {str(node.get('name'))[:120]!r}")
            seen_lost = seen_lost or what == "lost"
            failures[(parent.get("nodeIdentifier"), node.get("name"))] += 1
            return False
        if kind == "Test Case":
            result = node.get("result")
            if result not in ("Passed", "Skipped", "Failed"):
                raise ValueError(f"test case result {result!r}")
            if result == "Failed":
                ident = node.get("nodeIdentifier")
                if bundle != TARGET or not isinstance(ident, str) or not CASE_ID.fullmatch(ident):
                    raise ValueError(f"a failed case that is not a {TARGET} test: {str(ident)[:80]!r}")
                if not any(isinstance(c, dict) and c.get("nodeType") == "Failure Message" for c in children):
                    raise ValueError("a failed test case without a message")
                failed_cases.add(ident)
            for child in children:
                walk(child, node, bundle)
            return result == "Failed"
        held = False
        for child in children:
            held = walk(child, node, bundle) or held
        if node.get("result") == "Failed" and not held:
            raise ValueError(f"a failed {kind} with no failed test case in it")
        return held

    try:
        roots = tests.get("testNodes")
        if not isinstance(roots, list) or not roots:
            raise ValueError("no test nodes")
        for root in roots:
            walk(root, None, None)
    except ValueError as error:
        return False, str(error)
    if not seen_lost:
        return False, "no launch diagnostic"

    # The summary, both ways: the same failed cases and the same failure records.
    if summary.get("result") != "Failed" or summary.get("failedTests") != len(failed_cases):
        return False, "summary disagrees with the tests tree"
    listed = summary.get("testFailures")
    if not isinstance(listed, list):
        return False, "summary lists no failures"
    if any(not isinstance(f, dict) or f.get("targetName") != TARGET for f in listed):
        return False, "a summary failure outside " + TARGET
    if Counter((f.get("testIdentifierString"), f.get("failureText")) for f in listed) != failures:
        return False, "summary failures differ from the tests tree"

    # The action record: no action-level error, and the same failure records again.
    issues = legacy.get("issues")
    actions = (legacy.get("actions") or {}).get("_values")
    if not isinstance(issues, dict) or not isinstance(actions, list) or len(actions) != 1:
        return False, "unreadable action record"
    for record in [issues] + [((a or {}).get("actionResult") or {}).get("issues") or {} for a in actions]:
        if (record.get("errorSummaries") or {}).get("_values"):
            return False, "an action-level error"
    status = (((actions[0] or {}).get("actionResult") or {}).get("status") or {}).get("_value")
    if status not in (("failed", "cancelled") if timed_out else ("failed",)):
        return False, f"action status {status!r}"
    legacy_failures = Counter()
    for f in (issues.get("testFailureSummaries") or {}).get("_values") or []:
        name = ((f or {}).get("testCaseName") or {}).get("_value", "")
        cls, _, method = name.partition(".")
        legacy_failures[(f"{cls}/{method}", ((f or {}).get("message") or {}).get("_value"))] += 1
    if legacy_failures != failures:
        return False, "action record failures differ from the tests tree"
    return True, f"{len(failed_cases)} failed cases, all lost launches"


def main():
    try:
        loaded = []
        for path in sys.argv[1:4]:
            with open(path) as f:
                loaded.append(json.load(f))
        tests, summary, legacy = loaded
        bundle_id, timed_out = sys.argv[4], sys.argv[5] == "1"
    except (OSError, ValueError, IndexError) as error:
        print(f"not eligible: unreadable result ({error})")
        return 1
    eligible, why = classify(tests, summary, legacy, bundle_id, timed_out)
    print(("eligible: " if eligible else "not eligible: ") + why)
    return 0 if eligible else 1


if __name__ == "__main__":
    sys.exit(main())
