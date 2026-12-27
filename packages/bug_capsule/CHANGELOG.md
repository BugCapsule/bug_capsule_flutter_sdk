## 0.6.0

- Redact card numbers written with supplementary Unicode digits and preserve adjacent text across mixed digit scripts.

- Add Experience Analytics (opt-in, off by default): `BugCapsuleExperience` with separate `analytics` and `recording` consent, start/stop, forward-only `identify`/`reset` with account-switch isolation, screen name overrides, typed custom events, untrusted outcomes and layout versions. Autocaptures app lifecycle, screen visits from `BugCapsuleNavigatorObserver` and `BugCapsuleGoRouter` (normalized route patterns), taps, double taps, long presses, swipes and scrolls from pointer events with text-free element keys, errors linked to monitoring event, trace and capsule ids, and frozen frames. Batches use a bounded on-disk queue with backoff and jitter and are deleted when consent is withdrawn, collection is switched off, local data is cleared or the project kill switch applies.
- Add optional session recording (off unless the app, the project, the user's `recording` consent and sampling allow it): masked JPEG frames from the layer tree at up to 2 fps, only on visual change. Text, text fields, images, platform views, video textures and `BugCapsuleMask` areas are masked on the device before encoding; frames whose masks cannot be determined are dropped.
- Experience Analytics privacy and consent rules shared with the other SDKs: consent choices are saved at once (withdrawal before `start()` deletes queued data), `identify` never links events buffered before it, secret-looking route segments become `:redacted`, decoration images are masked, and key values that could be UI text are hashed. Server answers follow the shared table (401 retried, 507 ends the recording).
- Experience Analytics recordings on iOS and macOS show the page again (the page-transition edge shadow no longer masks the whole frame); only decorations that can paint an image are masked, unknown decoration types over their own area, and `Ink` images and image `DecoratedSliver`s are masked. Offstage or never-shown routes no longer drop every frame; after 10 dropped frames in a row the session reports `partial` (or `unsupported_platform` before any frame was stored) until frames come out again; recovered frames are uploaded only after a batch has reported `recording` again. Hidden `IndexedStack` children are no longer masked over the visible one. Screen keys and element keys follow the backend's canonical normalization and are sent with `routeMode: native` (whitespace becomes a space instead of `-`; plain names keep `#` and `?`; numbers in any digit script are ids). Card numbers with separators of 1–3 characters (any kind of space, tab, dot, `+`, dash), in any digit script, also behind one or two percent-encodings, are redacted in routes, element keys, labels and property values (also integer values), before any length cut; event and outcome names carrying a secret are refused. The value of a secret-named `name=value` pair (`password=…`, `pin=…`) is redacted in keys, labels and property values while the name is kept; already redacted values are left as they are. Pairs are recognised by position rather than spelling (quoted values, index groups such as `user[password]=…`, `==`, `：`, `＝`, a tight `:`, `=>`, `->`, full-width names and soft hyphens), and `refresh`, `access`, `sig`, `key` and names containing `csrf`, `xsrf` or `signature` are secret names; a plain word after an auth scheme (`Token balance`) is kept, while a token-shaped value after a scheme word in any casing and any value after an `Authorization` name in any code spelling are redacted. Cards that mix digit scripts are caught, and labels that carry a secret are not sent. Keys and values sent are stable under the backend's normalization (a length cut never splits a marker). The app's own redaction rules (extra keys and patterns, including patterns that span the space after a scheme word) still apply on top; capsule, crash and network redaction is unchanged. Privacy vectors v7: HTML and JS whitespace escapes (`&nbsp;`, `&#32;`, `\u0020`) count as card separators; encoded pair separators (`&#61;`, `&#x3d;`, `&equals;`, `\u003d`, `\x3d`, `&#58;`, `&colon;`, `\u003a`) and invisible format characters (RLM, LRM, ZWSP, WJ, ALM, BOM) around a separator or before a quoted value no longer hide the value; digits glued to a secret name (`pin1234=`, `password2:`) no longer hide it; `password:/x` in a key makes the next segment the value; a pair behind three percent-encodings is found. When an app rule (extra keys) matches a pair in a label or property value, the whole value is redacted (a quoted value with its quotes), so a marker is never followed by the value it hides. On Flutter, app rules also apply to screen keys (stricter than iOS and Android). Privacy vectors v8 (D60): in labels and property values an unquoted value stops before the next secret pair glued to it after `/ = : > ;` or a format character (`password=x/token="v"` → `password=[REDACTED]/token="[REDACTED]"`), and a value ending in a mark right before a closed quoted string takes that string too (`password=xtoken="v"` → `password=[REDACTED]`); the same boundary applies when an app rule matches on the device. Privacy vectors v9 (D62): the boundary also covers `| + # ?`, tab and astral format characters; a value that is or ends in an auth scheme word takes the next token (`Authorization: x mode=Bearer abc…` → `Authorization: [REDACTED]`); up to three punctuation characters or a string prefix before an opening quote stay and the quoted value is redacted (`password=("v")` → `password=("[REDACTED]")`, `favcolor=@"v"` → `favcolor=@"[REDACTED]"` for an app extra key, which also matches `＝` and `->` now); a label, property value or URL property longer than 1,024 UTF-16 units becomes `[REDACTED]` before any rule runs, keys are cut to 1,024 units before normalization, and pair search and screen keys are linear, so a value costs well under 50 ms on the UI isolate (QA measured up to 130 s at 64K before). Each event has a 16 ms scrub budget on the UI isolate (D66): properties left when it is spent are dropped, and screen views and taps whose key took longer are dropped; `ExperienceStatus.propsDroppedBudget` and `eventsDroppedBudget` count them locally. A benign event with 50 long properties now takes about 5 ms in a debug build (80 ms before). Scrubbing no longer runs on the UI isolate (D68): `track`, `outcome`, `setScreenName`, route changes and taps only capture their values (copied, cut at 1,024 units, about 0.02–0.3 ms per call) and a long-lived background isolate scrubs them within 250 ms per event (fail closed, counted); Flutter web scrubs one value per idle slot. Events keep their order, and raw values stay in memory until scrubbed (never persisted or sent; discarded when capture stops or consent is withdrawn). Benign events of 50 mixed-script 256-unit properties no longer lose properties. GitHub fine-grained tokens (`github_pat_…`) are redacted again in properties, labels, screen and element keys (a speed precheck skipped them), and a test now derives the precheck list from the rules. Runs of soft hyphens, `_`, `.` or `-` next to a separator no longer take seconds (pair heads are matched without backtracking: 1,022-unit runs now cost a few ms). Accepted residuals, shared by every SDK and the server: secret names in other languages or with look-alike letters, non-ASCII-digit one-time codes glued to their name, separators of 4 or more characters, and values after a semantic key prefix such as `key:`. `BugCapsuleExperience.consent` reflects the saved choice before `start()`; any 2xx answer counts as delivered and a 409 `session_unknown` waits 30 s unless the server says otherwise.
- Experience Analytics scrubbing no longer slows down on runs of the byte-order mark (U+FEFF): an element key, property or label with a few dozen of them could take seconds before (D70); every value now stays linear (a 1,024-unit run costs a few ms). A stuck background scrub is stopped after 2 s on its own, without waiting for the next event.
- Experience Analytics scrubbing no longer slows down when one run of spaces, quotes or invisible characters can be split between two parts of a rule (D72, D73): an `Authorization` name before a long run (up to 0.9 s before), a one-time-code word (`otp`, `pin`, `cvv`, `code`) before spaces, an email-like token full of dots, a long key before a separator run, or soft hyphens mixed with byte-order marks after a pair name now cost a few ms at the 1,024-unit cap. What is redacted is unchanged.
- Experience Analytics heatmaps on scrolling screens: a tap, double tap or long press inside a vertical list now carries its document position (`pos.docY`, and `view` with the window size, scroll offset and document height, numbers only), so the dashboard can place it on the whole page; taps on fixed bars, and lists that scroll sideways, carry none. `ui.scroll` now reports the list's own height, an offset from the list's start (also for reversed lists and lists that scroll above zero), and a document height only for vertical scrolling (a carousel no longer reports one). On a reversed (chat-style) list, scroll depth is now measured from the top of the content like tap positions, so it is the deepest position visible on screen instead of the distance from the list's start; other lists report the same depth as before. The layout direction of every event is now the screen's (the page's own `Directionality`, else the app's), read again for every event (it was cached for 5 s): a field forced to left-to-right inside a right-to-left screen, such as a phone, IBAN or OTP field, stays in the screen's layout. With `BugCapsuleNavigatorObserver`, the screen is the top page of the innermost visible navigator: switching `IndexedStack` tabs (each with its own navigator) starts a visit of the tab shown (`nav.change` kind `replace`), a hidden tab's routes no longer become the screen, and a dialog or bottom sheet belongs to the page under it. With `BugCapsuleGoRouter` attached, screens are only GoRouter's full route paths: navigator observers on `StatefulShellRoute` branches or a `ShellRoute` no longer add a second screen named by the relative path (`detail`) or take that page's taps from `/profile/detail`; they still decide which branch is visible and the screen's direction. A page pushed with `Navigator.push` (not built by GoRouter) is still its own screen, named as in a plain Navigator, and popping it returns to the GoRouter screen. A page pushed on the root navigator covers the tabs under it from its first frame. A tap in a row of a `ListView.builder` / `.separated`, `GridView.builder` or `SliverList` / `SliverGrid` built from a builder now names the row (or the control inside it) with `element.repeated: true` and one template key for every row, which stays the same as the list scrolls; the key has no index, no `ValueKey` value and no text. A tap caught by a detector around the list names the row. Children given as a list (`ListView(children:)`) keep their app keys and are not flagged; an unkeyed one is keyed by its index in the list, which no longer changes as the list scrolls.
- The remote config keeps the project's `experience` block (parsed leniently; a malformed block never affects capture). Apps that do not start Experience Analytics behave exactly as before.

## 0.5.1 — 2026-12-27

- Check module and surface contracts before signing patches. Treat native build files and compiled Dart paths as binary changes during patch classification.

## 0.5.0 — 2026-12-18

- Distinguish failure scenarios within a session. Check coverage before sending queued recordings. Older servers continue to receive uploads.

## 0.4.3 — 2026-12-02

- Add the missing transport.unreachable replay verdict conformance case.
- Update native crash reporting installation guidance to bug_capsule_native 0.1.2.

## 0.4.2 — 2026-11-30

- Builds without `BUGCAPSULE_GIT_SHA` (or built dirty) now say so: the SDK prints one `[bugcapsule]` line per launch whenever capture is enabled (also on production launches left out by sampling; not with `enabled: false`, collection off or the kill switch on), and `BugCapsule.status.instrumentation` adds `sourcePinned` and `sourceGap`. Capsule eligibility is unchanged (`build.gitSha` stays a non-blocking `partial` gap); session and crash capsules take the reason from one shared source.
- `bugcapsule inspect` explains what a capsule without a git SHA loses and how to build with it.
- README: pass `BUGCAPSULE_GIT_SHA` to production release builds too, not only QA builds.
- `bugcapsule run` and `verify` check that an Android device can reach the CLI replay server (`adb reverse`) before the first `flutter` attempt. When it cannot, the run is recorded `INCONCLUSIVE` (exit 3) with `transport.unreachable` instead of being lost; the CLI warns when its adb restarted the adb server.
- Attempt errors saying the app could not reach the replay server get `transport.unreachable`, also for apps on earlier SDKs. An app's early `could not load capsule:` report ends the attempt instead of waiting out the timeout.
- `bugcapsule verify`: a baseline whose attempts could not reach the replay server is reported unavailable (`baseline.unavailable`), not `not_reproduced`, and is never cached or stored in a regress suite.
- Distinct adb errors: adb that cannot start, an `adb reverse` that fails or times out, and a rule missing from `adb reverse --list` each get their own message; a timeout no longer reads like a missing adb.

## 0.4.1-beta.14 — 2026-11-09

- Refresh the package README with the BugCapsule logo and live build, version, likes and pub points badges.
- Documentation-only release; runtime behavior is unchanged from beta.13.

## 0.4.1 — 2026-11-19

- Stable release of the Flutter SDK based on 0.4.1-beta.14.

## 0.4.1-beta.13 — 2026-11-09

- Flush waits within one timeout for native crashes and crash-capsule linking. Close preserves pending events without bypassing sampling or remote controls.
- Native events arriving after close can be queued during a bounded 30-second grace; process exit or later arrival is not covered by this grace.
- Verified real crash reporting and server-driven signed rollback in Android release and iOS simulator apps.

## 0.4.1-beta.12 — 2026-11-03

- Bundle Firebase, geolocator, Google Maps and Stripe adapters in the core SDK
  with dedicated library imports. Remove the four standalone workspace packages.
- Remove the external hotfix integration and its dependency. Use BugCapsule Patch
  for signed updates; retain the reporting interface used by BugCapsulePatchHotfix.
- Require Dart 3.10 and Flutter 3.41. Firebase native dependencies now apply to
  all SDK consumers. See README migration and integration guides.

## 0.4.1-beta.11 — 2026-11-03

- Add Verdict v2 evidence and baseline verification; contain replay and CLI filesystem/process/network operations.
- Narrow remote configuration to app policy, redact credentials, and omit network bodies by default in production.
- Make capture UI opt-in and unavailable in release builds; present safe, customizable widget-build error fallbacks.

- Local data lifecycle (BC-ENT-038): `BugCapsule.clearLocalData()` deletes the upload outbox, queued monitoring envelopes, saved captures, crash journals, the cached remote config and the monitoring install id and session, plus the in-memory buffer, last failure and breadcrumbs; recording continues from a fresh start. `BugCapsule.setCollectionEnabled(bool)` is a consent switch persisted under the storage root, defaulting to the new `BugCapsuleConfig.collectionEnabled` (default true): off stops capture, monitoring, uploads and config fetches and deletes collected data, and an app started with it off never contacts the backend; on takes effect at the next launch. `BugCapsule.collectionEnabled` reads it, and `status` reports `disabled` with reason `collection_disabled`. Both work before `init`.
- Saved captures expire after `BugCapsuleConfig.savedCaptureMaxAge` (7 days by default), at startup and whenever they are listed.
- Android: the storage root moves to `noBackupFilesDir/bugcapsule`, out of Auto Backup; a root an older SDK left in `files/bugcapsule` is moved on the first launch. iOS: `BugCapsuleStorageProtection`, implemented by `bug_capsule_native`, excludes the root from backups and sets its file protection class.

## 0.4.1-beta.10

- Add signed patch capture/replay identity, actual session-health attribution, patch management CLI commands, and bounded launcher cleanup. The optional bug_capsule_patch package supplies the native runtime.

- Capsules with screenshots are no longer rejected: `capturedAtT` now moves with the event time when a capsule is rebased to its anchor. In release builds with a first frame over 1 s the backend answered `invalid_capsule` and dropped the whole capsule.
- Release-health sessions report `patchBaseBuildId` and `patchSetDigest`, so patch rollouts can be judged from real sessions. A session recovered on the next launch reports the patch it ran, not the current one.
- Emergency recovery: guard decisions are recorded into capsules and replay returns them, so a replay takes the path the user took (`spec/emergency-client-v1.md` §7.8). `manifest.capabilities["emergency.decisions"]` says whether a capsule holds every decision. Subjects are written as a hash, never as they are.
- Emergency recovery (feature guards): `BugCapsule.emergency` fetches signed emergency policies (ES256, verified against the trust anchor in `EmergencyConfig`), caches and re-verifies them across launches, refreshes them in the foreground with backoff, and answers `evaluate`, `isFeatureAllowed` and `getPolicy` synchronously. Per-key failure modes (`failOpen` by default, `failClosed`, `useLastValidPolicy`), anti-replay of older revisions, receipts, `changes` and `status`. Android and iOS only; works with capture disabled or remotely switched off; allows everything during capsule replay. Implements `spec/emergency-client-v1.md`. Adds a dependency on `pointycastle`.
- Emergency recovery: hotfix adapters and runtime reports (`spec/emergency-client-v1.md` §7.6, §7.7). `EmergencyConfig.hotfixProvider` takes a `HotfixProvider` (`checkAvailability`, `downloadAvailablePatch`, `getStatus`, with `HotfixStatus`, `HotfixState`, `HotfixAvailability` and the sealed `HotfixResult`); `BugCapsule.emergency.hotfix` calls it and reports every status it returns to the BugCapsule backend as a `RUNTIME` receipt (highest accepted revision, never the same status twice in a row and at most one per 60 s, coalesced to the latest; `APPLIED` and `FAILED` receipts carry the latest one). Invalid statuses are logged and not sent; nothing is reported during capsule replay. The SDK never restarts the app or reports a downloaded patch as active.
- Crash capsules keep at most 98 app labels, so the two crash labels fit and an app with 99 or more labels no longer loses its crash capsule to validation.

## 0.4.1-beta.7 — 2026-10-27

- Distribute standalone CLI executables for macOS, Linux and Windows, also available through `@bugcapsule/cli` on npm. Installing the CLI no longer requires Dart or Flutter.
- Add opt-in inline screenshots and timeline support.

- Crash capsules: while a session records, a crash journal (header, checkpoints and events, flushed at least every 250 ms from a background isolate, mirroring the flight recorder's eviction, at most 2 × `maxCapsuleBytes`) is kept per process. On the next launch, a native crash of an earlier run (with `bug_capsule_native`) gets a capsule built from its process's journal: failure kind `crash`, the `crash.native` gap, `labels.source = crash_journal`, `manifest.monitoring` set to the event, and the event carries its `capsuleId`. Crash capsules don't count against `maxCapsulesPerSession`; journals no crash claims are deleted at launch, and any older than 7 days. New `BugCapsuleConfig.crashJournal` (default on).
- Capsule format v2 accepts failure kind `crash` (with `failure.crash`: mechanism, signal, in-app frame); crash capsules are always written as v2.
- `bugcapsule gate`: the release gate for CI. Fetches what a release must not reproduce, builds once, verifies each capsule, records the runs with the release, posts the gate report, prints a table and writes JUnit XML (`--junit`) or JSON (`--json`). `--fail-on reproduced,flaky,error` sets which outcomes fail (exit 1 reproduced, 2 flaky, 3 could not run); credentials from `BUGCAPSULE_TOKEN` / `--token` (a service token with `capsules.read` and `replay.submit`). A plan the backend truncated (10 capsules per issue, 200 in all) is gated as sent, with a warning and `truncated` in the JSON and JUnit.
- `bugcapsule run` and `verify` send the release of the build under test with each run (Flutter: pubspec version and app id; Android: the installed APK's `versionName` / `versionCode`; iOS: `CFBundleShortVersionString` / `CFBundleVersion` and bundle id), `--release` and `--environment` override.
- Replay maps an app process death during an attempt to the verdict (crash capsules: same crash type reproduces; another type is inconclusive with reason code `failure.different`; another in-app frame adds `failure.different_frame`). Flutter launchers read the process exit, Android the instrumentation result, `dumpsys activity exit-info` and the crash log, iOS the XCTest output and the simulator's crash report. Runners can report a `crash` object in their result.

- Native crash reporting through the new `bug_capsule_native` package: crashes of the previous run (signals, NDK and Mach crashes, Android exit records, MetricKit) become events with that run's release and breadcrumbs, go through `beforeSend`, and make its session `crashed`; hangs while running count in the session. The redacted scope is mirrored to the native handler. New `MonitoringOptions.enableNativeCrashHandling`, `enableAppHangTracking` and `appHangTimeout`; `NativeCrashReporter` for the native side.
- A session recovered on the next launch reports the release and environment it ran with, not the current ones, so an app update no longer moves a crash to the new release.
- `ErrorEvent.fromJson` (and `fromJson` on its parts).

- `BugCapsule.refreshRemoteConfig()` now always returns a config fetched after the call. Before, a call made while another fetch was running (such as the one `init` starts) returned that older answer, so a just-flipped kill switch or body setting could be missed.
- Capsule spec v2 (`spec/capsule-v2.md`): required replay dependencies, payload recording modes, lossless typed values and reason codes for verification. The codec reads v1 and v2 and writes v2 only for capsules with interaction dependencies.
- `BugCapsuleWebSocket`: record and replay `web_socket_channel` and `dart:io` WebSockets offline, with recorded ordering and timing, send checks and reconnect attempts.
- `BugCapsulePlatformChannels`: record and replay allowlisted MethodChannel, EventChannel and BasicMessageChannel traffic in both directions. `BugCapsule.init` creates a binding that wraps the default messenger; a late setup is reported as `channel.late` / `dependency.late`.
- `NativeAdapter` for third-party SDKs, and `package:bug_capsule/testing.dart` with `InteractionHarness` and `AdapterConformance`.
- Replay preflight blocks capsules whose required adapters are missing (`dependency.unsupported`) or cannot be restored (`dependency.unrestorable`). Idle compression never skips past a due delivery.
- `bugcapsule inspect` lists dependencies, adapter versions, coverage and gaps; `verify` reports and uploads reason codes.
- Project capture settings can turn off one adapter's capture and lower the interaction payload limit.

## 0.4.1-beta.6 — 2026-10-25

- `bugcapsule login` signs in through the browser, like `firebase login`: it shows a code, opens the dashboard to approve it for one project, and saves a personal token. `--no-browser` prints the address to open on another device (SSH). `--url` defaults to the saved login, then `https://api.bugcapsule.com`. A BugCapsule server without browser sign-in gets a message to use `--token` instead.
- New `bugcapsule logout` revokes the CLI's personal token and removes it from `~/.bugcapsule/config.json`.
- `--token`, `--secret-key` and `--ingest-key` keep working; passing an SDK token (`bcsdk.v1…`, `bct_…`) to `--token` now says it belongs in the app.

## 0.4.1-beta.5 — 2026-10-25

- Keep the CLI version and captured SDK version in sync with the published package version.
- Add a release gate that rejects mismatched version metadata.

## 0.4.1-beta.4 — 2026-10-25

- Let Android instrumentation finish ActivityScenario cleanup before starting another replay attempt, and stop the test APK process during attempt isolation. This prevents subsequent attempts failing to attach on Android 14.

## 0.4.1-beta.3 — 2026-10-25

- License the Flutter SDK and bundled CLI under the MIT License.
- Apply the Dart formatter to the package sources, tests, and tools.

- Shorten the package description to meet pub.dev's metadata requirements.
- Include a Flutter example in the published package with initialization,
  navigation monitoring, and manual capsule capture.

## 0.4.1-beta.2 — 2026-10-25

- Publish the full developer README on pub.dev and check it matches the repository README.
- Wait for queued outbox operations during shutdown, including token-rejection cleanup.

- Single-token setup: `BugCapsuleConfig(token: 'bcsdk.v1.…')` with the SDK token from the dashboard; `appVersion` / `appBuild` are optional. `parseConnectionToken` parses tokens offline (connection token v1, shared test vectors). An explicit `backend` keeps working and wins over a token.
- `BugCapsule.status`: connection state (`connected`, `offline`, `rejected`, `invalid_token`, …), the backend's refusal reason, configuration-fetched and first-data confirmations, and which replay instrumentation is still missing.
- A refused credential (revoked, expired or unknown token) is logged once with the backend's explanation and stops capture and uploads for the session.

## 0.4.1-beta.1

- Public beta packaging of the validated 0.4.0 SDK and multi-runtime CLI.
- Updated package repository metadata and prerelease version.

## 0.4.0

- Unify the Flutter integrations and multi-runtime replay CLI in `bug_capsule`.
- Add monitoring, offline outbox, remote configuration and replay validation.
- Test kill-switch cancellation at a deterministic encoding boundary.
- Find Android adb from SDK paths when the replay CLI runs outside a configured PATH.

- Apply the Bug Capsule Proprietary License to the package and CLI; prior written permission is required for use or distribution.
