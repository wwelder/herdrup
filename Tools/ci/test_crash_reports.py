"""python3 -I Tools/ci/test_crash_reports.py: the crash check's sorting, on report shapes seen on runners."""
import importlib.util
import json
import os
import tempfile

spec = importlib.util.spec_from_file_location("crash_reports", os.path.join(os.path.dirname(os.path.abspath(__file__)), "crash-reports.py"))
cr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cr)

d = tempfile.mkdtemp()


def report(name, text):
    path = os.path.join(d, name)
    with open(path, "w") as f:
        f.write(text)
    return path


# The system's report folder, as the sorter sees it: a separate temp folder here.
sysdir = tempfile.mkdtemp()
cr.SYSTEM_REPORTS = sysdir + "/"
cr.PENDING_SECONDS = 2
cr.time.sleep = lambda seconds: None


def host(name, text):
    path = os.path.join(sysdir, name)
    with open(path, "w") as f:
        f.write(text)
    return path


def ips(app, platform, bug="309"):
    return json.dumps({"app_name": app, "platform": platform, "bug_type": bug}) + "\n{\"procPath\":\"x\"}\n"


killed = "Command: Herdr\nEvent: cpu usage\nAction taken: Process killed\n"
host("finished_x.diag", killed)
diag = "Date/Time:        2026-12-16 15:36:53.803 +0000\nCommand:          SimRenderServer\nEvent:            disk writes\nAction taken:     none\n"
cases = {
    report("intelligencetasksd-1.ips", ips("intelligencetasksd", 7)): "listed",
    report("Spotlight-1.000.ips", ips("Spotlight", 7)): "listed",
    report("logd-1.ips", ips("logd", 7)): "listed",
    report("logd-host.ips", ips("logd", 1)): "red",
    host("ExcUserFault_nsattributedstringagent-1.ips", json.dumps({"is_simulated": 1, "app_name": "nsattributedstringagent", "platform": 1, "bug_type": "309", "os_version": "macOS 27.0.1 (26A434)"}) + "\n{}\n"): "listed",
    host("ExcUserFault_Herdr-1.ips", json.dumps({"app_name": "Herdr", "platform": 7, "bug_type": "309"}) + "\n{}\n"): "red",
    host("ExcUserFault_Herdr-2.ips", json.dumps({"is_simulated": 1, "app_name": "Herdr", "platform": 7}) + "\n{}\n"): "red",   # a simulator one
    report("ExcUserFault_x-3.ips", json.dumps({"is_simulated": 1, "app_name": "x", "platform": 1}) + "\n{}\n"): "red",          # user folder
    host("ExcUserFault_x-2.ips", json.dumps({"is_simulated": True, "app_name": "x", "platform": 1}) + "\n{}\n"): "red",
    host("JetsamEvent-1.ips", json.dumps({"bug_type": "298", "os_version": "macOS 27.0.1 (26A434)"}) + "\n{}\n"): "listed",
    host("JetsamEvent-3.ips", json.dumps({"bug_type": "298", "platform": 7}) + "\n{}\n"): "red",          # a simulator one
    report("JetsamEvent-4.ips", json.dumps({"bug_type": "298"}) + "\n{}\n"): "red",                       # user folder
    host("ExcUserFault_x-4.ips", json.dumps({"is_simulated": 1, "app_name": "x", "platform": True, "os_version": "macOS 27.0.1"}) + "\n{}\n"): "red",
    host("ExcUserFault_x-5.ips", json.dumps({"is_simulated": 1, "app_name": "x", "platform": 1}) + "\n{}\n"): "red",                 # no os_version
    host("JetsamEvent-5.ips", json.dumps({"bug_type": "298", "os_version": "iPhone OS 18.0"}) + "\n{}\n"): "red",
    host("JetsamEvent-6.ips", json.dumps({"bug_type": "298", "platform": True, "os_version": "macOS 27.0.1"}) + "\n{}\n"): "red",
    host("JetsamEvent-7.ips", json.dumps({"bug_type": "298"}) + "\n{}\n"): "red",                                                    # no os_version
    host("JetsamEvent-8.ips", json.dumps({"bug_type": "298", "platform": 1, "os_version": "macOS 27.0.1"}) + "\n{}\n"): "listed",
    host("JetsamEvent-9.ips", json.dumps({"bug_type": "298", "platform": None, "os_version": "macOS 27.0.1"}) + "\n{}\n"): "red",
    host("JetsamEvent-2.ips", json.dumps({"bug_type": "309", "app_name": "Herdr"}) + "\n{}\n"): "red",
    host("Herdr-JetsamEvent-1.ips", json.dumps({"bug_type": "298"}) + "\n{}\n"): "red",
    report("Spotlight-host.ips", ips("Spotlight", 1)): "red",          # a host process of that name
    report("Herdr-1.ips", ips("Herdr", 7)): "red",                     # our app
    report("HerdrUITests-Runner-1.ips", ips("HerdrUITests-Runner", 7)): "red",
    report("SpringBoard-1.ips", ips("SpringBoard", 7)): "red",         # not named
    report("broken.ips", "not json\n"): "red",
    report("SimRenderServer_x.diag", diag): "listed",
    report(".coresymbolicationd_x.diag", diag): "listed",
    report("odd.diag", "Command: x\n"): "red",
    host(".intelligenceplatformd_x.diag", ""): "listed",
    host(".finished_x.diag", ""): "red",  # its final file says the process was killed
    report(".elsewhere_x.diag", ""): "red",
    host("empty_x.diag", ""): "red",
    host(".killed_x.diag", "Command: Herdr\nEvent: cpu usage\nAction taken: Process killed\n"): "red",
    report("akd-1.ips", ips("akd", 7)): "listed",
    host(".x.ips", ""): "red",
    report("unknown-event.diag", diag.replace("disk writes", "something new")): "red",
    report("killed.diag", "Command: Herdr\nEvent: cpu usage\nAction taken: Process killed\n"): "red",
    report("cpu.diag", "Command: xcodebuild\nEvent: cpu usage\nAction taken: none\n"): "listed",
    report("null-header.ips", "null\n{}\n"): "red",
    report("array-header.ips", "[1]\n{}\n"): "red",
    report("array-name.ips", json.dumps({"app_name": ["Spotlight"], "platform": 7}) + "\n{}\n"): "red",
    report("object-name.ips", json.dumps({"app_name": {"a": 1}, "platform": 7}) + "\n{}\n"): "red",
    report("two-actions.diag", "Command: Herdr\nEvent: cpu usage\nAction taken: none\nAction taken: Process killed\n"): "red",
    report("two-events.diag", "Command: x\nEvent: disk writes\nEvent: something new\nAction taken: none\n"): "red",
    report("late-action.diag", "Command: Herdr\nEvent: cpu usage\nAction taken: none\n" + "x" * 70000 + "\nAction taken: Process killed\n"): "red",
    report("Herdr-1.crash", "Process: Herdr\n"): "red",
    report("something.txt", "x"): "red",
    os.path.join(d, "missing.ips"): "red",
}
for path, want in cases.items():
    got, why = cr.classify(path)
    assert got == want, f"{os.path.basename(path)}: {got} ({why}), want {want}"
# A hidden report that gains content (or vanishes) during the wait is sorted on that.
for content, gone, want in ((killed, False, "red"), (diag, False, "listed"), ("", True, "red")):
    late = host(".late_x.diag", "")
    def write(seconds, late=late, content=content, gone=gone):
        if gone:
            os.remove(late)
        else:
            with open(late, "w") as f:
                f.write(content)
    cr.time.sleep = write
    got, why = cr.classify(late)
    assert got == want, f"late {content!r}: {got} ({why}), want {want}"
cr.time.sleep = lambda seconds: None
extra = 3
# The script itself: a lone surrogate in a header must not stop the other files' lines.
import subprocess
import sys
odd = report("odd-name.ips", '{"app_name":"\\ud800","platform":7}\n{}\n')
herdr = report("Herdr-2.ips", ips("Herdr", 7))
out = subprocess.run([sys.executable, "-I", spec.origin], input=f"{odd}\n{herdr}\n", capture_output=True, text=True, check=True).stdout
assert [l.split("\t")[0] for l in out.splitlines()] == ["red", "red"], out
print(f"ok: {len(cases) + extra + 1} cases")
