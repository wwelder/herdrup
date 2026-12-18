#!/usr/bin/env python3
"""Sort the crash-check step's report files into red and listed (one path per stdin line).

Prints one line per file: `red<TAB>path<TAB>why` or `listed<TAB>path<TAB>what`.
Fail-closed: a file is only listed when it is
  - an .ips whose header says it is a process inside the iOS simulator (platform 7)
    named in SIMULATOR_DAEMONS: iOS system services that crash on every hosted runner
    (main run 49833715993) whatever the app does; or
  - an .ips of a process inside the iOS simulator (platform 7), in the runner user's
    folder, that the job's own simctl shutdown killed: EXC_CRASH SIGKILL with LIBXPC's
    XPC_EXIT_REASON_SIGTERM_TIMEOUT (it missed the SIGTERM grace), and either
      - timestamped after the stop step started (STOP_STARTED, epoch seconds, that step's
        output; without it, no report is the stop step's kill), or
      - within MID_JOB_WINDOW seconds after ui-shard.sh began a shutdown of the very device
        it ran on, one simctl reported done, of a process launched before that shutdown
        (procLaunch; so not one from a later boot of the device) (its coalition names the UDID; SHUTDOWNS, the
        lines "UDID epoch-seconds" in TestReceipts/simulator-shutdowns.txt; without the
        file, no report is a mid-job kill); or
  - a host .diag resource report of a known event (RESOURCE_EVENTS, e.g. "disk writes")
    with "Action taken: none": a process used more of a resource than macOS expects and
    was left running; not a crash; or an empty hidden host .diag (".name_....diag" in
    SYSTEM_REPORTS), such a report still being written when the job scans; or
  - a host ExcUserFault_*.ips whose header says platform 1 (macOS), a macOS
    os_version and is_simulated 1 (a fault report: the process was not terminated), in
    either folder: macOS agents that run as the runner user write theirs to the runner
    user's (main run 50016383903), and a simulator process says platform 7; or
  - in the system's report folder (SYSTEM_REPORTS; simulator processes report to the
    runner user's), a host JetsamEvent-*.ips with bug_type 298 and no platform other
    than macOS (the host's memory-pressure snapshot; a kill that matters shows as a
    failed result).
Anything else, an unreadable file or one this cannot parse, is red: a process outside
SIMULATOR_DAEMONS that crashed outside those two shutdowns, or died any other way, is red.
"""
import datetime
import json
import os
import re
import sys

SIMULATOR_DAEMONS = {
    "AppIntentsLiveEntityService",
    "Family",
    "SettingsSearchReindexService",
    "Spotlight",
    "fileindexerd",
    "intelligencetasksd",
    "searchd",
    "webbookmarksd",
    # Killed when the job's stop step shuts the simulator down and they miss the SIGTERM
    # timeout (EXC_CRASH SIGKILL, XPC_EXIT_REASON_SIGTERM_TIMEOUT; main run 49858196360).
    "dtdeviceinfod",
    "logd",
    "nsurlsessiond",
    # The same shutdown kills, main run 49889109316.
    "SafariBookmarksSyncAgent",
    "akd",
    "calaccessd",
    "filecoordinationd",
    "hybridsearchd",
    "passwordbreachd",
    "siriactionsd",
    "managedassetsd",  # iPad, the same run
    # The same kill when ui-shard.sh shuts the iPhone down after its app round, before the
    # stop step (main run 49956283808, iphone-app).
    "appconduitd",
    "mediaanalysisd",
    "rapportd",
    "cfprefsd",  # the same kill, main run 50055142652 (iphone-app)
    "WidgetRenderer_Default",  # the same kill, main run 50077591562 (iphone-app)
    # Apple's Photos wallpaper extension, killed by FrontBoard's scene-update watchdog
    # (0x8BADF00D, over its 10 s) while the iPad 11-inch booted (main run 49976855972).
    "PhotosPosterProvider",
    # Its emoji wallpaper sibling, the same watchdog kill while the iPhone booted (main run
    # 49995016785, iphone-terminal).
    "EmojiPosterExtension",
    # The same watchdog kill (scene-update / scene-create, 0x8BADF00D) of Apple's Unity
    # wallpaper poster and the Calendar app, under host memory pressure (ktriageinfo
    # mach_vm_allocate_kernel failed) mid-job (main run 50166003293, iphone-terminal).
    "RhizomePoster",
    "MobileCal",
    # WidgetKit's timeline daemon, which hosts the app's HerdrWidgets: SIGABRT on its own
    # scheduled-refresh queue (com.apple.chronod.nextScheduledTimelineRefresh), an
    # unrecognized selector while it released an XPC activity's criteria block; Apple
    # frames only, no app image loaded (main run 50218364470, iPad 11-inch desktop
    # reference round). The widget extension crashes under its own name: still red.
    "chronod",
}
IOS_SIMULATOR = 7
MACOS = 1
SYSTEM_REPORTS = "/Library/Logs/DiagnosticReports/"
RESOURCE_EVENTS = {"disk writes", "cpu usage", "wakeups"}
STOP_STARTED = None  # set by main() from the STOP_STARTED environment variable
SHUTDOWNS = []  # (UDID, epoch seconds): set by main() from SHUTDOWNS_FILE
SHUTDOWNS_FILE = "TestReceipts/simulator-shutdowns.txt"
# Main run 50233952991's apsd died 4 s after its device's shutdown began; the stop step's
# kills land within ~20 s.
MID_JOB_WINDOW = 300


def from_macos(header, need_platform):
    """The header positively says macOS: an integer platform 1 (required, or if present)
    and an os_version that starts with "macOS "."""
    if "platform" in header:
        if type(header["platform"]) is not int or header["platform"] != MACOS:
            return False
    elif need_platform:
        return False
    os_version = header.get("os_version")
    return isinstance(os_version, str) and os_version.startswith("macOS ")


def killed_at_shutdown(header, text):
    """The report's own fields say the job's simctl shutdown killed it: SIGKILL after the
    SIGTERM timeout, at or after the stop step started, or soon after a recorded mid-job
    shutdown of the device the process ran on."""
    if STOP_STARTED is None and not SHUTDOWNS:
        return False
    try:
        when = datetime.datetime.strptime(header.get("timestamp"), "%Y-%m-%d %H:%M:%S.%f %z")
        body = json.loads(text.split("\n", 1)[1])
    except (TypeError, ValueError, IndexError):
        return False
    if not isinstance(body, dict):
        return False
    exception, termination = body.get("exception"), body.get("termination")
    try:  # a mid-job kill must be of a process already running when the shutdown began
        launched = datetime.datetime.strptime(body.get("procLaunch"), "%Y-%m-%d %H:%M:%S.%f %z").timestamp()
    except (TypeError, ValueError):
        launched = None
    return (isinstance(exception, dict) and isinstance(termination, dict)
            and exception.get("type") == "EXC_CRASH" and exception.get("signal") == "SIGKILL"
            and termination.get("namespace") == "LIBXPC"
            and termination.get("indicator") == "XPC_EXIT_REASON_SIGTERM_TIMEOUT"
            and ((STOP_STARTED is not None and when.timestamp() >= STOP_STARTED)
                 or any(body.get("coalitionName") == "com.apple.CoreSimulator.SimDevice." + udid
                        and began <= when.timestamp() <= began + MID_JOB_WINDOW
                        and launched is not None and launched < began
                        for udid, began in SHUTDOWNS)))


def classify(path):
    try:
        with open(path, "rb") as f:
            head = f.read().decode("utf-8", "replace")  # whole file: a .diag's every line counts
    except OSError as e:
        return "red", f"unreadable: {e.strerror}"
    if path.endswith(".ips"):
        try:
            header = json.loads(head.split("\n", 1)[0])
        except ValueError:
            return "red", "crash report with no readable header"
        if not isinstance(header, dict):
            return "red", "crash report header is not an object"
        name = header.get("app_name") or header.get("name")
        if not isinstance(name, str):
            name = repr(name)
        base = os.path.basename(path)
        on_host = path.startswith(SYSTEM_REPORTS)
        if (base.startswith("ExcUserFault_") and from_macos(header, need_platform=True)
                and type(header.get("is_simulated")) is int and header["is_simulated"] == 1):
            return "listed", f"host fault report, process not terminated: {name}"
        if (on_host and base.startswith("JetsamEvent-") and header.get("bug_type") == "298"
                and from_macos(header, need_platform=False)):
            return "listed", "host memory-pressure report (JetsamEvent)"
        if header.get("platform") == IOS_SIMULATOR and name in SIMULATOR_DAEMONS:
            return "listed", f"iOS simulator system daemon {name} (bug_type {header.get('bug_type')})"
        if (not on_host and type(header.get("platform")) is int and header["platform"] == IOS_SIMULATOR
                and killed_at_shutdown(header, head)):
            return "listed", f"iOS simulator process {name} killed by the job's simulator shutdown (SIGTERM timeout)"
        return "red", f"{name} (platform {header.get('platform')}, bug_type {header.get('bug_type')})"
    if path.endswith(".diag"):
        if path.startswith(SYSTEM_REPORTS) and os.path.basename(path).startswith(".") and not head:
            return "listed", "host resource report still being written (empty hidden .diag)"
        fields = {}
        for line in head.splitlines():
            key, sep, value = line.partition(":")
            if sep:
                fields.setdefault(key.strip(), []).append(value.strip())
        events, actions = fields.get("Event", []), fields.get("Action taken", [])
        if len(events) == 1 and len(actions) == 1 and events[0] in RESOURCE_EVENTS and actions[0] == "none":
            return "listed", f"host resource report: {fields.get('Command', ['?'])[0]}, {events[0]}, action taken: none"
        return "red", f".diag that is not one known resource report left running (events {events!r}, actions taken {actions!r})"
    return "red", "not a known report kind"


def main():
    # Odd bytes in a path or header must not stop the sort: escape them, never raise.
    sys.stdin.reconfigure(errors="surrogateescape")
    sys.stdout.reconfigure(errors="backslashreplace")
    global STOP_STARTED
    # Only the exact form the stop step writes (epoch seconds, 3 decimals): anything else,
    # such as a cut-off write, counts as no output, and then no report is the stop step's kill.
    started = os.environ.get("STOP_STARTED", "")
    STOP_STARTED = float(started) if re.fullmatch(r"[0-9]{10}\.[0-9]{3}", started) else None
    # The same exact form for each mid-job shutdown, one ASCII record per "\n" as
    # ui-shard.sh writes them; any other record, or odd bytes, grants nothing and stops nothing.
    global SHUTDOWNS
    try:
        with open(SHUTDOWNS_FILE, "rb") as f:
            records = f.read().split(b"\n")
    except OSError:
        records = []
    SHUTDOWNS = [(m[1].decode(), float(m[2])) for m in
                 (re.fullmatch(rb"([0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}) ([0-9]{10}\.[0-9]{3})", r) for r in records) if m]
    for path in sys.stdin.read().splitlines():
        if path:
            try:
                verdict, why = classify(path)
            except Exception as e:  # one odd file must not hide the others: red, keep going
                verdict, why = "red", f"could not sort: {type(e).__name__}: {e}"
            print(f"{verdict}\t{path}\t{why}")


if __name__ == "__main__":
    main()
