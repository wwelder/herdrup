#!/usr/bin/env bash
# Runs one simulator shard of the CI device suite. ci.yml runs the shards as
# parallel jobs; each job has already built the app and test bundles into .build-dd
# (build-for-testing) and exported IPHONE_UDID / IPAD_UDID.
#
#   iphone-terminal  TERMINAL_CLASSES, then ChatViewTests and PagingTests in rounds of
#                    their own, on iPhone
#   iphone-app       HerdrFontTests, then StatusMotionTests in its own round, then
#                    every other HerdrUITests class on iPhone, then the SwiftTerm UIKit API
#                    tests on iPhone
#   ipad             iPad-specific rounds, then the SwiftTerm UIKit API tests on iPad
#   settings-build   optimized simulator build; CI caches its products before testing
#   settings-gram    iPad Settings resize/resume regression using that Distribution build
#                    with the device-sized stack (herdrup#416), even on cache hits
#   focused          ONLY_SUITE on ONLY_DEVICE (manual dispatch)
#
# The iPhone rounds are complementary BY CONSTRUCTION: iphone-terminal runs exactly
# TERMINAL_CLASSES plus ChatViewTests and PagingTests, while iphone-app skips those same
# identifiers, so a new test class lands in iphone-app
# without anyone listing it. A misspelled or renamed entry would silently drop that class, so
# iphone-terminal fails unless its result bundles show every listed class executed tests.
set -uo pipefail

shard="${1:?usage: ui-shard.sh iphone-terminal|iphone-app|ipad|settings-build|settings-gram|focused}"
TERMINAL_CLASSES=(TerminalControlTests TerminalResizeTests TerminalSearchTests TerminalSelectionTests)
mkdir -p TestReceipts

TIMEOUT_BIN=$(command -v timeout || command -v gtimeout || true)
if [ -z "$TIMEOUT_BIN" ]; then
  echo "::error::no timeout binary; per-suite budgets would be unenforceable"
  exit 1
fi

PROJECT=(-project Herdr.xcodeproj -scheme Herdr
  -derivedDataPath .build-dd -clonedSourcePackagesDirPath SourcePackages
  CODE_SIGNING_ALLOWED=NO)

# Build the optimized simulator products; tests use the generated .xctestrun below.
# Only the selected simulator architecture runs this test. Distribution otherwise builds
# an unused x86_64 copy on the arm64 hosted runner (baseline 38829646885).
SETTINGS_PROJECT=(-project Herdr.xcodeproj -scheme Herdr -configuration Distribution
  -derivedDataPath .build-dd-settings-stack -clonedSourcePackagesDirPath SourcePackages
  ENABLE_TESTABILITY=YES 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG'
  ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO)

recorder=
# BOUNDED: SIGINT asks the recorder to finish the video; one that never exits is killed
# after 60 s. Run 40728450580's iPad shard (Xcode 27.1) logged "simulator ... failed to
# become ready within 5m" for iPadResize while recordVideo ran, then nothing for four hours
# until the 255m job timeout: its receipts hold a 0-byte terminal-resize-iPad.mp4 next to
# an unfinished terminal-resize-iPad.mp4.sb-* temp file, so the recorder never exited and
# the old bare `wait` here never returned.
stop_recording() {
  if [ -n "$recorder" ]; then
    kill -INT "$recorder" 2>/dev/null || true
    local waited=0
    while kill -0 "$recorder" 2>/dev/null && [ "$waited" -lt 60 ]; do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$recorder" 2>/dev/null; then
      echo "::warning::screen recorder $recorder did not stop within 60 s of SIGINT; killed (video incomplete)"
      kill -KILL "$recorder" 2>/dev/null || true
    fi
    wait "$recorder" 2>/dev/null || true
    recorder=
  fi
}
trap stop_recording EXIT

# Bound the entire boot request + readiness wait, not just xcodebuild. A stuck
# CoreSimulator must leave time for receipt upload. TERM gets 15 s before KILL.
# First-boot data migration took 5m41s in run 38916529804. Each device's first (cold)
# boot gets 10m; later readiness checks of the same device keep the shorter 5m.
# Per device, because settings-gram cold-boots the iPad and then the iPhone.
cold_booted=" "
# Devices that bootstatus reported ready earlier in this job. A later round on one of them
# asks CoreSimulator nothing: on Xcode 27, with the screen recorder running, the second
# readiness check of an iPad that had just been reported ready hung its whole 5m in three
# focused iPad runs in a row (40828227115, 40834877074 with empty logs; 40839462725, whose
# stamped log shows the hang is the first command, `simctl list devices`, and a 60 s
# bounded `simctl list` before it timed out too). A later round therefore asks only the
# bounded service probe below, and boots again a device that it does not list as Booted
# (a shutdown, or a CoreSimulator that restarted).
ready_devices=" "
# After bootstatus reports a device ready (and the screen recorder starts), CoreSimulator
# can stop answering every simctl request for minutes on Xcode 27: the ipad shard of
# 40827550901 waited 3.5 min for its second readiness check to print anything; focused
# iPad runs waited past 5m in that check (above) and, with the check skipped, in
# `simctl install` (40844294026, and 40822219713 / 40823615938 with no recorder at all).
# So an install first waits until the service answers a cheap query. Each probe is
# bounded so a wedged one is abandoned, and the busiest processes are logged while the
# service is silent, as the receipt of what it is busy with. Free when it answers.
# The answer is kept in `service_devices`.
service_settle_budget=900
service_devices=
wait_for_simulator_service() {
  local log="$1" start probe=0
  start=$(date +%s)
  while :; do
    probe=$((probe + 1))
    if service_devices=$("$TIMEOUT_BIN" --signal=TERM --kill-after=5s 30s xcrun simctl list devices 2>/dev/null); then
      echo "$(date -u +%FT%TZ) CoreSimulator answered after $(( $(date +%s) - start )) s ($probe probes)" | tee -a "$log"
      return 0
    fi
    if [ $(( $(date +%s) - start )) -ge "$service_settle_budget" ]; then
      echo "::error::CoreSimulator did not answer simctl within ${service_settle_budget}s of the boot; see $log"
      return 1
    fi
    {
      echo "$(date -u +%FT%TZ) probe $probe: simctl list did not answer in 30 s; busiest processes:"
      ps -axo pid,etime,pcpu,rss,comm | sort -k3 -nr | head -8
    } >>"$log" 2>&1
  done
}
boot_simulator() {
  local udid="$1" log="$2" status=0 budget=10m
  case "$ready_devices" in *" $udid "*)
    echo "$(date -u +%FT%TZ) $udid was ready earlier in this job: bounded probe, no bootstatus" | tee "$log"
    wait_for_simulator_service "$log" || return 1
    if printf '%s\n' "$service_devices" | grep -F "($udid)" | grep -qF "(Booted)"; then
      return 0
    fi
    echo "$(date -u +%FT%TZ) $udid is no longer Booted: booting it again" | tee -a "$log"
    ready_devices="${ready_devices/ $udid / }"
    ;;
  esac
  case "$cold_booted" in *" $udid "*) budget=5m ;; esac
  cold_booted="$cold_booted$udid "
  # Each step is stamped in the log before it starts: simctl's own output is block-buffered
  # into the pipe and lost when the timeout kills it, which left only empty logs to read.
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s "$budget" bash -c '
    # Boot only a device that is not booted; bootstatus is the readiness authority.
    # On Xcode 27, `simctl boot` of an iPad that had just finished booting hung with no
    # output: run 40728450580 (iPadResize-boot.log empty, "failed to become ready within
    # 5m") and run 40774306376 with no recorder running ("IPAD-REC-DIAG norec-boot
    # exit=124 secs=307"), while bootstatus on the same iPad answered "Device already
    # booted". Xcode 26 rejected the same call at once ("Unable to boot device in current
    # state: Booted"), which this used to rely on.
    echo "$(date -u +%FT%TZ) simctl list devices"
    if ! xcrun simctl list devices | grep -F "($1)" | grep -qF "(Booted)"; then
      echo "$(date -u +%FT%TZ) simctl boot $1"
      xcrun simctl boot "$1" || true
    fi
    echo "$(date -u +%FT%TZ) simctl bootstatus $1 -b"
    exec xcrun simctl bootstatus "$1" -b
  ' _ "$udid" 2>&1 | tee -a "$log" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "::error::simulator $udid failed to become ready within $budget (exit $status); see $log"
    # The receipt of the hang. Main run 50035031796's iPad cold boot printed nothing in its
    # 10m (bootstatus took 1-3 min in the runs before it), and its log held only the three
    # stamps above: what the host was busy with and CoreSimulator's own last words are the
    # evidence a next hang leaves. Bounded: neither asks CoreSimulator anything.
    {
      echo "$(date -u +%FT%TZ) busiest processes:"
      ps -axo pid,etime,pcpu,rss,comm | sort -k3 -nr | head -15
      echo "$(date -u +%FT%TZ) last lines of CoreSimulator.log:"
      tail -n 80 "$HOME/Library/Logs/CoreSimulator/CoreSimulator.log"
    } >>"$log" 2>&1 || true
    return 1
  fi
  # iOS shows a "Speed up your typing by sliding your finger…" tip over the first software
  # keyboard a device brings up (upstream 6f8ce98d: it covered the keyboard in
  # TerminalSelectionTests). The device's own preference marks it as seen; set after each
  # boot, in both domains iOS versions have read it from. Best effort.
  for domain in com.apple.keyboard.preferences com.apple.Preferences; do
    "$TIMEOUT_BIN" --signal=TERM --kill-after=5s 30s xcrun simctl spawn "$udid" defaults write "$domain" \
      DidShowContinuousPathIntroduction -bool true >>"$log" 2>&1 \
      || echo "$(date -u +%FT%TZ) could not mark the keyboard tip as seen in $domain" >>"$log"
  done
  ready_devices="$ready_devices$udid "
}

# Installs the app under test after boot and before xcodebuild's first launch, and fails
# the round if the install fails (herdrup#418). Run 39991292867: on a just cold-booted
# iPhone the first three GramTests timed out acquiring XCTest's background assertion while
# the home screen still showed the app as "Installing…". This only installs: nothing
# launches the app, so each test's first launch is still the real XCTest launch.
# xcodebuild installs the same build again; that install finds the system settled.
# Every round that launches an app through XCUIApplication on a booted simulator does this:
# run_suite (the Debug app) and the iPad Settings regression (the Distribution app).
# swiftterm_api runs package unit tests in a test host, with no app for XCUITest to launch.
APP_UNDER_TEST=.build-dd/Build/Products/Debug-iphonesimulator/Herdr.app
SETTINGS_APP_UNDER_TEST=.build-dd-settings-stack/Build/Products/Distribution-iphonesimulator/Herdr.app
install_app_under_test() {
  local udid="$1" log="$2" app="${3:-$APP_UNDER_TEST}" bundle_id start
  if [ ! -d "$app" ]; then
    echo "::error::app under test not found at $app"
    return 1
  fi
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist") || {
    echo "::error::cannot read CFBundleIdentifier from $app"
    return 1
  }
  echo "$(date -u +%FT%TZ) waiting for CoreSimulator to answer" >"$log"
  wait_for_simulator_service "$log" || return 1
  start=$(date +%s)
  echo "$(date -u +%FT%TZ) install $bundle_id from $app on $udid" >>"$log"
  if ! "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 5m \
      xcrun simctl install "$udid" "$app" >>"$log" 2>&1; then
    echo "::error::installing $bundle_id on $udid failed or timed out; see $log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) simctl install returned after $(( $(date +%s) - start )) s" >>"$log"
  # simctl install returns when installd is done; the container proves the system has it.
  # 5m, as the install. Run 40728450580 (Xcode 27.1, first install after a cold boot) logged
  # only the install line on two iPhones before "no app container ... (or the query timed
  # out)", 169 s and 204 s after the install began. The query prints the path or an error,
  # so an empty log means the old 1m bound killed it while the simulator was still busy;
  # the same run's other cold-boot install took 186 s against 26-84 s on Xcode 26.
  if ! "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 5m \
      xcrun simctl get_app_container "$udid" "$bundle_id" app >>"$log" 2>&1; then
    echo "::error::$bundle_id has no app container on $udid after install (or the query timed out); see $log"
    return 1
  fi
  echo "$(date -u +%FT%TZ) installed in $(( $(date +%s) - start )) s" | tee -a "$log"
}

# require_passed_result BUNDLE [COUNT]: an exit 0 counts only with a readable result that records
# at least one passed test and no failed one (exactly COUNT tests, all passed, when given); a
# missing or unreadable bundle fails the round.
require_passed_result() {
  local summary
  if ! summary=$("$TIMEOUT_BIN" --signal=TERM --kill-after=15s 300 \
      xcrun xcresulttool get test-results summary --path "$1" 2>/dev/null); then
    echo "::error::no readable result in $1"
    return 1
  fi
  python3 -c '
import json, sys
data = json.loads(sys.argv[2])
count = int(sys.argv[3]) if len(sys.argv) > 3 else None
bad = data.get("result") != "Passed" or data.get("failedTests") != 0 or not data.get("passedTests")
if count is not None:
    bad = bad or data.get("totalTestCount") != count or data.get("passedTests") != count
if bad:
    print("::error::%s: result %r, %r of %r tests passed, %r failed%s" % (sys.argv[1],
          data.get("result"), data.get("passedTests"), data.get("totalTestCount"),
          data.get("failedTests"), "" if count is None else "; %d must pass" % count))
    sys.exit(1)
' "$1" "$summary" ${2:+"$2"}
}

# Prints one -only-testing argument per failed test case in an .xcresult. A runner that
# crashes while bootstrapping is recorded as a failed "Test Case" named like
# "HerdrUITests-Runner (21391) encountered an error" (run 40728450580, iPhoneStatusMotion);
# passed to xcodebuild, it failed with "Unknown build action '(21391)'". Only Class/method
# identifiers are tests to rerun.
failed_tests() {
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 300 \
    xcrun xcresulttool get test-results tests --path "$1" 2>/dev/null | python3 -c '
import json, re, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
def walk(node, bundle):
    if node.get("nodeType") in ("UI test bundle", "Unit test bundle"):
        bundle = node.get("name")
    if node.get("nodeType") == "Test Case" and node.get("result") == "Failed" and bundle:
        identifier = node["nodeIdentifier"].removesuffix("()")
        if re.fullmatch(r"\w+/\w+", identifier):
            print("-only-testing:%s/%s" % (bundle, identifier))
    for child in node.get("children", []):
        walk(child, bundle)
for node in data.get("testNodes", []):
    walk(node, None)
'
}

# When XCTest lost track of a launch, the simulator's RunningBoard log of the round, for
# the cause: in main run 50204289206 (iPhoneAgentList) the app ran (spindump) while XCTest
# saw "does not have a process ID" and later "Failed to get background assertion", and the
# stuck instance failed every launch for 11 minutes. LOG is the round attempt's test log,
# RECEIPT the file to write.
launch_receipt() {
  local udid="$1" label="$2" since="$3" log="$4" receipt="$5"
  grep -qE "does not have a process ID|Failed to get background assertion" "$log" 2>/dev/null || return 0
  if "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 2m xcrun simctl spawn "$udid" log show --start "$since" --style compact \
      --predicate 'subsystem == "com.apple.runningboard" OR process == "runningboardd" OR process == "testmanagerd"' \
      >"$receipt" 2>&1; then
    echo "::warning::$label: XCTest lost track of an app launch; simulator RunningBoard log in $receipt"
    return 0
  fi
  echo "::warning::$label: XCTest lost track of an app launch; collecting the simulator RunningBoard log failed or timed out (partial output in $receipt)"
  return 1
}

# One infra retry per shard (orchestrator decision, 2026-12-18): a round whose every failure
# is XCTest losing the app's launch reruns once on a freshly booted simulator. Eligibility is
# Tools/ci/launch-loss.py's, fail-closed; never for an assertion failure or an app crash.
launch_loss_retries_left=1
# The job's ceiling, to keep a retry inside it: JOB_STARTED (epoch seconds, the workflow's
# first step) and JOB_TIMEOUT_MINUTES (its timeout-minutes). The steps after this script
# (screenshots, receipt upload, stop, crash check) keep LAUNCH_LOSS_RESERVE_MINUTES.
LAUNCH_LOSS_RESERVE_MINUTES=25

# launch_loss_eligible LABEL BUNDLE TIMED_OUT: the classifier's verdict on the attempt's
# result (its inputs are kept as $LABEL-lostlaunch-{tests,summary,action}.json).
launch_loss_eligible() {
  local label="$1" bundle="$2" timed_out="$3" bundle_id tests summary action
  [ -f "$APP_UNDER_TEST/Info.plist" ] || return 1
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_UNDER_TEST/Info.plist" 2>/dev/null) || return 1
  [ -n "$bundle_id" ] || return 1
  tests="TestReceipts/$label-lostlaunch-tests.json"
  summary="TestReceipts/$label-lostlaunch-summary.json"
  action="TestReceipts/$label-lostlaunch-action.json"
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 300 \
    xcrun xcresulttool get test-results tests --path "$bundle" >"$tests" 2>/dev/null || return 1
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 300 \
    xcrun xcresulttool get test-results summary --path "$bundle" >"$summary" 2>/dev/null || return 1
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 300 \
    xcrun xcresulttool get object --legacy --path "$bundle" --format json >"$action" 2>/dev/null || return 1
  python3 -I Tools/ci/launch-loss.py "$tests" "$summary" "$action" "$bundle_id" "$timed_out" | sed "s/^/$label: /"
  [ "${PIPESTATUS[0]}" -eq 0 ]
}

# A round's worst case beyond its budget: a 5m15s boot check, a 10m15s install and container
# check, and a 10m diagnostic rerun, rounded up.
ROUND_OVERHEAD_MINUTES=26
# The shard's worst case still ahead, in minutes: each shard below declares the sum of its
# rounds' budgets plus ROUND_OVERHEAD_MINUTES each, plus its SwiftTerm round; run_suite takes
# a round's share off when the round starts. Unset (a shard that declares none): no retry.
shard_worst_left=
# Whether the job has time for one more attempt of a round with BUDGET (e.g. 15m) and still
# for the shard's worst case after it and the reserve for the steps after the shard step.
launch_loss_time_left() {
  local budget="$1" minutes now deadline
  [[ "$budget" =~ ^[0-9]+m$ ]] || return 1
  [[ "${JOB_STARTED:-}" =~ ^[0-9]+$ ]] && [[ "${JOB_TIMEOUT_MINUTES:-}" =~ ^[0-9]+$ ]] || return 1
  # Negative: the shard's declaration is out of step with its rounds; no retry.
  [[ "$shard_worst_left" =~ ^[0-9]+$ ]] || return 1
  minutes=${budget%m}
  now=$(date +%s)
  deadline=$((JOB_STARTED + (JOB_TIMEOUT_MINUTES - LAUNCH_LOSS_RESERVE_MINUTES) * 60))
  [ $((now + (minutes + ROUND_OVERHEAD_MINUTES + shard_worst_left) * 60)) -le "$deadline" ]
}

# Terminate the app and shut the simulator down; true only when simctl then lists it Shutdown.
launch_loss_reset() {
  local udid="$1" bundle_id
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_UNDER_TEST/Info.plist" 2>/dev/null) &&
    { "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 1m xcrun simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1 || true; }
  "$TIMEOUT_BIN" --signal=TERM --kill-after=15s 2m xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  "$TIMEOUT_BIN" --signal=TERM --kill-after=5s 30s xcrun simctl list devices 2>/dev/null |
    grep -F "($udid)" | grep -qF "(Shutdown)"
}

# Keep a round's first attempt as $LABEL-lostlaunch.{log,xcresult} before its retry; true only
# when both moved (the retry writes the same names). On a failure the moves are undone.
launch_loss_archive() {
  local label="$1"
  [ ! -e "TestReceipts/$label-lostlaunch.log" ] && [ ! -e "TestReceipts/$label-lostlaunch.xcresult" ] || return 1
  mv "TestReceipts/$label-first.log" "TestReceipts/$label-lostlaunch.log" || return 1
  if ! mv "TestReceipts/$label-first.xcresult" "TestReceipts/$label-lostlaunch.xcresult"; then
    mv "TestReceipts/$label-lostlaunch.log" "TestReceipts/$label-first.log"
    return 1
  fi
}
launch_loss_unarchive() {
  local label="$1"
  mv "TestReceipts/$label-lostlaunch.log" "TestReceipts/$label-first.log" || true
  mv "TestReceipts/$label-lostlaunch.xcresult" "TestReceipts/$label-first.xcresult" || true
}

run_suite() {
  local label="$1" udid="$2" budget="$3"
  shift 3
  local status=0 attempt=first
  [ -n "${LAUNCH_LOSS_RETRIED:-}" ] && attempt=retry
  # A round its caller set up (desktop references: fresh install, appearance, status bar) or
  # records on video gets no infra retry: the retry would run without that setup.
  local retry_ok=1
  { [ -n "$recorder" ] || [ -n "${NO_LAUNCH_LOSS_RETRY:-}" ] || [ -n "${LAUNCH_LOSS_RETRIED:-}" ]; } && retry_ok=
  # This round's worst case is now under way (a retry was already counted by its check).
  if [ "$attempt" = first ] && [[ "$shard_worst_left" =~ ^-?[0-9]+$ ]] && [[ "$budget" =~ ^[0-9]+m$ ]]; then
    shard_worst_left=$((shard_worst_left - ${budget%m} - ROUND_OVERHEAD_MINUTES))
  fi
  # Boot outside the test deadline. Booting during the build was measured to slow both.
  boot_simulator "$udid" "TestReceipts/$label-boot.log" || return 1
  install_app_under_test "$udid" "TestReceipts/$label-install.log" || return 1
  local started
  started=$(date '+%Y-%m-%d %H:%M:%S')  # local time, as `log show --start` reads it
  # A WALL-CLOCK BOUND PER INVOCATION, so one wedged case cannot eat the job budget
  # and take the receipt upload down with it. Per-case allowances make xcodebuild
  # fail a stuck test with diagnostics instead of blocking to the deadline.
  "$TIMEOUT_BIN" --signal=INT "$budget" xcodebuild test-without-building "${PROJECT[@]}" \
      -destination "platform=iOS Simulator,id=$udid" \
      -parallel-testing-enabled NO \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath "TestReceipts/$label-first.xcresult" \
      "$@" 2>&1 | tee "TestReceipts/$label-first.log" | xcbeautify
  # Each command's status: the infra retry needs to know which one failed.
  local pipe=("${PIPESTATUS[@]}") one
  for one in "${pipe[@]}"; do [ "$one" -ne 0 ] && status=$one; done
  # The first case's result and time is the first real XCTest launch after install.
  grep -m1 -E "^Test Case '.*' (passed|failed|skipped) \(" "TestReceipts/$label-first.log" \
    | sed 's/^/first test after install: /' >>"TestReceipts/$label-install.log" || true
  [ "$status" -eq 0 ] && { require_passed_result "TestReceipts/$label-first.xcresult"; return; }
  stop_recording
  local receipt="TestReceipts/$label-launch.log" receipt_ok=
  [ "$attempt" = retry ] && receipt="TestReceipts/$label-retry-launch.log"
  launch_receipt "$udid" "$label" "$started" "TestReceipts/$label-first.log" "$receipt" && receipt_ok=1
  local timed_out=0
  { [ "$status" -eq 124 ] || [ "$status" -eq 130 ]; } && timed_out=1
  # The infra retry: only xcodebuild failing its tests (65) or the round's own timeout (124),
  # with tee and xcbeautify fine; then the classifier, the job's time left, and a simulator
  # that really shut down. Otherwise the failure stands, below.
  if [ -n "$retry_ok" ] && [ "$launch_loss_retries_left" -gt 0 ] &&
      [ "${pipe[1]:-1}" -eq 0 ] && [ "${pipe[2]:-1}" -eq 0 ] &&
      { [ "${pipe[0]}" -eq 65 ] || [ "${pipe[0]}" -eq 124 ]; } &&
      launch_loss_eligible "$label" "TestReceipts/$label-first.xcresult" "$([ "${pipe[0]}" -eq 124 ] && echo 1 || echo 0)"; then
    if ! launch_loss_time_left "$budget"; then
      echo "::warning::$label: every failure is a lost app launch, but the job's time is not shown to cover an infra retry (the shard's declared worst case still ahead: ${shard_worst_left:-none}m); the failure stands"
    elif ! launch_loss_archive "$label"; then
      echo "::warning::$label: every failure is a lost app launch, but its first attempt could not be kept for an infra retry; the failure stands"
    elif ! launch_loss_reset "$udid"; then
      launch_loss_unarchive "$label"
      echo "::warning::$label: every failure is a lost app launch, but the simulator did not shut down for an infra retry; the failure stands"
    else
      launch_loss_retries_left=$((launch_loss_retries_left - 1))
      ready_devices="${ready_devices/ $udid / }"
      local evidence="the first attempt is in \`TestReceipts/$label-lostlaunch.*\`"
      if [ -n "$receipt_ok" ]; then
        evidence="$evidence, its RunningBoard log in \`$receipt\`"
      else
        evidence="$evidence; its RunningBoard log was not collected"
      fi
      echo "::warning::INFRA RETRY $label: every failure is XCTest losing the app's launch; the simulator was shut down and the round reruns once from boot (first attempt kept as $label-lostlaunch.*)"
      [ -n "${GITHUB_STEP_SUMMARY:-}" ] &&
        echo "- **Infra retry:** \`$label\` rerun once after XCTest lost the app's launch; $evidence." >>"$GITHUB_STEP_SUMMARY"
      local retried=0
      LAUNCH_LOSS_RETRIED=1 run_suite "$label" "$udid" "$budget" "$@" || retried=$?
      [ -n "${GITHUB_STEP_SUMMARY:-}" ] &&
        echo "  - its rerun $([ "$retried" -eq 0 ] && echo passed || echo "failed; the round is red")." >>"$GITHUB_STEP_SUMMARY"
      return "$retried"
    fi
  fi
  if [ "$timed_out" -eq 1 ]; then
    # A timeout is a failure on its own evidence; a rerun would spend the budget again
    # (the infra retry above is the one exception: a round that only lost app launches).
    echo "::error::$label exceeded its ${budget} budget; see TestReceipts/$label-first.log"
    return 1
  fi
  echo "::error::$label first run failed; the failure stands. Rerunning only the failed tests for raw diagnostics"
  local failed
  failed=$(failed_tests "TestReceipts/$label-first.xcresult")
  if [ -z "$failed" ]; then
    echo "::warning::$label: no failed test case recorded in the result bundle; no diagnostic rerun"
    return 1
  fi
  echo "$failed" | tee "TestReceipts/$label-diagnostic-selection.txt"
  # Diagnostics only: the failed tests usually rerun in 1-3 min. A short cap keeps a
  # pathological rerun from eating the job budget that the receipt upload needs.
  # shellcheck disable=SC2086 # one -only-testing argument per line
  "$TIMEOUT_BIN" --signal=INT 10m xcodebuild test-without-building "${PROJECT[@]}" \
      -destination "platform=iOS Simulator,id=$udid" \
      -parallel-testing-enabled NO \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance 300 \
      -maximum-test-execution-time-allowance 600 \
      -resultBundlePath "TestReceipts/$label-diagnostic.xcresult" \
      $failed 2>&1 | tee "TestReceipts/$label-diagnostic.log" >/dev/null || true
  return 1
}

# Fails unless every class named after the bundle executed at least one test in it.
check_classes_ran() {
  local bundle="$1"
  shift
  xcrun xcresulttool get test-results tests --path "$bundle" 2>/dev/null |
    python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    print("::error::no readable result bundle to check " + ", ".join(sys.argv[1:]) + " against")
    sys.exit(1)
ran = set()
def walk(node, suite):
    if node.get("nodeType") == "Test Suite":
        suite = node.get("name")
    if node.get("nodeType") == "Test Case" and node.get("result") != "Skipped" and suite:
        ran.add(suite)
    for child in node.get("children", []):
        walk(child, suite)
for node in data.get("testNodes", []):
    walk(node, None)
missing = [name for name in sys.argv[1:] if name not in ran]
for name in missing:
    print(f"::error::{name} executed no tests in this round; the listed name no longer matches a class, so that class falls through to the iphone-app catch-all round")
sys.exit(1 if missing else 0)
' "$@"
}

# Herdrup Desktop's reference screenshots (DesktopReferenceShots, herdrup-desktop#16) on
# one reference iPad. The pictures must be the same on every run, so the app starts from a
# fresh install (no UserDefaults left by earlier rounds), the device is dark, and the status
# bar is pinned: 9:41, full battery, charged, no cellular, three Wi-Fi bars. simctl takes
# only a plain time here: it rejected both ISO date-times (`…Z` and `…+00:00`) as "non-ISO"
# on this image (runs 40681584968, 40685403456). The override is listed into the receipts,
# which design/reference/agent-list/manifest.json records, and cleared afterwards so later
# rounds on the device see the real status bar.
DESKTOP_REFERENCE_STATUS_BAR=(--time 9:41 --batteryLevel 100 --batteryState charged
  --cellularMode notSupported --wifiBars 3)
desktop_reference_round() {
  local label="$1" udid="$2" bundle_id status=0
  boot_simulator "$udid" "TestReceipts/$label-boot.log" || return 1
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_UNDER_TEST/Info.plist") || return 1
  xcrun simctl uninstall "$udid" "$bundle_id" >/dev/null 2>&1 || true
  xcrun simctl ui "$udid" appearance dark || return 1
  xcrun simctl status_bar "$udid" override "${DESKTOP_REFERENCE_STATUS_BAR[@]}" || return 1
  {
    echo "xcrun simctl status_bar <udid> override ${DESKTOP_REFERENCE_STATUS_BAR[*]}"
    xcrun simctl status_bar "$udid" list
  } | tee "TestReceipts/$label-status-bar.txt"
  NO_LAUNCH_LOSS_RETRY=1 run_suite "$label" "$udid" 15m -only-testing:HerdrUITests/DesktopReferenceShots || status=1
  check_classes_ran "TestReceipts/$label-first.xcresult" DesktopReferenceShots || status=1
  xcrun simctl status_bar "$udid" clear || true
  xcrun simctl ui "$udid" appearance light || true
  return "$status"
}

swiftterm_api() {
  local device="$1" udid="$2"
  (
    cd Vendor/SwiftTerm || exit 1
    xcodebuild -list -json > ../../TestReceipts/SwiftTermSchemes.json
    scheme=$(python3 - <<'PY'
import json
with open("../../TestReceipts/SwiftTermSchemes.json") as source:
    result = json.load(source)
schemes = next((result[key]["schemes"] for key in ("workspace", "project") if key in result), [])
for candidate in ("SwiftTerm", "SwiftTerm-Package"):
    if candidate in schemes:
        print(candidate)
        break
else:
    raise SystemExit("::error::SwiftTerm package test scheme unavailable")
PY
    ) || exit 1
    # Build outside the timed test window.
    if ! "$TIMEOUT_BIN" --signal=INT 10m xcodebuild build-for-testing -scheme "$scheme" \
        -destination "platform=iOS Simulator,id=$udid" \
        -derivedDataPath ../../.build-dd-swiftterm \
        CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/SwiftTermUIKit-$device-build.log" | xcbeautify; then
      echo "::error::SwiftTerm test build failed; see TestReceipts/SwiftTermUIKit-$device-build.log"
      exit 1
    fi
    label="SwiftTermUIKit-$device"
    # No install_app_under_test here: these are package unit tests, and no XCUIApplication
    # launches an app, so the cold-boot install race (#418) does not apply.
    boot_simulator "$udid" "../../TestReceipts/$label-boot.log" || exit 1
    if ! "$TIMEOUT_BIN" --signal=INT 15m xcodebuild test-without-building -scheme "$scheme" \
        -destination "platform=iOS Simulator,id=$udid" \
        -parallel-testing-enabled NO \
        -test-timeouts-enabled YES \
        -only-testing:SwiftTermTests/TerminalViewGeometryTests \
        -derivedDataPath ../../.build-dd-swiftterm \
        -resultBundlePath "../../TestReceipts/$label-first.xcresult" \
        CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/$label-first.log" | xcbeautify; then
      echo "::error::$label first run failed; collecting raw diagnostics without erasing failure"
      boot_simulator "$udid" "../../TestReceipts/$label-diagnostic-boot.log" || exit 1
      "$TIMEOUT_BIN" --signal=INT 15m xcodebuild test-without-building -scheme "$scheme" \
          -destination "platform=iOS Simulator,id=$udid" \
          -parallel-testing-enabled NO \
          -test-timeouts-enabled YES \
          -only-testing:SwiftTermTests/TerminalViewGeometryTests \
          -derivedDataPath ../../.build-dd-swiftterm \
          -resultBundlePath "../../TestReceipts/$label-diagnostic.xcresult" \
          CODE_SIGNING_ALLOWED=NO 2>&1 | tee "../../TestReceipts/$label-diagnostic.log" >/dev/null || true
      exit 1
    fi
    require_passed_result "../../TestReceipts/$label-first.xcresult"
  )
}

failed=0
case "$shard" in
  iphone-terminal)
    # Rounds 50 + 15 + 20 + 10 = 95m, plus 4 x ROUND_OVERHEAD_MINUTES. Keep in step with the rounds.
    shard_worst_left=199
    only=()
    for class in "${TERMINAL_CLASSES[@]}"; do only+=("-only-testing:HerdrUITests/$class"); done
    # 50m: main run 50035031796 took 36.4 min for this round (xcodebuild started to last
    # case); 50055142652 spent the same time per class (TerminalControlTests 1299 s in both)
    # but waited 5.8 min for xcodebuild's first case instead of 1.7, needed ~40.7 min and
    # ran out of the 40m in TerminalSelectionTests with every case passing.
    run_suite iPhoneTerminal "$IPHONE_UDID" 50m "${only[@]}" || failed=1
    check_classes_ran TestReceipts/iPhoneTerminal-first.xcresult "${TERMINAL_CLASSES[@]}" || failed=1
    # GramTests run in settings-gram: after #445 this shard had ~40 min of tests against
    # ~26 (iphone-app) and ~24 (ipad), and settings-stack finished in ~13 min (runs
    # 39128731625, 39132955146, 39137628334).
    # ChatViewTests (#485, ~3.5 min on a hosted runner) run here: in the app round they
    # pushed iPhoneApp to 29 min of tests against its 30 m budget, which run 39930335960
    # exceeded. This shard had ~18 min of tests in that run against 40 m.
    # 15m: on the Xcode 27 image this round took 551 s (CI 49722587441) and ran out of 10m
    # on its 21st of 23 cases (49737973027).
    run_suite iPhoneChat "$IPHONE_UDID" 15m -only-testing:HerdrUITests/ChatViewTests || failed=1
    check_classes_ran TestReceipts/iPhoneChat-first.xcresult ChatViewTests || failed=1
    # Chat UX owns a separate round so its keyboard/history checks cannot consume
    # the general app suite's existing 30-minute deadline. 20m (iPad's was 20m too, until main run 49889109316): round 4 added
    # three cases (colours 82 s, thought 36 s, SVG 50 s in run 40537708095) to the 478 s
    # the suite took in run 40470715282, and that run spent 874 s on 17 of its 19 cases,
    # so 15m ran out while the last case was launching.
    run_suite iPhoneChatUX "$IPHONE_UDID" 20m -only-testing:HerdrUITests/ChatUXSmokeTests || failed=1
    check_classes_ran TestReceipts/iPhoneChatUX-first.xcresult ChatUXSmokeTests || failed=1
    # PagingTests (~4.3 min) run here too: every class in the app round slowed together
    # from run to run (23.7, 26.9 and 29.0 min of tests in runs 39938860577, 39954390114
    # and 39966934030), and 39966934030 ran out of the 30 m on the last class. This shard
    # had ~26 min of tests in its slowest recent run (39944992620) against 40 m + 10 m.
    run_suite iPhonePaging "$IPHONE_UDID" 10m -only-testing:HerdrUITests/PagingTests || failed=1
    check_classes_ran TestReceipts/iPhonePaging-first.xcresult PagingTests || failed=1
    ;;
  iphone-app)
    # Rounds 10 + 10 + 15 + 55 + 15 (desktop references) = 105m, plus 5 x ROUND_OVERHEAD_MINUTES,
    # plus SwiftTerm (build 10 + test 15 + diagnostic 15, and a boot check) 46m. Keep in step.
    shard_worst_left=281
    run_suite font-contract "$IPHONE_UDID" 10m -only-testing:HerdrFontTests || failed=1
    # StatusMotionTests photograph shapes over time and wait out tab switches (~3.5 min on
    # a slow hosted runner): with them in the app round, #433's run 38703928881 ran out of
    # its 30 m on the last class.
    run_suite iPhoneStatusMotion "$IPHONE_UDID" 10m -only-testing:HerdrUITests/StatusMotionTests || failed=1
    # Round 4's agent-list classes own a round (#551, #552): with them in the app round, run
    # 40589424949 spent 1761 s on 84 cases (AgentFoldersTests 170 s, NeedsYouPillTests 122 s)
    # and ran out of the 30 m on the last class, every case passing.
    # 15m: main run 50016383903's round took ~8.5 min (34 s to the first case, 477 s of
    # cases); 50055142652 waited 80 s for the first case, ran AgentFoldersTests in 377 s
    # (324 s before), needed ~10.7 min and ran out of the 10m in NeedsYouPillTests with
    # every case passing.
    run_suite iPhoneAgentList "$IPHONE_UDID" 15m -only-testing:HerdrUITests/AgentFoldersTests \
      -only-testing:HerdrUITests/NeedsYouPillTests || failed=1
    check_classes_ran TestReceipts/iPhoneAgentList-first.xcresult AgentFoldersTests NeedsYouPillTests || failed=1
    skip=(-skip-testing:HerdrUITests/StatusMotionTests
      -skip-testing:HerdrUITests/ChatViewTests -skip-testing:HerdrUITests/ChatUXSmokeTests -skip-testing:HerdrUITests/PagingTests
      -skip-testing:HerdrUITests/AgentFoldersTests -skip-testing:HerdrUITests/NeedsYouPillTests
      -skip-testing:HerdrUITests/DesktopReferenceShots)
    for class in "${TERMINAL_CLASSES[@]}"; do skip+=("-skip-testing:HerdrUITests/$class"); done
    # 40m: on the Xcode 27 image every class ran slower. Run 40728450580 logged "iPhoneApp
    # exceeded its 30m budget" on its 79th case; its 69 cases that passed there and on
    # Xcode 26 took 1738 s against 1351 s in run 40686976698 (x1.29), whose whole round
    # took 25 min, so a green round now needs ~33 min.
    # 55m: main run 49889109316 spent 2334 s (38.9 min) on this round's tests against 40m;
    # 49956283808 ran its first 18 classes 6% slower (2115 s -> 2250 s), ran out of the 40m in
    # SettingsTests with every case passing, and needed ~41.5 min of tests for the round.
    run_suite iPhoneApp "$IPHONE_UDID" 55m -only-testing:HerdrUITests "${skip[@]}" || failed=1
    swiftterm_api iPhone "$IPHONE_UDID" || failed=1
    # Herdrup Desktop's 11-inch references; the 13-inch ones run in the ipad shard. This
    # shard had the most room (31 min against the ipad shard's 60 in run 40655871305).
    xcrun simctl shutdown "$IPHONE_UDID" >/dev/null 2>&1 || true
    desktop_reference_round iPad11DesktopReference "$IPAD11_UDID" || failed=1
    ;;
  ipad)
    # Rounds 25 + 35 + 5 + 5 + 5 + 35 + 15 (desktop references) + 5 = 130m, plus 8 x
    # ROUND_OVERHEAD_MINUTES, plus SwiftTerm 46m and the recording's first boot 11m. Keep in step.
    shard_worst_left=395
    boot_simulator "$IPAD_UDID" TestReceipts/iPadRecording-boot.log || exit 1
    # Parallel test clones are disabled, so the video records the tested device.
    xcrun simctl io "$IPAD_UDID" recordVideo TestReceipts/terminal-resize-iPad.mp4 \
      > TestReceipts/terminal-resize-iPad-video.log 2>&1 &
    recorder=$!
    run_suite iPadResize "$IPAD_UDID" 25m -only-testing:HerdrUITests/TerminalResizeTests || failed=1
    stop_recording
    if [ ! -s TestReceipts/terminal-resize-iPad.mp4 ]; then
      echo "::warning::iPad video unavailable; consult recording log and xcresult screenshots"
    fi
    # The iPhone shards keep their coordinate/keyboard receipts; these rounds cover
    # iPad's hardware-keyboard prerequisite and the iPad-only detail column.
    # Run 38862083708/4 spent 14m on passing cases before the old 15m cap cut off launch.
    # Leave room for the remaining cases; individual test limits and failures are unchanged.
    # 35m: on the Xcode 27 image 20m held 20 of its 29 cases (CI 49737973027; single
    # launches took up to 174 s).
    run_suite iPadControl "$IPAD_UDID" 35m -only-testing:HerdrUITests/TerminalControlTests || failed=1
    run_suite iPadSelectAgent "$IPAD_UDID" 5m -only-testing:HerdrUITests/SelectAgentFieldTests || failed=1
    # The needs-you pill pinned at the top of the sidebar (#551).
    run_suite iPadNeedsYouPill "$IPAD_UDID" 5m -only-testing:HerdrUITests/NeedsYouPillTests || failed=1
    # Agent folders in the sidebar (#552): a closed folder's counts, open in place, kept open.
    run_suite iPadAgentFolders "$IPAD_UDID" 5m \
      -only-testing:HerdrUITests/AgentFoldersTests/testClosedFolderShowsWaitingCountAndOpensOnTap || failed=1
    # 35m, as iPadControl: on the Xcode 27 image its 18 cases took 1,033 s of tests (main run
    # 49833715993), and main run 49889109316 spent 1,117 s on the first 15, each existence check
    # on the chat taking 7-11 s, so 20m cut off the 16th. Per-test limits are unchanged.
    run_suite iPadChatUX "$IPAD_UDID" 35m -only-testing:HerdrUITests/ChatUXSmokeTests || failed=1
    check_classes_ran TestReceipts/iPadChatUX-first.xcresult ChatUXSmokeTests || failed=1
    # Herdrup Desktop's 13-inch references, before AgentListChrome leaves a window behind.
    desktop_reference_round iPadDesktopReference "$IPAD_UDID" || failed=1
    # Last of the app rounds: AgentListChromeTests shrinks the app into a window on purpose,
    # and iPadOS keeps that window for later launches, even across a reinstall. Run
    # 40537708095 (and 40552658219, which uninstalled the app after this round) ran
    # NeedsYouPill and the first ChatUX cases in a 715-722 pt window: no room for the chat
    # column and pixel probes off the window, failing four ChatUX cases that pass full screen.
    run_suite iPadAgentListChrome "$IPAD_UDID" 5m -only-testing:HerdrUITests/AgentListChromeTests || failed=1
    swiftterm_api iPad "$IPAD_UDID" || failed=1
    ;;
  settings-build)
    # Build before booting: compiler and simulator compete for the hosted runner's CPUs.
    "$TIMEOUT_BIN" --signal=INT --kill-after=15s 40m \
        xcodebuild build-for-testing "${SETTINGS_PROJECT[@]}" \
        -destination "platform=iOS Simulator,id=$IPAD_UDID" \
        -only-testing:HerdrUITests/SettingsTests/testCompactSettingsSurviveResizeAndResume \
        2>&1 | tee TestReceipts/settings-device-stack-build.log | xcbeautify || failed=1
    ;;
  settings-gram)
    # Distribution, so the optimizer produces the frame sizes that overflowed a
    # device's 1008 KiB main stack; project.yml gives simulator builds that stack.
    # DEBUG keeps the screenshot fixtures; testability lets the UI tests attach.
    # The test-run file uses __TESTROOT__ paths, so Build/Products is self-contained.
    # Never infer a pass from a cache hit or fall back to a different configuration.
    # A missing prerequisite fails the shard but still lets GramTests below run: they
    # need neither the iPad nor the Distribution products.
    settings_runs=(.build-dd-settings-stack/Build/Products/Herdr_*.xctestrun)
    if [ "${#settings_runs[@]}" -ne 1 ] || [ ! -f "${settings_runs[0]}" ]; then
      echo "::error::expected one optimized Settings .xctestrun in Build/Products"
      failed=1
    elif ! boot_simulator "$IPAD_UDID" TestReceipts/settings-device-stack-boot.log; then
      failed=1
    elif ! {
        xcrun simctl uninstall "$IPAD_UDID" inc.simcast.herdrup 2>/dev/null || true
        xcrun simctl uninstall "$IPAD_UDID" inc.simcast.herdrup.uitests.xctrunner 2>/dev/null || true
        install_app_under_test "$IPAD_UDID" TestReceipts/settings-device-stack-install.log \
          "$SETTINGS_APP_UNDER_TEST"
      }; then
      failed=1
    else
      "$TIMEOUT_BIN" --signal=INT 40m xcodebuild test-without-building -xctestrun "${settings_runs[0]}" \
          -destination "platform=iOS Simulator,id=$IPAD_UDID" \
          -parallel-testing-enabled NO \
          -test-timeouts-enabled YES \
          -default-test-execution-time-allowance 300 \
          -maximum-test-execution-time-allowance 600 \
          -resultBundlePath TestReceipts/settings-device-stack.xcresult \
          -only-testing:HerdrUITests/SettingsTests/testCompactSettingsSurviveResizeAndResume \
          2>&1 | tee TestReceipts/settings-device-stack.log | xcbeautify || failed=1
      # Its exit status alone is no pass: the result must show the one regression passed.
      require_passed_result TestReceipts/settings-device-stack.xcresult 1 || failed=1
      # XCTest activation can restart a crashed app and still report a pass.
      # Without a readable export the guard cannot tell, so that fails the shard too.
      if ! xcrun xcresulttool export attachments \
          --path TestReceipts/settings-device-stack.xcresult \
          --output-path TestReceipts/settings-device-stack-crash-check >/dev/null; then
        echo "::error::could not export the Settings regression's attachments to check for crashes"
        failed=1
      else
        crashes=$(find TestReceipts/settings-device-stack-crash-check -name '*.ips')
        if [ -n "$crashes" ]; then
          echo "::error::Crashes attached to the Settings regression: $crashes"
          failed=1
        else
          echo "Settings device-stack regression: no crash reports attached"
        fi
      fi
    fi
    ;;
  focused)
    case "${ONLY_DEVICE:-iphone}" in
      ipad) label=iPad; udid="$IPAD_UDID" ;;
      *)    label=iPhone; udid="$IPHONE_UDID" ;;
    esac
    if [ "$ONLY_SUITE" = DesktopReferenceShots ] && [ "$label" = iPad ]; then
      # The references are a pair: both reference iPads, each under the pinned status bar.
      echo "::notice::focused dispatch: HerdrUITests/DesktopReferenceShots on both reference iPads"
      desktop_reference_round iPadDesktopReference "$IPAD_UDID" || failed=1
      xcrun simctl shutdown "$IPAD_UDID" >/dev/null 2>&1 || true
      # A shut-down device must be booted and checked again by any later round.
      ready_devices="${ready_devices/ $IPAD_UDID / }"
      desktop_reference_round iPad11DesktopReference "$IPAD11_UDID" || failed=1
    else
      # The iPad as the ipad shard prepares it: boot, then the screen recorder, then the
      # rounds. Focused iPad runs that went straight to the install (40822219713,
      # 40823615938) hung in `simctl install` for its whole 5m on Xcode 27; the ipad shard,
      # which starts the recorder first, installed the same build on the same device in
      # 17 s (40794761077). The video is also the receipt a focused iPad run lacked.
      if [ "$label" = iPad ]; then
        boot_simulator "$udid" TestReceipts/iPad-focused-recording-boot.log || exit 1
        xcrun simctl io "$udid" recordVideo TestReceipts/focused-iPad.mp4 \
          > TestReceipts/focused-iPad-video.log 2>&1 &
        recorder=$!
      fi
      echo "::notice::focused dispatch: HerdrUITests/$ONLY_SUITE on $label only"
      run_suite "$label-$ONLY_SUITE" "$udid" 25m "-only-testing:HerdrUITests/$ONLY_SUITE" || failed=1
      stop_recording
    fi
    ;;
  *)
    echo "::error::unknown shard $shard"
    exit 1
    ;;
esac
exit "$failed"
