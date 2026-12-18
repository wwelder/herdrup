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


def host(name, text):
    path = os.path.join(sysdir, name)
    with open(path, "w") as f:
        f.write(text)
    return path


def ips(app, platform, bug="309"):
    return json.dumps({"app_name": app, "platform": platform, "bug_type": bug}) + "\n{\"procPath\":\"x\"}\n"


diag = "Date/Time:        2026-12-16 15:36:53.803 +0000\nCommand:          SimRenderServer\nEvent:            disk writes\nAction taken:     none\n"
cases = {
    report("intelligencetasksd-1.ips", ips("intelligencetasksd", 7)): "listed",
    report("Spotlight-1.000.ips", ips("Spotlight", 7)): "listed",
    report("logd-1.ips", ips("logd", 7)): "listed",
    report("cfprefsd-1.000.ips", ips("cfprefsd", 7)): "listed",
    report("WidgetRenderer_Default-1.ips", ips("WidgetRenderer_Default", 7)): "listed",
    report("RhizomePoster-1.000.ips", ips("RhizomePoster", 7)): "listed",
    host("MobileCal-1.ips", ips("MobileCal", 7)): "listed",   # it wrote to the system folder
    report("MobileCal-mac.ips", ips("MobileCal", 1)): "red",
    report("chronod-1.ips", ips("chronod", 7)): "listed",
    report("chronod-mac.ips", ips("chronod", 1)): "red",
    report("HerdrWidgets-1.ips", ips("HerdrWidgets", 7)): "red",   # the app's own extension
    report("cfprefsd-host.ips", ips("cfprefsd", 1)): "red",          # the host's own one
    report("logd-host.ips", ips("logd", 1)): "red",
    host("ExcUserFault_nsattributedstringagent-1.ips", json.dumps({"is_simulated": 1, "app_name": "nsattributedstringagent", "platform": 1, "bug_type": "309", "os_version": "macOS 27.0.1 (26A434)"}) + "\n{}\n"): "listed",
    host("ExcUserFault_Herdr-1.ips", json.dumps({"app_name": "Herdr", "platform": 7, "bug_type": "309"}) + "\n{}\n"): "red",
    host("ExcUserFault_Herdr-2.ips", json.dumps({"is_simulated": 1, "app_name": "Herdr", "platform": 7}) + "\n{}\n"): "red",   # a simulator one
    report("ExcUserFault_x-3.ips", json.dumps({"is_simulated": 1, "app_name": "x", "platform": 1}) + "\n{}\n"): "red",          # user folder, no os_version
    # main run 50016383903: a macOS agent running as the runner user, in the user folder
    report("ExcUserFault_nsattributedstringagent-2.ips", json.dumps({"is_simulated": 1, "app_name": "nsattributedstringagent", "platform": 1, "bug_type": "309", "os_version": "macOS 27.0.1 (26A434)"}) + "\n{}\n"): "listed",
    report("ExcUserFault_Herdr-3.ips", json.dumps({"is_simulated": 1, "app_name": "Herdr", "platform": 7, "os_version": "macOS 27.0.1 (26A434)"}) + "\n{}\n"): "red",  # simulator, user folder
    report("ExcUserFault_x-6.ips", json.dumps({"is_simulated": 0, "app_name": "x", "platform": 1, "os_version": "macOS 27.0.1"}) + "\n{}\n"): "red",  # terminated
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
# Shutdown kills: platform 7, SIGKILL after the SIGTERM timeout, at or after the stop step.
def killed(app, when, signal="SIGKILL", indicator="XPC_EXIT_REASON_SIGTERM_TIMEOUT", platform=7, device=None,
           launched="2026-12-18 07:35:09.2186 +0000"):
    head = {"app_name": app, "platform": platform, "bug_type": "309", "timestamp": when}
    body = {"exception": {"type": "EXC_CRASH", "signal": signal},
            "termination": {"namespace": "LIBXPC", "indicator": indicator, "flags": 6, "code": 4}}
    if device:
        body["coalitionName"] = "com.apple.CoreSimulator.SimDevice." + device
    if launched:
        body["procLaunch"] = launched
    return json.dumps(head) + "\n" + json.dumps(body, indent=2) + "\n"


stop = 1797471200.5  # 2026-12-17 01:33:20.50 UTC
after, before = "2026-12-17 01:33:21.00 +0000", "2026-12-17 01:33:20.00 +0000"
shutdown = {
    report("brandnewd-1.ips", killed("brandnewd", after)): "listed",
    report("brandnewd-2.ips", killed("brandnewd", "2026-12-17 01:33:20.50 +0000")): "listed",
    report("brandnewd-3.ips", killed("brandnewd", before)): "red",  # before the stop step
    report("brandnewd-4.ips", killed("brandnewd", after, signal="SIGSEGV")): "red",
    report("brandnewd-5.ips", killed("brandnewd", after, indicator="XPC_EXIT_REASON_FAULT")): "red",
    report("brandnewd-6.ips", killed("brandnewd", after, platform=1)): "red",
    report("brandnewd-7.ips", killed("brandnewd", after, platform=True)): "red",
    report("brandnewd-8.ips", killed("brandnewd", "yesterday")): "red",
    report("brandnewd-9.ips", killed("brandnewd", after).split("\n")[0] + "\nnot json\n"): "red",
    host("brandnewd-10.ips", killed("brandnewd", after)): "red",  # simulator processes report to the user's folder
    report("Herdr-3.ips", killed("Herdr", after)): "listed",  # the app killed at shutdown is no crash either
}
cr.STOP_STARTED = stop
for path, want in shutdown.items():
    got, why = cr.classify(path)
    assert got == want, f"{os.path.basename(path)}: {got} ({why}), want {want}"
cr.STOP_STARTED = None  # no marker: nothing is a shutdown kill
got, why = cr.classify(report("brandnewd-11.ips", killed("brandnewd", after)))
assert got == "red", why
extra = len(shutdown) + 1
# A mid-job shutdown that ui-shard.sh recorded: only that device, only in the window after it
# (main run 50233952991: apsd on the iPhone, 4 s after the shard shut it down).
phone, pad = "8032D466-0CD8-413E-84DF-4E303703E126", "B2B45ECA-B121-42D8-86CA-3F787C0C0D54"
began = 1797583520.0  # 2026-12-18 08:45:20.00 UTC
mid = {
    report("apsd-1.000.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone)): "listed",
    report("apsd-2.ips", killed("apsd", "2026-12-18 08:50:20.00 +0000", device=phone)): "listed",  # 300 s
    report("apsd-3.ips", killed("apsd", "2026-12-18 08:50:21.00 +0000", device=phone)): "red",     # after the window
    report("apsd-4.ips", killed("apsd", "2026-12-18 08:45:19.00 +0000", device=phone)): "red",     # before it began
    report("apsd-5.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=pad)): "red",       # a device still running
    report("apsd-6.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000")): "red",                   # no coalition
    report("apsd-7.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone, signal="SIGABRT")): "red",
    host("apsd-8.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone)): "red",
    report("Herdr-4.ips", killed("Herdr", "2026-12-18 08:45:24.00 +0000", device=phone)): "listed",
    # Launched after the shutdown began (the device booted again): not that shutdown's kill.
    report("apsd-10.ips", killed("apsd", "2026-12-18 08:46:30.00 +0000", device=phone,
                                 launched="2026-12-18 08:45:40.0000 +0000")): "red",
    report("apsd-11.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone, launched=None)): "red",
    report("apsd-12.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone, launched="soon")): "red",
}
cr.SHUTDOWNS = [(phone, began)]
for path, want in mid.items():
    got, why = cr.classify(path)
    assert got == want, f"{os.path.basename(path)}: {got} ({why}), want {want}"
cr.SHUTDOWNS = []
extra += len(mid)
# The script itself: a lone surrogate in a header must not stop the other files' lines.
import subprocess
import sys
odd = report("odd-name.ips", '{"app_name":"\\ud800","platform":7}\n{}\n')
herdr = report("Herdr-2.ips", ips("Herdr", 7))
out = subprocess.run([sys.executable, "-I", spec.origin], input=f"{odd}\n{herdr}\n", capture_output=True, text=True, check=True).stdout
assert [l.split("\t")[0] for l in out.splitlines()] == ["red", "red"], out
# STOP_STARTED as the script reads it: only the stop step's exact form grants the exemption.
kill = report("brandnewd-12.ips", killed("brandnewd", after))
for value, want in (("1797471200.500", "listed"), ("179747120", "red"), ("1797471200.5", "red"),
                    ("", "red"), ("nan", "red"), ("1797471200.500\n", "red")):
    env = dict(os.environ, STOP_STARTED=value)
    out = subprocess.run([sys.executable, "-I", spec.origin], input=kill + "\n", env=env,
                         capture_output=True, text=True, check=True).stdout
    assert out.split("\t")[0] == want, f"STOP_STARTED={value!r}: {out}"
extra += 6
# The shutdowns file as the script reads it, from the job's working folder: exact lines only.
apsd = report("apsd-9.ips", killed("apsd", "2026-12-18 08:45:24.00 +0000", device=phone))
for line, want in ((f"{phone} 1797583520.000", "listed"), (f"{phone.lower()} 1797583520.000", "red"),
                   (f"{phone} 1797583520", "red"), (f"{pad} 1797583520.000", "red"),
                   (f"{phone} 1797583520.000 x", "red"), (None, "red"),
                   (f"{phone} 1797583520.000\vx", "red"), (f"{phone} 1797583520.000\r", "red"),
                   (f"\xff{phone} 1797583520.000", "red"), (f"\xff\n{phone} 1797583520.000", "listed")):
    work = tempfile.mkdtemp()
    if line is not None:
        os.mkdir(os.path.join(work, "TestReceipts"))
        with open(os.path.join(work, "TestReceipts", "simulator-shutdowns.txt"), "wb") as f:
            # \xff stands for a byte that is not UTF-8: written raw, not encoded.
            f.write(f"{pad} 1797583000.000\nnot a line\n{line}\n".encode("latin-1"))
    env = dict(os.environ, STOP_STARTED="")
    out = subprocess.run([sys.executable, "-I", spec.origin], input=apsd + "\n", env=env, cwd=work,
                         capture_output=True, text=True, check=True).stdout
    assert out.split("\t")[0] == want, f"shutdowns line {line!r}: {out}"
extra += 10
print(f"ok: {len(cases) + extra + 1} cases")
