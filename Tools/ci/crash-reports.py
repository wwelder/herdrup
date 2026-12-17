#!/usr/bin/env python3
"""Sort the crash-check step's report files into red and listed (one path per stdin line).

Prints one line per file: `red<TAB>path<TAB>why` or `listed<TAB>path<TAB>what`.
Fail-closed: a file is only listed when it is
  - an .ips whose header says it is a process inside the iOS simulator (platform 7)
    named in SIMULATOR_DAEMONS: iOS system services that crash on every hosted runner
    (main run 49833715993) whatever the app does; or
  - a host .diag resource report of a known event (RESOURCE_EVENTS, e.g. "disk writes")
    with "Action taken: none": a process used more of a resource than macOS expects and
    was left running; not a crash; or an empty hidden host .diag (".name_....diag" in
    SYSTEM_REPORTS), such a report still being written, that stays empty and hidden for
    PENDING_SECONDS (if it gains content or its final name, that is sorted instead); or
  - in the system's report folder (SYSTEM_REPORTS; simulator processes report to the
    runner user's), a host ExcUserFault_*.ips whose header says platform 1 (macOS) and
    is_simulated 1 (a fault report: the process was not terminated), or a host
    JetsamEvent-*.ips with bug_type 298 and no platform other than macOS (the
    host's memory-pressure snapshot; a kill that matters shows as a failed result).
Anything else, an unreadable file or one this cannot parse, is red. A new daemon is
red until named here in a PR.
"""
import json
import os
import sys
import time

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
}
IOS_SIMULATOR = 7
MACOS = 1
SYSTEM_REPORTS = "/Library/Logs/DiagnosticReports/"
RESOURCE_EVENTS = {"disk writes", "cpu usage", "wakeups"}
PENDING_SECONDS = 15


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


def pending(path):
    """An empty hidden host .diag is a report still being written: wait for its content or
    its final name (the same without the dot) and sort that; still empty means listed."""
    final = os.path.join(os.path.dirname(path), os.path.basename(path)[1:])
    for _ in range(PENDING_SECONDS):
        time.sleep(1)
        if os.path.exists(final):
            return classify(final)
        try:
            if os.path.getsize(path):
                return classify(path)
        except OSError:
            if os.path.exists(final):
                return classify(final)
            return "red", "a hidden report vanished without its final file"
    return "listed", f"host resource report still being written (empty for {PENDING_SECONDS} s)"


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
        if (on_host and base.startswith("ExcUserFault_") and from_macos(header, need_platform=True)
                and type(header.get("is_simulated")) is int and header["is_simulated"] == 1):
            return "listed", f"host fault report, process not terminated: {name}"
        if (on_host and base.startswith("JetsamEvent-") and header.get("bug_type") == "298"
                and from_macos(header, need_platform=False)):
            return "listed", "host memory-pressure report (JetsamEvent)"
        if header.get("platform") == IOS_SIMULATOR and name in SIMULATOR_DAEMONS:
            return "listed", f"iOS simulator system daemon {name} (bug_type {header.get('bug_type')})"
        return "red", f"{name} (platform {header.get('platform')}, bug_type {header.get('bug_type')})"
    if path.endswith(".diag"):
        if path.startswith(SYSTEM_REPORTS) and os.path.basename(path).startswith(".") and not head:
            return pending(path)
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
    for path in sys.stdin.read().splitlines():
        if path:
            try:
                verdict, why = classify(path)
            except Exception as e:  # one odd file must not hide the others: red, keep going
                verdict, why = "red", f"could not sort: {type(e).__name__}: {e}"
            print(f"{verdict}\t{path}\t{why}")


if __name__ == "__main__":
    main()
