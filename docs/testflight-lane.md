# TestFlight / App Store distribution lane (Herdrup)

How a signed build of the herdr iOS app (`inc.simcast.herdrup`, marketed **Herdrup**)
reaches TestFlight. The app is authored on Linux; the archive runs on a Mac, so the
lane is reviewable in-repo config + a workflow, not Xcode-UI state.

## Primary lane — headless GitHub Actions (no developer Mac)

`.github/workflows/testflight.yml` (GitHub Actions, macOS runner), on
`workflow_dispatch` or a `v*` tag:

- **Signs MANUALLY** from a distribution certificate + provisioning profile imported
  from the repo's `testflight` GitHub **Environment** into a throwaway keychain.
- Uses a **dedicated `Distribution` build configuration** (project.yml) so the manual
  profile is scoped to the Herdr **app target** and never touches the SwiftPM
  dependency targets (swift-crypto / swift-nio via Citadel) — libraries that "do not
  support provisioning profiles" and would otherwise fail the archive.
- Archives → exports → uploads → **verifies at the destination**: polls `/v1/builds`
  and requires the build to reach `READY_FOR_BETA_TESTING` / `IN_BETA_TESTING` (failing
  loudly on `FAILED` / `INVALID` / `MISSING_EXPORT_COMPLIANCE`), so a green run always
  means the build actually arrived — not just that the pipeline was green.
- **No developer Mac touches the signing material.** The Apple **Distribution
  certificate + provisioning profile are created on Linux** via `openssl` + the App
  Store Connect API key (the recipe the keephair seat proved). The team distribution
  cert is shared across the owner's apps; herdr's profile is `Herdrup App Store`
  against `inc.simcast.herdrup`.

**Environment secrets** (`testflight`, scoped to main + `v*` tags — a feature-branch
run cannot read them): `DIST_CERT_P12_BASE64`, `DIST_CERT_PASSWORD`,
`KEYCHAIN_PASSWORD`, `APPLE_TEAM_ID`, `APP_STORE_CONNECT_ISSUER_ID`,
`APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_P8_BASE64`, `PROVISIONING_PROFILE_BASE64`,
`PROVISIONING_PROFILE_NAME`.

## The Mac build

`PLATFORM=mac TESTFLIGHT_UPLOAD=1 scripts/testflight.sh` archives the same scheme for Mac
Catalyst and uploads a `.pkg` through the guarded release command. The app record needs
its macOS platform in App Store Connect, and the team needs one registered Mac for the Mac
Catalyst profile (`REGISTER_DEVICE=1` once registers the Mac the script runs on, through a
signed Debug build for it). The Mac build signs with `App/HerdrMac.entitlements`
(the iOS entitlements plus the App Sandbox with outgoing network, microphone, camera and
user-selected files) and carries no extensions. The GitHub Actions lane above builds iOS only.

## Signing config (project.yml)

- Base `DEVELOPMENT_TEAM: A2Z7279M5Q` + `CODE_SIGN_STYLE: Automatic` — **inert for the
  buildbox's iphonesimulator build** (the simulator is never code-signed).
- `Distribution` config (release-type): manual signing on the app target
  (`CODE_SIGN_STYLE: Manual`, `PROVISIONING_PROFILE_SPECIFIER: "Herdrup App Store"`,
  `CODE_SIGN_IDENTITY: "Apple Distribution"`). Used only by the CI archive.
- `Release` stays automatic — it belongs to the Mac fallback lane, not the CI.
- The share extension (`inc.simcast.herdrup.share`) uses its own manual distribution profile.
  The main app and share extension both require `group.inc.simcast.herdrup`; the owner
  registers and associates the group in Apple Developer before the first release. The
  profile helper enables the capability, replaces profiles missing that group, and checks
  the decoded profile entitlements before signing. Widgets and the notification service
  do not join this group.
- Both targets use the main app's existing Keychain access group
  `$(AppIdentifierPrefix)inc.simcast.herdrup`, preserving existing credential items.
  Only connection metadata moves to App Group defaults when the updated app first opens.
  All extension versions are stamped to match the app before archive/export.

## Export compliance

`ITSAppUsesNonExemptEncryption = false` (project.yml). herdr uses only standard,
published encryption (AES/SSH via a standard library — no proprietary or custom crypto),
which qualifies for the standard mass-market exemption (EAR Category 5 Part 2) — the
declaration used by essentially every SSH client on the App Store. Owner-approved
determination, 2026-08-05. The stricter `true` value was tried first but requires a full
CCATS filing to upload (App Store Connect altool error 90592), disproportionate for
standard encryption of this kind.

**Confirmed for the public release.** This paragraph used to end by saying a public App
Store release "should confirm the self-classification paperwork with a compliance
specialist" — written when the app only shipped to TestFlight, and therefore stale from
the moment 1.0.3 reached the App Store on 2026-09-03. The owner has since confirmed the
self-classification for a public release (org directive 110552), which closes that
deferral. Being exact about what the confirmation is: it is the owner's own determination
as the responsible party. **No compliance specialist has reviewed it**, and nothing here
should be read as a specialist opinion. The declaration value is unchanged.

The CI verifier still fails loudly on `MISSING_EXPORT_COMPLIANCE` as a backstop. See
Apple's [export-compliance guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations).

## Local Mac releases

Use `scripts/testflight.sh` for an automatic Release archive and local export.
Set `TESTFLIGHT_UPLOAD=1` only for an authorized upload. Hosted CI is independent.

Set `MAC_RELEASE_TOOL` to the absolute path of the shared `mac-release`
executable. The release workspace resolves it from
`$BASECO_ROOT/knowledge-graph/skills/mac-app-release/scripts/mac-release` by default.
Configure its Team key for the team in the export plist. A locked or unknown
console or keychain state stops the release. After an interruption check App
Store Connect for the build number before retrying. Never retry with a bare export.

## What the owner set up (one-time)

1. The App Store Connect **app record** for `inc.simcast.herdrup` (name Herdrup) —
   created in the ASC web UI, because Apple's API forbids app creation (POST /v1/apps →
   403; GET/UPDATE only).
2. The `testflight` environment **secrets** (the nine above; the private keys never
   transit a pane/transcript — written repo-to-repo).
3. (No per-build export-compliance answer is needed — `ITSAppUsesNonExemptEncryption =
   false` declares the standard-encryption exemption up front, so internal builds are
   testable on upload.)

The bundle id, the shared distribution certificate, and the `Herdrup App Store` profile
are created via the ASC API on Linux, not by hand.

The app embeds two extensions, each signed with its own App Store profile in the
`Distribution` configuration (project.yml), and each needs an explicit entry in the
export options' `provisioningProfiles` and the same `CFBundleVersion` as the app:

| Target | Bundle id | Profile |
|---|---|---|
| `HerdrWidgets` (Live Activity) | `inc.simcast.herdrup.widgets` | `Herdrup Widgets App Store` |
| `HerdrNotificationService` (question buttons, #483) | `inc.simcast.herdrup.notificationservice` | `Herdrup Notification Service App Store` |

Neither extension needs a capability: the notification service extension registers its
categories through the shared notification center, with no App Group. testflight.yml
handles both the same way (Option B, owner-approved; the notification service extension
was added by the owner on 2026-10-23): `.github/scripts/ensure_extension_profile.py
widgets notificationservice` creates each explicit App ID if missing (team A2Z7279M5Q,
no capabilities), reuses or creates its App Store profile with the existing Apple
Distribution certificate, and installs it; the generated `ExportOptions.plist` names
both profiles; and the build-number step stamps `CFBundleVersion` into
`HerdrWidgets/Info.plist` and `HerdrNotificationService/Info.plist`. If the ASC key
cannot create an App ID or profile, that step fails loudly and the owner mints it.

## Verification

- Every change must keep the buildbox iphonesimulator build green at the exact head (the
  signing config is inert there).
- The full archive/export/upload + the destination check run on GitHub Actions from
  **main** (the environment secrets are gated to main + `v*` tags), so a run on main is
  the end-to-end gate.
