#!/usr/bin/env python3
"""Sort the crash-check step's report files into red and listed (one path per stdin line).

Prints one line per file: `red<TAB>path<TAB>why` or `listed<TAB>path<TAB>what`.
Fail-closed: a file is only listed when it is
  - an .ips whose header says it is a process inside the iOS simulator (platform 7)
    named in SIMULATOR_DAEMONS: iOS system services that crash on every hosted runner
    (main run 49833715993) whatever the app does; or
  - a host .diag resource report of a known event (RESOURCE_EVENTS, e.g. "disk writes")
    with "Action taken: none": a process used more of a resource than macOS expects and
    was left running; not a crash.
Anything else, an unreadable file or one this cannot parse, is red. A new daemon is
red until named here in a PR.
"""
import json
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
}
IOS_SIMULATOR = 7
RESOURCE_EVENTS = {"disk writes", "cpu usage", "wakeups"}


def classify(path):
    try:
        with open(path, "rb") as f:
            head = f.read(65536).decode("utf-8", "replace")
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
        if header.get("platform") == IOS_SIMULATOR and name in SIMULATOR_DAEMONS:
            return "listed", f"iOS simulator system daemon {name} (bug_type {header.get('bug_type')})"
        return "red", f"{name} (platform {header.get('platform')}, bug_type {header.get('bug_type')})"
    if path.endswith(".diag"):
        fields = {}
        for line in head.splitlines()[:40]:
            key, sep, value = line.partition(":")
            if sep:
                fields.setdefault(key.strip(), value.strip())
        event, action = fields.get("Event"), fields.get("Action taken")
        if event in RESOURCE_EVENTS and action == "none":
            return "listed", f"host resource report: {fields.get('Command', '?')}, {event}, action taken: none"
        return "red", f".diag that is not a known resource report left running (event {event!r}, action taken {action!r})"
    return "red", "not a known report kind"


def main():
    for path in sys.stdin.read().splitlines():
        if path:
            try:
                verdict, why = classify(path)
            except Exception as e:  # one odd file must not hide the others: red, keep going
                verdict, why = "red", f"could not sort: {type(e).__name__}: {e}"
            print(f"{verdict}\t{path}\t{why}")


if __name__ == "__main__":
    main()
