"""python3 -I Tools/ci/test_launch_loss.py: the infra-retry classifier, on result shapes from runners."""
import copy
import importlib.util
import os

spec = importlib.util.spec_from_file_location("launch_loss", os.path.join(os.path.dirname(os.path.abspath(__file__)), "launch-loss.py"))
ll = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ll)

APP = "inc.simcast.herdrup"
NOPID = f"Application '{APP}' does not have a process ID"
ASSERTION = "Failed to get background assertion for target app with pid 30362: No failure details provided"


def case(ident, result, *messages):
    node = {"nodeType": "Test Case", "nodeIdentifier": ident, "name": ident, "result": result}
    if messages:
        node["children"] = [{"nodeType": "Failure Message", "name": m} for m in messages]
    return node


def bundle(*cases, extra=None):
    """The tests tree and summary of a round, shaped like main run 50204289206's."""
    suite = {"nodeType": "Test Suite", "name": "AgentFoldersTests", "result": "Failed", "children": list(cases)}
    if extra:
        suite["children"].append(extra)
    tests = {"testNodes": [{"nodeType": "Test Plan", "name": "Herdr", "result": "Failed", "children": [
        {"nodeType": "UI test bundle", "name": "HerdrUITests", "result": "Failed", "children": [suite]}]}]}
    failed = [c for c in cases if c["result"] == "Failed"]
    pairs = [(c["nodeIdentifier"], m["name"]) for c in failed for m in c.get("children", []) if m["nodeType"] == "Failure Message"]
    summary = {"result": "Failed", "failedTests": len(failed), "passedTests": len(cases) - len(failed),
               "testFailures": [{"targetName": "HerdrUITests", "testIdentifierString": i, "failureText": m} for i, m in pairs]}
    legacy = {"issues": {"errorSummaries": {"_values": []}, "testFailureSummaries": {"_values": [
                  {"testCaseName": {"_value": i.replace("/", ".", 1)}, "message": {"_value": m}} for i, m in pairs]}},
              "actions": {"_values": [{"actionResult": {"status": {"_value": "failed"}, "issues": {}}}]}}
    return tests, summary, legacy


def run14():
    return bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Failed", ASSERTION),
                  case("A/c()", "Failed", "Testing was canceled"), case("A/d()", "Passed"))


def eligible(tests, summary, legacy, timed_out=True, app=APP):
    return ll.classify(tests, summary, legacy, app, timed_out)[0]


checks = []
def check(name, got, want):
    checks.append(name)
    assert got == want, f"{name}: got {got}, want {want} ({ll.classify})"

check("run 14's round, timed out", eligible(*run14()), True)
check("run 14's round, no timeout (a canceled case)", eligible(*run14(), timed_out=False), False)
check("lost launches only, no timeout", eligible(*bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Passed")), timed_out=False), True)
check("timeout alone is not a lost launch", eligible(*bundle(case("A/a()", "Failed", "Testing was canceled"))), False)
check("an assertion quoting the diagnostic", eligible(*bundle(case("A/a()", "Failed", "XCTAssertTrue failed - " + NOPID))), False)
check("the diagnostic plus a crash", eligible(*bundle(case("A/a()", "Failed", NOPID + " and crashed"))), False)
check("another app's missing pid", eligible(*bundle(case("A/a()", "Failed", "Application 'com.apple.springboard' does not have a process ID"))), False)
check("a lost launch and an assertion in one case", eligible(*bundle(case("A/a()", "Failed", NOPID, "XCTAssertTrue failed"))), False)
check("a lost launch and a real failure", eligible(*bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Failed", "XCTAssertEqual failed"))), False)
check("a crash", eligible(*bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Failed", "herdrup crashed in Foo"))), False)
check("a runner error", eligible(*bundle(case("A/a()", "Failed", NOPID), case("HerdrUITests-Runner (1) encountered an error", "Failed", "Early unexpected exit"))), False)
check("a failed case without a message", eligible(*bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Failed"))), False)
check("an unknown case result", eligible(*bundle(case("A/a()", "Failed", NOPID), case("A/b()", "Expected Failure"))), False)
suite_failure = {"nodeType": "Failure Message", "name": NOPID}
check("a suite-level failure", eligible(*bundle(case("A/a()", "Failed", NOPID), extra=suite_failure)), False)
t, s, g = bundle(case("A/a()", "Failed", NOPID))
t["testNodes"][0]["children"][0]["children"][0]["children"][0]["children"] = [
    {"nodeType": "Repetition", "name": "1", "result": "Failed", "children": [{"nodeType": "Failure Message", "name": "XCTAssertTrue failed"}]}]
check("a nested failure under an unknown node", eligible(t, s, g), False)
t, s, g = bundle(case("A/a()", "Failed", NOPID))
t["testNodes"][0]["children"][0]["children"][0]["children"][0]["children"][0]["children"] = [{"nodeType": "Attachment", "name": "x"}]
check("a failure message with details", eligible(t, s, g), False)
t, s, g = run14(); s["failedTests"] = 4
check("summary count disagrees", eligible(t, s, g), False)
t, s, g = run14(); s["testFailures"].append({"targetName": "HerdrUITests", "testIdentifierString": "A/a()", "failureText": "XCTAssertTrue failed"})
check("summary holds another failure", eligible(t, s, g), False)
t, s, g = run14(); s["testFailures"][0]["targetName"] = "HerdrFontTests"
check("summary failure from another target", eligible(t, s, g), False)
t, s, g = run14(); s["testFailures"] = []
check("summary lists no failures", eligible(t, s, g), False)
skipped = case("A/s()", "Skipped"); skipped["children"] = [{"nodeType": "Skip Message", "name": "Test skipped - iPad only"}]
check("a skipped case alongside lost launches", eligible(*bundle(case("A/a()", "Failed", NOPID), skipped)), True)
warning = {"nodeType": "Runtime Warning", "name": "Publishing changes from background threads", "children": [{"nodeType": "Source Code Reference", "name": "x.swift:1"}]}
check("a runtime warning alongside lost launches", eligible(*bundle(case("A/a()", "Failed", NOPID), extra=warning)), True)
hidden = {"nodeType": "Runtime Warning", "name": "w", "children": [{"nodeType": "Failure Message", "name": "XCTAssertTrue failed"}]}
check("a failure hidden in a runtime warning", eligible(*bundle(case("A/a()", "Failed", NOPID), extra=hidden)), False)
stray = case("A/p()", "Passed"); stray["children"] = [{"nodeType": "Skip Message", "name": "x"}]
check("a skip message on a passed case", eligible(*bundle(case("A/a()", "Failed", NOPID), stray)), False)
check("another bundle id", eligible(*run14(), app="inc.simcast.other"), False)
check("unreadable tests", eligible([], *run14()[1:]), False)
check("no test nodes", eligible({"testNodes": []}, *run14()[1:]), False)
# Round 2 of the review gate: each shape it reproduced.
t, s, g = bundle(case("A/a()", "Failed", NOPID)); t["testNodes"][0]["children"][0]["children"][0]["children"][0]["children"][0]["details"] = "herdrup crashed"
check("details on a launch failure", eligible(t, s, g), False)
t, s, g = bundle(case("A/a()", "Failed", NOPID)); t["testNodes"][0]["children"][0]["children"].append({"nodeType": "Test Suite", "name": "B", "result": "Failed", "children": [case("B/b()", "Passed")]})
check("a failed suite with no failed case", eligible(t, s, g), False)
check("a runner error carrying a cancel", eligible(*bundle(case("A/a()", "Failed", NOPID), case("HerdrUITests-Runner (21391) encountered an error", "Failed", "Testing was canceled"))), False)
t, s, g = run14(); s["testFailures"].pop()
check("summary missing a failure", eligible(t, s, g), False)
t, s, g = run14(); s["testFailures"][0]["failureText"] = ASSERTION
check("summary with another message for a case", eligible(t, s, g), False)
t, s, g = run14(); g["issues"]["errorSummaries"]["_values"] = [{"message": {"_value": "Test runner exited before starting test execution"}}]
check("an action-level error", eligible(t, s, g), False)
t, s, g = run14(); g["actions"]["_values"][0]["actionResult"]["issues"] = {"errorSummaries": {"_values": [{"message": {"_value": "x"}}]}}
check("an action result error", eligible(t, s, g), False)
t, s, g = run14(); g["actions"]["_values"][0]["actionResult"]["status"]["_value"] = "succeeded"
check("an action that succeeded", eligible(t, s, g), False)
t, s, g = bundle(case("A/a()", "Failed", NOPID)); g["actions"]["_values"][0]["actionResult"]["status"]["_value"] = "cancelled"
check("a cancelled action without a timeout", eligible(t, s, g, timed_out=False), False)
check("a cancelled action after a timeout", eligible(t, s, g, timed_out=True), True)
t, s, g = run14(); g["issues"]["testFailureSummaries"]["_values"].pop()
check("action record missing a failure", eligible(t, s, g), False)
t, s, g = run14(); g["issues"]["testFailureSummaries"]["_values"].append({"testCaseName": {"_value": "A.a()"}, "message": {"_value": "XCTAssertTrue failed"}})
check("action record with another failure", eligible(t, s, g), False)
t, s, g = run14(); t["testNodes"][0]["children"][0]["name"] = "HerdrFontTests"
check("failures in another bundle", eligible(t, s, g), False)
print(f"ok: {len(checks)} cases")
