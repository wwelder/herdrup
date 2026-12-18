#!/usr/bin/env bash
#
# Archive the Herdr (Herdrup) iOS app for App Store / TestFlight and, optionally,
# upload it. Runs on the MAC (needs Xcode + xcodegen) — it cannot run on Linux,
# where the app is authored, so this script IS the archive lane, kept in-repo and
# reviewable rather than hidden in Xcode UI. See docs/testflight-lane.md.
#
# SIGNING AND UPLOAD both go through the Mac's signed-in Xcode account (Apple ID).
# `-allowProvisioningUpdates` creates/renews the Apple Distribution certificate +
# App Store provisioning profile from that account session, and `destination:
# upload` distributes through the same account. NO App Store Connect API key is used
# or needed here — deliberately: passing an API key to `-exportArchive` makes it
# perform distribution *signing*, not upload only, which would require the key to
# hold cloud-managed-distribution/provisioning access an individual or non-Admin key
# may lack. (For a fully-headless CI without an interactive account, see the
# alternative in docs/testflight-lane.md: a manually-installed distribution cert +
# profile plus an upload-only Transporter step with the API key.)
#
# Usage:
#   scripts/testflight.sh                         # archive + export a signed .ipa (no upload)
#   TESTFLIGHT_UPLOAD=1 scripts/testflight.sh     # ...and upload to TestFlight
#   PLATFORM=mac TESTFLIGHT_UPLOAD=1 scripts/testflight.sh   # the Mac build (Mac Catalyst)
#
# PLATFORM=mac archives the same scheme for Mac Catalyst and exports a .pkg. The app record
# needs its macOS platform added in App Store Connect first. Automatic signing also needs one
# Mac registered on the team to make the Mac Catalyst profile: on a team that has none, run
# once with REGISTER_DEVICE=1. That first does a signed Debug build for THIS Mac, which is what
# makes Xcode register it as a development device (an archive does not, with or without
# -allowProvisioningDeviceRegistration).
#
# Upload requires the App Store Connect app record for inc.simcast.herdrup to exist.
set -euo pipefail
cd "$(dirname "$0")/.."
# Files the build writes take the caller's umask, and codesign writes
# _CodeSignature/CodeResources with it. Under umask 077 the Mac .pkg then carried an
# owner-only CodeResources and Apple rejected the build (ITMS-90255, build
# 20261216211758): the installer installs it as root, so the app could not verify
# its own signature.
umask 022

# Fails on any file or folder under $1 that other users cannot read or enter (ITMS-90255).
# `awk 'NR<=20'` caps the listing but reads it all: `head` would end the pipe early
# (SIGPIPE under pipefail) and the script would exit before printing anything.
require_readable() {
  local bad
  bad=$(find "$1" \( -type f ! -perm -004 \) -o \( -type d ! -perm -005 \) | awk 'NR<=20')
  [ -z "$bad" ] || { echo "error: not readable by other users (ITMS-90255):" >&2; echo "$bad" >&2; exit 1; }
}

# The same for a built .pkg: every path in its payload's bill of materials, folders
# needing read AND enter. A package whose bill of materials cannot be read fails.
require_readable_pkg() {
  local tmp bom modes bad="" count=0
  tmp=$(mktemp -d)
  pkgutil --expand "$1" "$tmp/x" || { rm -rf "$tmp"; echo "error: cannot expand $1" >&2; exit 1; }
  while IFS= read -r bom; do
    modes=$(lsbom -p Mf "$bom" 2>/dev/null) || modes=""
    [ -n "$modes" ] || { rm -rf "$tmp"; echo "error: cannot read the bill of materials $bom" >&2; exit 1; }
    count=$((count + 1))
    bad+=$(printf '%s\n' "$modes" | awk '/^d/ ? $1 !~ /^d......r.x/ : $1 !~ /^.......r/')$'\n'
  done < <(find "$tmp/x" -name Bom)
  rm -rf "$tmp"
  [ "$count" -gt 0 ] || { echo "error: no bill of materials in $1" >&2; exit 1; }
  [ -z "${bad//[$'\n']/}" ] || { echo "error: $1 installs files other users cannot read (ITMS-90255):" >&2; printf '%s' "$bad" | awk 'NF && ++n<=20' >&2; exit 1; }
}

SCHEME="${SCHEME:-Herdr}"
CONFIG="${CONFIG:-Release}"
BUILD_DIR="${BUILD_DIR:-build}"
PLATFORM="${PLATFORM:-ios}"
case "$PLATFORM" in
  ios) DESTINATION='generic/platform=iOS'; ARCHIVE="$BUILD_DIR/Herdr.xcarchive"; EXPORT_DIR="$BUILD_DIR/export" ;;
  mac) DESTINATION='generic/platform=macOS,variant=Mac Catalyst'; ARCHIVE="$BUILD_DIR/HerdrMac.xcarchive"; EXPORT_DIR="$BUILD_DIR/export-mac" ;;
  *) echo "error: PLATFORM must be ios or mac, not '$PLATFORM'" >&2; exit 1 ;;
esac
UPLOAD="${TESTFLIGHT_UPLOAD:-0}"

# Each TestFlight build needs a unique, monotonic build number. Default to a
# second-precision timestamp, always in Pacific time whatever the Mac's own zone,
# so every upload sorts on one clock. For rapid successive uploads or
# reproducibility pass a durable CI counter via BUILD_NUMBER (the caller owns
# uniqueness then).
# ponytail: wall clock, so the hour repeated when daylight saving ends can sort a
# later upload below an earlier one; pass BUILD_NUMBER by hand in that hour.
BUILD_NUMBER="${BUILD_NUMBER:-$(TZ=America/Los_Angeles date +%Y%m%d%H%M%S)}"

command -v xcodegen >/dev/null || { echo "error: xcodegen not found (brew install xcodegen)" >&2; exit 1; }

echo "==> xcodegen generate"
xcodegen generate
for plist in App/Info.plist HerdrWidgets/Info.plist HerdrNotificationService/Info.plist HerdrShareExtension/Info.plist; do
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUMBER" "$plist"
done

if [ "$PLATFORM" = "mac" ] && [ "${REGISTER_DEVICE:-0}" = "1" ]; then
  echo "==> register this Mac (a signed Debug build for it)"
  xcodebuild build \
    -project Herdr.xcodeproj \
    -scheme "$SCHEME" \
    -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m),variant=Mac Catalyst" \
    -derivedDataPath "$BUILD_DIR/register-mac" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration
fi

echo "==> archive ($PLATFORM, $CONFIG, build $BUILD_NUMBER)"
xcodebuild archive \
  -project Herdr.xcodeproj \
  -scheme "$SCHEME" \
  -configuration "$CONFIG" \
  -destination "$DESTINATION" \
  -archivePath "$ARCHIVE" \
  -derivedDataPath "$BUILD_DIR/dd-release-$PLATFORM" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  -allowProvisioningUpdates

# Export signs and packages from the archive: its products must be readable by all.
# A file's mode is not part of its code signature, so this does not invalidate it.
chmod -R u+rwX,go+rX "$ARCHIVE/Products"
require_readable "$ARCHIVE/Products"

if [ "$UPLOAD" = "1" ]; then
  echo "==> export + upload via the signed-in Xcode account"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist ci/ExportOptions-upload.plist \
    -exportPath "$EXPORT_DIR" \
    -allowProvisioningUpdates
  echo "==> uploaded (build $BUILD_NUMBER). It appears in TestFlight after Apple finishes processing."
  # Uploaded: archive, export and release DerivedData are dead weight (~1.5 GB a build).
  rm -rf "$ARCHIVE" "$EXPORT_DIR" "$BUILD_DIR/dd-release-$PLATFORM"
else
  echo "==> export the signed package (no upload)"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist ci/ExportOptions.plist \
    -exportPath "$EXPORT_DIR" \
    -allowProvisioningUpdates
  IPA="$(find "$EXPORT_DIR" -maxdepth 1 \( -name '*.ipa' -o -name '*.pkg' \) 2>/dev/null | head -1 || true)"
  [ -n "$IPA" ] || { echo "error: no .ipa or .pkg produced in $EXPORT_DIR" >&2; exit 1; }
  case "$IPA" in *.pkg) require_readable_pkg "$IPA" ;; esac
  echo "==> archived + exported: $IPA (build $BUILD_NUMBER)"
  echo "    Set TESTFLIGHT_UPLOAD=1 to upload. Upload needs the App Store Connect"
  echo "    app record for inc.simcast.herdrup."
fi
