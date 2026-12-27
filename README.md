<p align="center">
  <a href="https://bugcapsule.com">
    <img src="https://raw.githubusercontent.com/BugCapsule/bug_capsule_flutter_sdk/683ab4bd0fce78e5e1d0fd4d0fa7532120e5ffd4/assets/bugcapsule-wordmark.svg" alt="BugCapsule" width="360" />
  </a>
</p>

# BugCapsule Flutter SDK

| Package | Build | Version | Likes | Pub points |
| :--- | :--- | :--- | :--- | :--- |
| [bug_capsule](https://pub.dev/packages/bug_capsule) | [![Build](https://github.com/BugCapsule/bug_capsule_flutter_sdk/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/BugCapsule/bug_capsule_flutter_sdk/actions/workflows/ci.yml) | [![pub version](https://img.shields.io/pub/v/bug_capsule?include_prereleases)](https://pub.dev/packages/bug_capsule/versions) | [![likes](https://img.shields.io/pub/likes/bug_capsule)](https://pub.dev/packages/bug_capsule/score) | [![pub points](https://img.shields.io/pub/points/bug_capsule)](https://pub.dev/packages/bug_capsule/score) |

BugCapsule records what led up to a bug in your Flutter app and saves it as a
portable `.bugcapsule` file. A developer can **replay** that file on a
simulator against the real app code, **verify** a fix against it, and keep it
as a **regression test**. The same SDK also reports errors, release health,
performance traces and user feedback, and links each error to the capsule that
replays it.

```
QA hits a bug      ─► capsule captured, redacted on the device, uploaded
bugcapsule run     ─► REPRODUCED 3/3
fix the code
bugcapsule verify  ─► FIXED 5/5
bugcapsule regress ─► runs in CI from now on
```

A capsule holds what replay needs: a storage checkpoint, recorded touches and
actions, typed text, lifecycle changes, every HTTP exchange with its timing,
state-management activity, and the failure itself. Replay runs your real app
code against that recording, with network responses served at their recorded
timing, so races and data-dependent bugs come back.

📖 Full documentation: **[docs.bugcapsule.com/flutter](https://docs.bugcapsule.com/flutter.html)** ·
📦 [pub.dev/packages/bug_capsule](https://pub.dev/packages/bug_capsule)

## Contents

- [Requirements](#requirements)
- [Install](#install)
- [Connect your app](#connect-your-app)
- [Make bugs replayable](#make-bugs-replayable)
- [Replay, verify and keep a regression test](#replay-verify-and-keep-a-regression-test)
- [Monitoring](#monitoring)
- [Privacy](#privacy)
- [Emergency recovery (feature guards)](#emergency-recovery-feature-guards)
- [Going to production](#going-to-production)
- [Limitations](#limitations)
- [Demo app](#demo-app)
- [Upgrading](#upgrading)
- [More documentation](#more-documentation)
- [Support and license](#support-and-license)

## Requirements

- A BugCapsule project. Sign in at [app.bugcapsule.com](https://app.bugcapsule.com).
- Flutter 3.41+ and Dart 3.10+.
- An iOS simulator (or Android emulator) and `git` for replay.

## Install

Flutter SDK 0.6.0 is available as a [GitHub archive](https://github.com/BugCapsule/bug_capsule_flutter_sdk/releases/tag/v0.6.0). Check [pub.dev](https://pub.dev/packages/bug_capsule) for registry availability.
This release warns when a capturing build has no `BUGCAPSULE_GIT_SHA`, and the
CLI records a replay whose device cannot reach the replay server as
`inconclusive` (`transport.unreachable`). Rebuild your app after upgrading.

```bash
flutter pub add bug_capsule:^0.6.0
```

Everything ships in this one package, with one import:

```dart
import 'package:bug_capsule/bug_capsule.dart';
```

The package depends on every library it integrates with, so your app's
versions must fall in these ranges even for libraries you don't use:
`bloc` ^9, `riverpod` ^3, `get` ^4.6, `mobx` ^2.3, `dio` ^5.9, `http` ^1.5,
`go_router` 14 to 18, `shared_preferences` ^2.5. Code you don't use is
tree-shaken out of release builds.

> **Versions.** SDK tokens and connection status are available starting with `0.4.1-beta.2`.
> Existing explicit backend configuration remains supported.

## Connect your app

### 1. Get an SDK token

In the dashboard, open **Project settings → Keys → SDK tokens** and generate a
token. It looks like `bcsdk.v1.…` and is shown once, so copy it right away.

The SDK token is the only value your app needs. It holds your BugCapsule
address and a send-only credential: it can upload capsules and monitoring data
and read capture settings, nothing else. That makes it safe to ship in the
app. You can rotate or revoke it in the dashboard at any time.

### 2. Initialize first thing in `main`

```dart
import 'package:bug_capsule/bug_capsule.dart';

void main() => BugCapsule.init(
      config: const BugCapsuleConfig(token: 'bcsdk.v1.…'),
      appRunner: () => runApp(const MyApp()),
    );
```

That is a complete connection. `appVersion` and `appBuild` are optional; set
them (or the `BUGCAPSULE_APP_VERSION` / `BUGCAPSULE_APP_BUILD` dart-defines)
so capsules and releases carry your real version.

**It never breaks your app.** A token that can't be used doesn't throw or
wait: `init` prints one `[bugcapsule] …` line saying what to fix and the app
runs without uploads. Being offline is never fatal either: capsules wait in an
on-device outbox and go out once BugCapsule is reachable.

### 3. Check the connection

```dart
final status = BugCapsule.status;
status.connection.state;                   // connected, connecting, offline, rejected, …
status.connection.message;                 // what to do, when something is wrong
status.connection.configFetchedAt;         // set once BugCapsule accepted the token
status.connection.firstCapsuleAcceptedAt;  // set once a capsule reached your project
status.instrumentation.missing;            // e.g. [network, navigation, app_state]
```

| `state` | Meaning | What to do |
|---|---|---|
| `not_configured` | No token and no backend: capture stays on the device. | Pass a token. |
| `invalid_token` / `unsupported_token_version` | The token can't be used; `message` says why. | Paste the full `bcsdk.v1.…` token, or update the SDK. |
| `connecting` | No configuration fetched yet in this session. | Wait a moment. |
| `connected` | The configuration was fetched. | Nothing. |
| `offline` | BugCapsule can't be reached; data is kept and retried. | Check the device's network. |
| `rejected` | The token was refused (`reason`: `token_revoked`, `token_expired`, `token_unknown`, …). Capture and uploads stop for this session. | Generate a new token. |
| `disabled` | `enabled: false`, or capture is switched off for the project. | — |

### Connect with an address and ingest key

For self-hosted setups, older SDK versions, or apps that already pass an
address explicitly:

```dart
config: const BugCapsuleConfig(
  backend: BugCapsuleBackendConfig(url: 'https://api.bugcapsule.com', ingestKey: 'bci_…'),
),
```

`backend` wins when both are set (the SDK prints that the token was ignored).
The ingest key is public like the token. **Never put a `bcs_…` secret key in
an app.**

## Make bugs replayable

Being connected is not the same as faithful replay. Replay also needs your
app's network, navigation and state. Add the integrations that match your app;
`BugCapsule.status.instrumentation.missing` tells you what is left.

| Replay needs | Add |
|---|---|
| Network | `BugCapsuleDio` or `BugCapsuleHttp` |
| Navigation | `BugCapsuleGoRouter` |
| App state | `BugCapsuleBloc`, `BugCapsuleRiverpod`, `BugCapsuleNotifiers`, `BugCapsuleGetx`, `BugCapsuleMobx`, `BugCapsuleSharedPreferences` |

A typical BLoC + Dio + GoRouter app:

```dart
final bugCapsuleDio = BugCapsuleDio(rules: [
  // Fields that change on every run must not affect request matching.
  EndpointRule('POST', '/api/checkout', ignoreBodyFields: {'timestamp', 'nonce'}),
]);
final bugCapsuleRouter = BugCapsuleGoRouter();

void main() => BugCapsule.init(              // first line of main, before ensureInitialized
      config: const BugCapsuleConfig(
        token: 'bcsdk.v1.…',
        appVersion: '1.4.0',
        appBuild: '52',
        mode: CaptureMode.qa,                // or the BUGCAPSULE_MODE dart-define
      ),
      integrations: [
        BugCapsuleBloc(states: [
          BugCapsuleState<CartBloc, CartState>(toJson: (s) => s.toJson(), fromJson: CartState.fromJson),
        ]),
        bugCapsuleDio,
        bugCapsuleRouter,
        BugCapsuleSharedPreferences(),
      ],
      appRunner: () => runApp(const MyApp()),
    );

// Where you create Dio and GoRouter:
bugCapsuleDio.attach(dio);                   // after any custom adapter
final router = GoRouter(initialLocation: bugCapsuleRouter.initialLocation('/'), routes: [...]);
bugCapsuleRouter.attach(router);

// Optional QA capture button (also requires showOverlay: true in config):
MaterialApp.router(builder: (context, child) => BugCapsuleOverlay(child: child!), ...);
```

Build every build that captures with its commit, so replay can check out the
same code. That includes production release builds: without
`BUGCAPSULE_GIT_SHA` every capsule is `partial` (`build.gitSha`), `bugcapsule
run` replays whatever checkout you have, and `bugcapsule verify` has no baseline
to conclude FIXED. The SHA only identifies your commit; it is not a secret.

```bash
# QA build
flutter build ipa --dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD) --dart-define=BUGCAPSULE_MODE=qa
# Production release build (no BUGCAPSULE_MODE: release builds default to production)
flutter build appbundle --dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)
```

When it is missing, the SDK prints a `[bugcapsule] BUGCAPSULE_GIT_SHA was not
set at build time` line once per launch whenever capture is enabled (also
on production launches that sampling leaves out; not with `enabled: false`,
collection switched off or the kill switch on), and
`BugCapsule.status.instrumentation.sourcePinned` is false with the reason in
`sourceGap`.

### Other state management and HTTP clients

They can be combined, for example Riverpod with `package:http`.

| Library | Integration | Setup |
|---|---|---|
| `flutter_bloc` / `bloc` | `BugCapsuleBloc` | A global `BlocObserver`; no per-bloc setup. |
| `riverpod` / `flutter_riverpod` / `hooks_riverpod` 3.x | `BugCapsuleRiverpod` | Add its `observer` to `ProviderScope`. Notifier providers restore on their own; `riverpod_generator` providers need a `restore:` callback. |
| `provider`, `ChangeNotifier`, `ValueNotifier` | `BugCapsuleNotifiers` | Wrap each model in `track(...)`. |
| `get` (GetX) | `BugCapsuleGetx` | `trackRx(...)` for `.obs` values, `track(...)` for `GetBuilder` controllers. |
| `mobx` / `flutter_mobx` | `BugCapsuleMobx` | Records on its own; `track(...)` stores you want restored. |
| `dio`, `retrofit` | `BugCapsuleDio` | `attach(dio)` |
| `http`, `chopper`, anything that takes an `http.Client` | `BugCapsuleHttp` | `client(inner)` |

```dart
// Riverpod 3
final bugCapsuleRiverpod = BugCapsuleRiverpod(states: [
  BugCapsuleRiverpodState<Cart>(cartProvider, toJson: (c) => c.toJson(), fromJson: Cart.fromJson),
]);
// appRunner: () => runApp(ProviderScope(observers: [bugCapsuleRiverpod.observer], child: const MyApp())),

// Provider / ChangeNotifier
final bugCapsuleNotifiers = BugCapsuleNotifiers();
ChangeNotifierProvider(
  create: (_) => bugCapsuleNotifiers.track(CartModel(), id: 'cart',
      toJson: (m) => m.toJson(), restore: (m, json) => m.replaceWith(CartModel.fromJson(json))),
  child: ...,
);

// GetX
final bugCapsuleGetx = BugCapsuleGetx();
class CartController extends GetxController {
  final coupon = bugCapsuleGetx.trackRx(''.obs, id: 'cart.coupon');   // primitives need no serializer
}

// MobX
final bugCapsuleMobx = BugCapsuleMobx();
final cart = bugCapsuleMobx.track(CartStore(), id: 'cart',
    toJson: (s) => s.toJson(), restore: (s, json) => s.replaceWith(json));

// package:http, Chopper, generated clients
final bugCapsuleHttp = BugCapsuleHttp(rules: [EndpointRule('POST', '/api/checkout', ignoreBodyFields: {'nonce'})]);
final client = bugCapsuleHttp.client();                 // or bugCapsuleHttp.client(existingClient)

// Then list them: integrations: [bugCapsuleRiverpod, bugCapsuleHttp, ...]
```

### WebSockets, platform channels and native SDKs

These integrations make the capsule spec v2: replay needs the same adapters
in the build, and the CLI checks that before the app starts. Each recorded
interaction is replayed offline. Replay never reaches the real socket,
plugin or SDK, also when a fixture is missing. A verify with missing, extra
or mismatched interactions is never reported as fixed.

| Dependency | Integration | Setup |
|---|---|---|
| WebSockets (`web_socket_channel` 3, `dart:io` `WebSocket`) | `BugCapsuleWebSocket` | Open sockets with `connect(uri)` (a `WebSocketChannel`) or `connectIo(url)`. Binary frames are kept as sizes only unless `captureBinary: true`. |
| Platform channels (MethodChannel, EventChannel, BasicMessageChannel) | `BugCapsulePlatformChannels` | List the channels and their codecs. Plugins on the default messenger are covered because `BugCapsule.init` creates the binding. |
| Firebase Auth and Firestore, geolocator, Google Maps, Stripe | `package:bug_capsule/firebase.dart`, `geolocator.dart`, `google_maps.dart`, `stripe.dart` | Included in this SDK; see the integration guides below for supported operations. |
| Any other SDK | `NativeAdapter` | Wrap the operations your app uses with `call(...)` and `subscribe(...)`; check it with `AdapterConformance` from `package:bug_capsule/testing.dart`. |

```dart
final sockets = BugCapsuleWebSocket();
final channels = BugCapsulePlatformChannels(channels: [
  PlatformChannel.method('plugins.example.com/battery'),
  PlatformChannel.event('plugins.example.com/charging'),
]);
// integrations: [sockets, channels, ...]

final quotes = sockets.connect(Uri.parse('wss://quotes.example.com/v1'));
```

Native adapters replay what the app saw (a Firestore snapshot, a location
fix, the outcome of a payment sheet). They do not reproduce native
rendering, map tiles or provider behaviour, and never make a real charge.
The project's capture settings can turn off one adapter without touching
HTTP capture.

### Hooks that make more bugs reproducible

| Add this | Why |
|---|---|
| `onPressed: BugCapsule.action('cart.checkout', () => ...)` | Replay can invoke the action by id, even when the developer's screen differs from QA's. |
| `BugCapsule.trackText('login.email', controller)` | Typed text is replayed. Sensitive ids (`password`, `otp`, …) are redacted; use `sensitive: true` for every obscured field. |
| `BugCapsule.check('cart_total_non_negative', total >= 0)` / `BugCapsule.fail(id)` | Wrong behaviour that doesn't throw becomes a failure replay can check. |
| `clock.now()` (package `clock`) instead of `DateTime.now()` | Replay returns the recorded time. |
| `BugCapsule.random` instead of `Random()` | Seeded per session, same seed in replay. |

Every capsule reports its **eligibility** (`eligible`, `partial` or
`ineligible`) and says exactly what is missing: no git SHA, no failure
assertion, response bodies not captured, a BLoC without a serializer, and so
on.

## Replay, verify and keep a regression test

### Install the CLI

The standalone CLI and native plugin have their own version numbers; they do
not need to match the Flutter SDK version.

Install the multi-runtime CLI with npm (Node.js 20 or newer):

```sh
npm install -g @bugcapsule/cli@0.4.0
bugcapsule --version
bugcapsule login
```

No Dart or Flutter installation is needed for the CLI. On first use it downloads
and verifies a standalone executable for macOS (Apple Silicon or Intel), Linux
(ARM64 or x64), or Windows x64. Later runs use the cached executable, including
offline inspection. Direct executable downloads are available in the
[CLI release](https://github.com/BugCapsule/bug_capsule_flutter_sdk/releases/tag/v0.4.1).

Replay needs the toolchain of the app being tested: Flutter for Flutter apps,
Android SDK/JDK for Android, Xcode on macOS for iOS, or Node/Playwright for web.
Local `bugcapsule patch build`, `inspect`, `classify` and `doctor` commands
require Node.js 24 or newer. The reviewed patch compiler is embedded in the
CLI and extracted only for the command; no engine repository checkout or
automatic compiler download is needed. `--engine` remains an explicit override.
Patch upload and management requests do not require Node.

Existing Flutter projects can still use `dart run bug_capsule:bugcapsule`.
If an old Dart installation owns the `bugcapsule` command, deactivate it with
`dart pub global deactivate bug_capsule` before installing the npm CLI.

### Run it

```bash
bugcapsule list                                   # capsules in your project
bugcapsule inspect <id|file|share-url>            # failure, eligibility, network, timeline
bugcapsule run <id> -d <simulator> -n 3          # replays on the capsule's commit (temporary git worktree)
bugcapsule verify <id>                            # baseline on the capsule's commit, then your working tree
bugcapsule regress add <id>                       # keep it as a regression test
bugcapsule regress run                            # in CI: exit 1 when a regression fails or can't be verified
bugcapsule gate --release com.shop.app@1.5.0+60 --platform android   # release gate in CI
bugcapsule share <id>                             # expiring download link
bugcapsule capture --on | --off | --sample-rate 0.05   # kill switch and production sampling
```

Flutter apps that use the defaults need no `bugcapsule.json`. Replay is never
armed in release builds.

### Verdicts

| `bugcapsule run` | `bugcapsule verify` | Exit code |
|---|---|---|
| `REPRODUCED`: every attempt hit the original failure | `FIXED`: see below | 0 |
| `NOT REPRODUCED`: every attempt ran cleanly | `STILL FAILING`: the failure came back, or a postcondition did not hold | 1 |
| `FLAKY`: some attempts reproduced, some didn't | `FLAKY`, also when the baseline was | 2 |
| `INCONCLUSIVE` / `INCOMPATIBLE`: anything else | `INCONCLUSIVE` / `INCOMPATIBLE` | 3 |
| | `FIXED (QUALIFIED)`: as FIXED, with weak evidence or a partial capsule (`--accept-qualified` exits 0) | 4 |
| `UNSAFE`: live traffic was allowed | `UNSAFE` | 5 |

`verify` first replays the capsule on its own commit (the **baseline**, built
clean in a temporary worktree, 3 attempts by default and reused for 7 days).
`FIXED` needs that baseline to reproduce every time, enough clean attempts on
your working tree for that baseline (8 after 3/3; `verify` raises `--runs`),
and evidence that the failing path ran: the capsule's own
`BugCapsule.check(...)` held, or a postcondition you registered with
`BugCapsule.expect('name', () => ...)` held. Without a baseline (no git SHA,
commit not in the repo, prebuilt artifacts) the result is `INCONCLUSIVE`.
`regress run` applies the same rules per test and keeps each test's baseline
in its entry, so CI doesn't rebuild old commits. `gate` takes the baseline
from the newest complete `bugcapsule run` recorded for the capsule; a capsule
without one stays `INCONCLUSIVE` and blocks the gate only with
`--fail-on unverified`. `--verdict-v1` keeps the old rules on all three
commands (refused in CI unless `BUGCAPSULE_ALLOW_VERDICT_V1=1`).

An attempt only counts as clean when every recorded input was replayed and
nothing important diverged (an unregistered action, a request without a
recorded response, a missing restore, …). Attempts that never ran count
against the total, so one clean attempt plus one error is `INCONCLUSIVE`,
never `FIXED`. Details: [How verdicts work](https://docs.bugcapsule.com/verdicts.html) ·
[CLI reference](https://docs.bugcapsule.com/cli.html).

A crash capsule reproduces when the app dies with the same crash (same
signal, Mach exception, ANR or out-of-memory kill); a different crash is
`INCONCLUSIVE` with reason code `failure.different`. `run` and `verify` record
each run with the release of the build under test (read from the pubspec,
the APK or the app's `Info.plist`; `--release` overrides).

### Release gate

`bugcapsule gate` blocks a release that brings a fixed bug back. It asks
BugCapsule which capsules the release must not reproduce (fixes it claims,
and bugs fixed earlier), builds the app once, verifies each one, records the
runs and a gate report on the release, prints a table and writes JUnit XML:

```bash
BUGCAPSULE_TOKEN=bcv_… bugcapsule gate --release com.shop.app@1.5.0+60 \
  --platform android --attempts 3 --junit build/bugcapsule-gate.xml
```

Exit codes: 0 passed, 1 a capsule reproduced, 2 flaky (`--fail-on`, default
`reproduced,flaky`), 3 a capsule could not run (only with `error` in
`--fail-on`), 64 usage. `--json` prints the result as JSON. The service
token needs the `capsules.read` and `replay.submit` scopes. A GitHub Actions
example is in [docs/cli-runtimes.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/cli-runtimes.md#release-gate).

## Monitoring

Monitoring is on by default and runs next to capsules:

| Signal | What you get |
|---|---|
| Errors | `FlutterError.onError`, `PlatformDispatcher.onError` and zone errors under `BugCapsule.runZonedGuarded`; stack frames, breadcrumbs, user and tags. Repeated errors are rate-limited. |
| Native crashes (with `bug_capsule_native`) | Crashes in native code (your plugins', the engine's), ANRs and app hangs, and Android's and iOS's records of how the app died, with every thread and the breadcrumbs of the run that crashed. |
| Release health | One session per foreground run; crash-free rates per release, counted against the release that ran. |
| Performance | App start, screen transactions with slow and frozen frames, HTTP spans, `traceparent` / `baggage` propagation. |
| User feedback | A form, a sheet, shake to report, or your own UI. |

When a capsule is written for an error, the error links to it, so each issue
lists the capsules that replay it.

```dart
void main() => BugCapsule.runZonedGuarded(() => BugCapsule.init(
      config: BugCapsuleConfig(
        token: 'bcsdk.v1.…',
        appId: 'com.shop.app',                         // release defaults to com.shop.app@<version>+<build>
        monitoring: MonitoringOptions(
          tracesSampleRate: 0.2,
          tracePropagationTargets: ['api.shop.com'],   // URLs that get traceparent / baggage
          beforeSend: (event, hint) => event,          // return null to drop an event
        ),
      ),
      integrations: [bugCapsuleDio, bugCapsuleRouter],
      appRunner: () => runApp(const MyApp()),
    ));

BugCapsule.setUser(const MonitoringUser(id: 'u_123'));
BugCapsule.captureException(error, stackTrace: stack);
showBugCapsuleFeedback(context, eventId: BugCapsule.lastEventId());
```

`MonitoringOptions.disabled` turns monitoring off; capsules keep working.
More: [docs.bugcapsule.com/monitoring](https://docs.bugcapsule.com/monitoring.html).

**Native crashes.** Dart can't see a crash in native code. Add
`bug_capsule_native` and nothing else: it registers itself and
`BugCapsule.init` starts it.

```yaml
dependencies:
  bug_capsule: ^0.6.0
  bug_capsule_native: ^0.1.2
```

Native crashes are reported on the next launch, in the same issues and
sessions as Dart errors, and go through `beforeSend`. The session that crashed
counts as `crashed`. Turn it off with
`MonitoringOptions(enableNativeCrashHandling: false)`; tune hangs with
`enableAppHangTracking` and `appHangTimeout`. On iOS the plugin needs Swift
Package Manager (`flutter config --enable-swift-package-manager`); with
CocoaPods it builds but reports no native crashes on iOS.

**Crash capsules.** A crash that kills the process leaves no time to write a
capsule, so while a session records, the SDK keeps a crash journal on disk:
the flight recorder's checkpoints and events, flushed at least every 250 ms
from a background isolate, at most twice `maxCapsuleBytes`. On the next
launch the crash's event gets a capsule built from that journal (failure
kind `crash`, linked through `capsuleId`), which `bugcapsule run` replays and
checks for the same crash. Crash capsules don't count against
`maxCapsulesPerSession`. Turn the journal off with
`BugCapsuleConfig(crashJournal: false)`.

**Readable stack traces.** For obfuscated or `--split-debug-info` builds,
upload symbols for every release:

```bash
OBF_ID=$(bugcapsule symbols new-id)
flutter build apk --release --obfuscate --split-debug-info=build/symbols \
  --extra-gen-snapshot-options=--save-obfuscation-map=build/obfuscation.json \
  --dart-define=BUGCAPSULE_OBFUSCATION_ID=$OBF_ID
bugcapsule symbols upload --split-debug-info build/symbols \
  --obfuscation-map build/obfuscation.json --obfuscation-id $OBF_ID --release com.shop.app@1.4.0+52
```

## Privacy

Redaction runs on the device before anything is stored or uploaded:
sensitive keys in bodies, storage and state; sensitive headers; credentials in
URLs; and tokens, JWTs, API keys and card numbers in free text.

Tighten it with `redactKeys`, `redactPatterns`, `beforeRecord` /
`beforeCheckpoint`, `BugCapsuleDio(exclude: ...)` / `BugCapsuleHttp(exclude: ...)`
for endpoints you must not record, and `BugCapsuleGoRouter(sanitizeLocation: ...)`
for secrets in paths. Your project settings can also add redaction keys, turn
off body capture, lower sampling or switch capture off remotely.

Redaction is pattern-based. It does **not** find personal data that isn't a
credential (names, emails, addresses) or secrets in URL paths. Inspect real
capsules with `bugcapsule inspect` before a wider rollout. More:
[Privacy and redaction](https://docs.bugcapsule.com/privacy.html).

### Consent and local data

```dart
// Collect nothing until the user agrees:
BugCapsule.init(
  config: const BugCapsuleConfig(token: 'bcsdk.v1.…', collectionEnabled: false),
  appRunner: () => runApp(const MyApp()),
);

// When the user accepts, withdraws, or asks to erase their data:
await BugCapsule.setCollectionEnabled(true);
await BugCapsule.setCollectionEnabled(false);
await BugCapsule.clearLocalData();
```

- `setCollectionEnabled(false)` stops recording and monitoring at once,
  uploads nothing more, and deletes queued capsules, queued events, saved
  captures and crash journals. An app that starts with collection off
  captures nothing and does not contact the backend.
- `setCollectionEnabled(true)` takes effect at the next launch: capture is set
  up before the app starts, so it does not restart in a running process.
  Until then `status` says so.
- The choice is stored on the device under the SDK storage root and wins over
  `collectionEnabled` in the config, which is only the default for a device
  where no choice was made (default `true`). If it can't be stored, it lasts
  for the process only.
- `clearLocalData()` deletes everything the SDK collected on the device
  (queued capsules and events, saved captures, crash journals, the cached
  project settings, the monitoring install id and session) and the in-memory
  event buffer, last failure and breadcrumbs. Recording, if on, continues
  from a fresh start; an upload already on the wire finishes. The consent
  choice and emergency policies are kept.
- Both work before `init` (once the Flutter binding is up).
- `BugCapsule.collectionEnabled` reports the current choice; `status` shows
  `disabled` with reason `collection_disabled` while collection is off.
- Saved captures (`savedCaptures()`, for in-app QA tools) keep the newest 20
  and are deleted after 7 days (`savedCaptureMaxAge`), at startup and
  whenever they are listed.
- Backups: on Android the SDK keeps its files in `noBackupFilesDir`, out of
  Auto Backup (files an older SDK left in `files/bugcapsule` move there on
  the first launch). On iOS, add
  [`bug_capsule_native`](https://pub.dev/packages/bug_capsule_native): it
  excludes the storage root from iCloud and device backups and sets its file
  protection to `completeUntilFirstUserAuthentication`. Without it the root
  (`Library/Application Support/bugcapsule`) is included in backups.
- Native crash reports held by `bug_capsule_native`'s platform SDKs are
  stored by those SDKs and are not deleted by `clearLocalData`.

## Emergency recovery (feature guards)

When a release misbehaves in production, emergency policies let you switch a
named feature off, make it read-only, ask for an update or show a maintenance
message from the BugCapsule dashboard, without shipping a new build. The app
asks before running a guarded feature:

```dart
await BugCapsule.emergency.initialize(const EmergencyConfig(
  trustAnchor: 'bcek.v1.…', // from the dashboard; compile it into the app
  environment: 'production',
  failureModes: {'checkout.*': EmergencyFailureMode.failClosed},
));

final decision = BugCapsule.emergency.evaluate('checkout.confirm_order');
if (!decision.allowed) {
  // decision.action: BLOCK, READ_ONLY, REQUIRE_UPDATE, SHOW_MAINTENANCE,
  // DISABLE_FEATURE or USE_SAFE_FALLBACK (with decision.fallback).
  showUnavailable(decision.publicUserMessage);
  return;
}
```

How it works:

- **Signed policies, nothing executable.** The SDK downloads a policy document
  signed with ECDSA P-256 and verifies it against the trust anchor compiled
  into your app. A document that does not verify, is older than one already
  seen, or has expired is rejected. No code is ever downloaded or run: a
  policy only says whether a feature may run and what to show instead.
- **Local, synchronous decisions.** `evaluate`, `isFeatureAllowed` and
  `getPolicy` answer from memory and never wait for the network or throw.
  Policies can target platforms, app version ranges and a percentage rollout;
  the rollout subject is a random installation id unless you pass
  `subject:` (a stable pseudonymous id, never an email address or other
  personal data).
- **Cached and refreshed.** The last verified document is stored on the
  device and checked again at startup, so guards work offline from the first
  frame. Policies refresh every `refreshInterval` (60 s by default, at least
  15 s) while the app is in the foreground, when it returns to the
  foreground, and when you call `BugCapsule.emergency.refreshPolicies()`.
  `BugCapsule.emergency.changes` emits a snapshot when a new document arrives
  or a document or policy expires; `BugCapsule.emergency.status` reports the
  revision, expiry, last fetch and last error.
- **Failure modes.** Without a usable document (none yet, expired, invalid
  anchor, unsupported platform) each feature uses its failure mode:
  `failOpen` (the default: allow), `failClosed` (block; use it for actions
  that move money) or `useLastValidPolicy` (keep applying the expired
  document). Keys can be exact (`checkout.confirm_order`) or prefixes
  (`checkout.*`); an exact key wins, then the longest prefix.
- **Same connection as capture.** The module uses the token or backend from
  `BugCapsule.init` (or its own `token:` / `backend:`). It keeps working when
  capture is disabled or switched off remotely, and can be initialized before
  or after `BugCapsule.init`.

### Signed patches with BugCapsule

Use `bug_capsule_patch` for the BugCapsule patch engine on Android and iOS.
Register your module contracts and fallback implementations, pass a
`BugCapsulePatchBinding` to `BugCapsuleConfig.patchBinding`, and use
`PatchUpdater` with `HttpPatchTransport` to verify and stage signed artifacts.
Patches activate on the next launch; call `markHealthy` after checking the app.
This updates registered logic and surfaces, not arbitrary Dart or native code.

See the [patch runtime guide](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/packages/bug_capsule_patch/README.md).
Emergency feature guards and patch delivery have separate APIs. To report the
engine status through Emergency Recovery, pass `BugCapsulePatchHotfix(patch)` as
`EmergencyConfig.hotfixProvider`. This adapter reports status only; downloads
are driven by `PatchUpdater` and signed channel metadata. No external code-push
provider ships with this SDK.

**The client guard is a user-experience measure, not a security control.** A
modified or outdated app can ignore it. Anything that moves money or data must
be refused by your own server at the transactional boundary, using the same
policies, with idempotency keys so retries never charge twice.

Limits:

- Android and iOS only. On web and desktop the module stays in failure mode
  and logs once.
- Policies are not code push: they cannot change app behavior beyond the
  guards you wrote. A code fix arrives through a store release or the BugCapsule patch runtime.
- Guard decisions are recorded into capsules. While a capsule replays, each
  evaluation returns what the user saw, with `source: replay`, and the module
  makes no network calls. A feature the capsule has no decision for is allowed,
  and so is every feature in a capsule from an older SDK.

## Going to production

Production capture works, but it is the riskiest mode. Before rollout:

1. **Test the kill switch.** `bugcapsule capture --on` stops capture for every
   device at its next config refresh (5 minutes by default), and deletes
   queued capsules. `bugcapsule capture --off` resumes it.
2. **Set sampling.** A production session records with probability
   `productionSampleRate` (default `0.1`), capped by your project's rate.
3. **Review redaction** with a real login and payment flow.
4. **Decide on bodies.** Production builds record no request or response
   bodies unless you set `captureNetworkBodies: true` (the backend can turn
   them off again, never on); debug and QA builds record them. Binary bodies
   are recorded by size only unless you raise `maxBinaryBytes` on the Dio or
   http integration.
5. **Measure** cold start, frame times and memory on a low-end device with and
   without BugCapsule.
6. **Upload symbols** for every release build.
7. **Pin the commit.** Pass `--dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)`
   to the release build command in CI, from a clean checkout. Capsules from a
   build without it cannot be replayed at the commit that failed, and this
   cannot be fixed after the build ships.

Capture never crashes the app: if setup fails the app starts without it, and
storage errors drop the capsule. Replay runs only in debug builds (or profile
builds compiled with `--dart-define=BUGCAPSULE_ALLOW_PROFILE_REPLAY=true`), and
when it can't start it shows why instead of launching the app. Full
details: [docs/how-it-works.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/how-it-works.md) and the
[production checklist](https://docs.bugcapsule.com/production.html).

## Limitations

- `DateTime.now()`, `Timer`s and animations are not virtualized; only
  `clock.now()` and `BugCapsule.random` are deterministic.
- WebSockets, platform channels and native SDKs are captured only through
  their integrations: sockets opened another way, channels that are not
  listed, background isolates, extra engines, FFI and platform views are not.
  HTTP is captured for Dio and `package:http` clients only.
- Redux has no integration yet.
- Pointer replay assumes the same logical screen size; otherwise the CLI scales
  coordinates and falls back to semantic actions where they exist.
- Replay on Android (`flutter run` + `adb reverse`) is implemented but not yet
  tested end to end. iOS simulators are the tested path.

Full list: [docs/how-it-works.md#limitations](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/how-it-works.md#limitations).

## Demo app

A minimal [published example](https://pub.dev/packages/bug_capsule/example)
shows initialization, navigation monitoring, and manual capsule capture.

[`example/bug_capsule_demo`](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/example/bug_capsule_demo) is a shop app with
five planted "can't reproduce" bugs. With an SDK token and the CLI logged in:

```bash
cd example/bug_capsule_demo
flutter run -d <simulator> --dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD) \
  --dart-define=BUGCAPSULE_TOKEN=bcsdk.v1.…
```

| Bug | How to trigger | What replay needs |
|---|---|---|
| Profile/recommendations race | Tap **Refresh picks** until it crashes (~1 in 4) | Recorded response timing |
| Legacy cart cache | **Simulate upgrade from v0.9**, restart, open the cart | Storage from the launch checkpoint |
| Negative total | Open the cart until the subtotal is under $100, apply `SAVE100` | Typed text, server cart, custom assertion |
| Discontinued item | Open the cart until "unavailable" shows, check out | The server response with `price: null` |
| Orders stuck loading | Open **My orders** until it spins for more than 4 s | The recorded `202` and a watchdog assertion |

Then `bugcapsule list`, `bugcapsule run <id>`, fix the bug and
`bugcapsule verify <id>`. A step-by-step walkthrough is in
[docs/onboarding.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/onboarding.md).

## Upgrading

**To 0.4 (one package).** The twelve `bug_capsule_*` packages are now one
package, `bug_capsule`, with the same API:

- Replace every `bug_capsule_*` dependency with `bug_capsule`.
- Replace every `package:bug_capsule_*/…` import with
  `import 'package:bug_capsule/bug_capsule.dart';`.
- CLI: `dart pub global deactivate bug_capsule_cli`, then
  [install the CLI](#install-the-cli) again.

Older upgrades: [docs/upgrading.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/upgrading.md).

## More documentation

| Topic | Where |
|---|---|
| Flutter SDK guide | [docs.bugcapsule.com/flutter](https://docs.bugcapsule.com/flutter.html) |
| Quickstart (30 minutes, capture to verified fix) | [docs.bugcapsule.com/quickstart](https://docs.bugcapsule.com/quickstart.html) |
| CLI reference | [docs.bugcapsule.com/cli](https://docs.bugcapsule.com/cli.html) |
| Replaying Android, iOS and web capsules with the CLI | [docs/cli-runtimes.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/cli-runtimes.md) |
| Capsule format | [spec/capsule-v1.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/spec/capsule-v1.md) |
| How capture, uploads and replay work | [docs/how-it-works.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/how-it-works.md) |
| Feature matrix across SDKs | [docs.bugcapsule.com/feature-matrix](https://docs.bugcapsule.com/feature-matrix.html) |
| Troubleshooting | [docs.bugcapsule.com/troubleshooting](https://docs.bugcapsule.com/troubleshooting.html) |
| Working on this repository | [docs/development.md](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/docs/development.md) |

## Support and license

Questions or access requests: [contact@bugcapsule.com](mailto:contact@bugcapsule.com).

This SDK and its bundled CLI are available under the MIT License. See [LICENSE](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/LICENSE).

## Optional capsule screenshots (unreleased)

Opt-in PNG frames are stored inside capsules and displayed against event time.
See [capture, privacy, limits and platform examples](spec/screenshots-v1.md).
### Background operation and failed screens

Initialization adds no capture UI by default, including debug and QA builds.
`BugCapsuleOverlay` requires `showOverlay: true` and stays hidden in production
capture mode and all Flutter release builds, including release builds configured
with `CaptureMode.qa` or `BUGCAPSULE_MODE=qa`.
Explicit feedback widgets are still opt-in.

Flutter build failures automatically display a neutral message in the failed
widget's place instead of the gray/red error widget. Exception details are kept
out of that message; the existing error pipeline reports them in the background,
subject to configured monitoring, consent, sampling and upload availability.
Customize/localize the message with `BugCapsuleConfig(errorWidgetBuilder: ...)`,
or preserve your app's own error presentation with `presentBuildErrors: false`.
The SDK restores the previous builder when disposed unless the app replaced it.

This fallback covers widget build failures. Async, network and platform errors
continue through reporting without replacing healthy UI. Native process crashes
cannot display an in-process fallback. Recovery of application state remains the
app's responsibility.

## Experience Analytics (opt-in)

Product analytics for ordinary sessions (screens, taps, gestures, scrolls,
navigation, errors, freezes, custom events and outcomes) plus an optional,
separately sampled visual **session recording** of masked frames. It is off by
default and independent of capsules: capture, monitoring, replay and their
defaults are unchanged whether or not you use it. It needs a backend and a
project with Experience Analytics enabled; with an older backend, or a project
without it, it stays off and sends nothing.

```dart
BugCapsule.init(
  config: const BugCapsuleConfig(token: 'bcsdk.v1.…'),
  appRunner: () async {
    await BugCapsuleExperience.start(); // nothing is captured yet
    runApp(MaterialApp(
      navigatorObservers: [BugCapsuleNavigatorObserver()], // screens
      home: const HomePage(),
    ));
  },
);

// After the user agreed (stored on the device; both purposes start off):
await BugCapsuleExperience.setConsent(analytics: true, recording: false);

BugCapsuleExperience.setScreenName('checkout/payment'); // optional override
BugCapsuleExperience.track('coupon_applied', {'plan': 'pro'});
BugCapsuleExperience.outcome('checkout', OutcomeStatus.success);
BugCapsuleExperience.identify('user-123'); // forward only, see below
BugCapsuleExperience.reset();              // logout / account switch
await BugCapsuleExperience.stop();         // stop and delete queued data
```

Something is captured only when all of these hold: `start()` ran after
`BugCapsule.init`; the user granted `analytics`; BugCapsule collection is on
(`setCollectionEnabled`); and the fetched project config enables it.
`BugCapsuleExperience.status` says which one is missing.

- **Consent.** Two purposes, `analytics` and `recording`; recording needs
  analytics. Withdrawing one stops it at once and deletes what it had queued.
  `setCollectionEnabled(false)` and `clearLocalData()` also delete queued
  Experience Analytics data (`clearLocalData` keeps the consent choice).
- **Identity.** `identify` applies from that moment on, never to earlier
  events, also when it is called before the project settings arrived (it
  then waits in place with the other buffered events). A different user id (or `reset`) ends the session and starts a new
  one with a new device id, so two accounts on one device are never joined.
  The id is sent only when the project enables identity, and the server stores
  a keyed hash.
- **Screens.** From `BugCapsuleNavigatorObserver` (page routes; dialogs are not
  screens) or `BugCapsuleGoRouter` (route patterns such as `/product/:id`).
  Keys follow the backend's canonical form and are sent with
  `routeMode: native`: whitespace becomes one space (never `-`), case is
  kept, percent-encoding is decoded; in routes starting with `/` the query
  and fragment are dropped, while plain names keep `#` and `?`. Numbers (in
  any digit script), UUIDs and other ids become `:id`; segments that carry a
  secret become `:redacted`: card numbers (13–19 digits passing the Luhn
  check, in any digit script, with separators of 1–3 characters between
  digit groups, where an HTML or JS whitespace escape such as `&nbsp;` or
  `\u0020` counts as one character, also behind one or two
  percent-encodings), one-time codes,
  emails, phone numbers, tokens and password-like values (8+ characters with
  a letter, a digit and a symbol). In a `name=value` pair with a secret name
  (`password=…`, `pin=…`, `session=…`, `sms.code=…`) the name is kept and the
  value becomes `:redacted` (`[REDACTED]` in property values). A pair is
  recognised by position, not spelling: a name (also full-width or with
  soft hyphens), optional index groups (`user[password]`, `password[0]`),
  then `=`, `==`, `：`, `＝`, `:`, `=>` or `->` (spaces allowed), also
  written as an HTML or JS escape (`&#61;`, `&equals;`, `\u003d`, `&#58;`,
  `\u003a`) or behind three percent-encodings, with invisible format
  characters (right-to-left marks, zero-width spaces) anywhere around it,
  and with the value quoted or not. Digits glued to the name do not hide it
  (`pin1234=…`, `password2: …`). In a key, `password:/x` makes the next
  segment the value. In labels and property values an unquoted value ends
  before the next secret pair glued to it (`password=x/token="v"` redacts
  both values on their own), and a value that ends in `=` or `:` right
  before a quoted string takes that string too (fail closed). The pair
  boundary also covers `| + # ?`, tab and every invisible format character.
  A value that is or ends in an auth scheme word takes the token after it
  (`password=x/Bearer abc…`), and up to three punctuation characters or a
  string prefix before a quote (`password=("v")`, `password=r"v"`,
  `password=@"v"`, also for your own extra keys) are kept while the quoted
  value is redacted. A label or property value longer than 1,024 UTF-16
  units is sent as `[REDACTED]`, and screen and element keys are cut to
  1,024 units before they are normalized, so `track()` stays fast on any
  input. No scrubbing runs on the UI isolate: `track`, `outcome`,
  `setScreenName`, route changes and taps only copy their values (cut at
  1,024 units) and queue them; a long-lived background isolate scrubs them
  (on the web, one value per idle slot between frames), and the events are
  added in their original order. Until then the raw values exist only in
  memory: they are never written to disk or sent, and they are discarded
  when capture stops or consent is withdrawn. Each event has a 250 ms scrub
  budget there: properties left when it runs out are dropped, and a screen
  view or tap whose key took longer, or that could not be scrubbed, is
  dropped. `BugCapsuleExperience.status` reports both counts
  (`propsDroppedBudget`, `eventsDroppedBudget`); they stay on the device. Secret names
  also include `refresh`, `access`, `sig`,
  `key` and anything containing `csrf`, `xsrf` or `signature`. Plain words
  such as `Reset password` or a bare `password` id are kept, and so is a
  plain word after an auth scheme (`Token balance`, `Basic Settings`); a
  token-shaped value after a scheme word in any casing (`bEaReR abc123…`),
  and any value after an `Authorization` name in any code spelling, is
  redacted. Card numbers that mix digit scripts are found too. An element
  label that any of these rules would change is not sent. Keys and values
  are sent exactly
  as the backend would store them: normalizing them again changes nothing,
  and a length cut never splits a `:redacted`, `[REDACTED]` or `:id`
  marker. The app's own redaction rules (`Redactor` extra keys and
  patterns) still apply on top of labels and property values, including
  patterns that span the space after a scheme word (`Token [a-z]+`); a
  pair they match is redacted through the end of its value (a quoted value
  with its quotes), so a marker is never followed by the text it hides. On
  Flutter they also apply to screen keys: a segment they would change is
  sent as `:redacted` (the iOS and Android SDKs apply only the shared
  rules there, so with an app pattern the same screen name can be
  `:redacted` on Flutter and kept on native). Capsule, crash and network
  redaction is unchanged. Event and outcome names that carry a secret are
  refused.

  The shared rules do not catch everything. These residuals are accepted
  and are the same on every BugCapsule SDK and on the server, so a label,
  key or value of these shapes can be sent: a secret name in another
  language or spelled with look-alike letters (`pasѕword` with a Cyrillic
  `ѕ`); a one-time code in non-ASCII digits glued to its name with no
  separator (`otp-١٢٣٤٥٦`); digit groups joined by 4 or more separator
  characters; and, in keys only, a value after the semantic prefixes
  `testid:`, `bc:`, `action:`, `key:`, `id:`, `type:` and `role:`
  (`key:checkout`). Do not put secrets in widget keys, screen names,
  labels or property values.
  `ExperienceOptions.screenNameMapper` renames them.
- **Interactions.** Taps, double taps, long presses and swipes come from
  pointer events (a drag is never a tap; a drag over a list is a scroll).
  Elements are identified by a `ValueKey<String>`, a Semantics `identifier`,
  or else their widget type plus a hash of their position in the tree, never
  by their text (`captureElementText` is off by default and also needs the
  project setting). Use identifier-like keys (`checkout_pay`, `cart.item`):
  a key value with spaces or other characters that could be UI text is sent
  only as a hash.
- **Custom events and outcomes.** Property keys must be on the project's
  allowlist; sensitive keys are dropped and values are redacted. App-reported
  outcomes are stored as untrusted: send trusted ones from your server.
- **Errors and freezes.** Errors BugCapsule reports are linked to their
  monitoring event, trace and capsule ids. Frames slower than
  `frozenFrameThreshold` (700 ms) are reported as freezes.
- **Sessions.** A return within the project's background timeout (30 s by
  default), for example from an external payment app, continues the same
  session.
- **Upload.** Batches are queued on disk (bounded by count, size and age)
  and uploaded with backoff and jitter. Server answers: 401, 408, 429 and
  5xx are retried (Retry-After honored, the queue is kept); 403 (project off
  or kill switch) stops and deletes the queue; 404 (backend without the
  feature) stops and keeps it; 400, 413 and 422 drop that batch; 507 ends the
  session's recording. Batches lost to the queue bounds are counted in the
  `dropped` field of their own session.
- **Consent before `start()`.** `setConsent` saves the choice at once (at
  `BugCapsule.init` if called earlier); withdrawing `analytics` deletes the
  queued data, session and device id even if `start()` never runs.

### Session recording

Recording is off unless the app sets `ExperienceOptions(recordingEnabled:
true)`, the project enables it, the user granted `recording`, and the session
is sampled (independently of analytics). Frames are taken from the Flutter
layer tree at most 2 per second and only when the screen changed, at most
480 px wide, as JPEG.

Masking happens on the device before encoding: all text, text fields
(including obscured ones), images (also as `DecorationImage` in box, shape
and sliver decorations and in `Ink`), platform views (WebView, maps, native
video), video textures, error widgets and anything inside `BugCapsuleMask` are
replaced by flat gray boxes. Decorations that cannot paint an image (colors,
gradients, borders, shadows, including the edge shadow of iOS/macOS page
transitions) stay visible; a decoration type the SDK does not know is masked
over its own area. Routes that are offstage or were never shown paint nothing
and are skipped. If the masks cannot be determined for a frame, the frame is
dropped. After 10 frames in a row are dropped, the session reports the
recording as `partial` (or `unsupported_platform` while no frame of the
session was stored), which the dashboard shows as missing or partial media.
This state is not final: when frames come out again, the next batch reports
`recording` again and the frames stored meanwhile are uploaded only after that
batch, so the server never refuses them. A gap that ends this way is not
labelled; a session whose frames never recover shows `sdk_unsupported`.
There is no unmask option.

```dart
BugCapsuleMask(child: AccountBalanceCard(balance: balance))
```

Limits to know:

- Text or images drawn with `CustomPaint`/`Canvas`, and images painted
  through a `ShaderMask` (an `ImageShader`), are not detected as text or
  images: wrap them in `BugCapsuleMask`.
- Icons from icon fonts are text and are masked.
- The keyboard and system dialogs are not in Flutter's layers and are never
  recorded. Platform views (WebView, maps, video) are replaced by a gray box
  over their area; on Android, texture-based platform views are in the layer
  and are masked by that box.
- `recordingWifiOnly: true` needs `isUnmeteredNetwork` (the SDK has no
  connectivity dependency); without it recordings wait.
- JPEG encoding runs in a background isolate with a built-in encoder (no
  extra dependency, no native code).

### Support matrix

Everything is pure Dart on the Flutter framework (no native code).

| Capability | Android | iOS | macOS | Windows / Linux |
| --- | --- | --- | --- | --- |
| Session analytics, screens, taps, gestures, scroll | Implemented; device/emulator unverified | Implemented; host tests with iOS platform behavior; device/simulator unverified | Smoke-tested on desktop | Implemented; unverified |
| Errors and freezes linked to monitoring | Implemented; device/emulator unverified | Implemented; device/simulator unverified | Host tests only | Implemented; unverified |
| Session recording (masked frames) | Implemented; device/emulator unverified | Implemented; host tests with Cupertino page transitions; device/simulator unverified | Smoke-tested on desktop | Implemented; unverified |
| Platform views in recordings | Masked box (unverified on device) | Masked box (unverified on device) | Masked box | Masked box |

"Smoke-tested" means an integration test run on macOS desktop
(`flutter test integration_test -d macos`) with a real engine, real JPEG
encoding and a local fake backend: masked frames show the real layout, with
text and images as gray boxes. It is not a release build and the example app
in this repository has no macOS runner; the run used a local one. Host tests
(`flutter test`) cover the rest. Startup, frame
time, memory and battery overhead have not been measured on phones yet.
Flutter web is not a target of this SDK; use the BugCapsule web SDK there.

Element keys based on widget types change with obfuscated builds
(`--obfuscate`): give important controls a `ValueKey<String>` or a Semantics
`identifier` for keys that stay stable across releases.

## Bundled service integrations

Firebase, location, Google Maps and Stripe adapters are included in `bug_capsule`.
Import the library you use and register its integration with `BugCapsule.init`:

```dart
import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/google_maps.dart';

await BugCapsule.init(integrations: [BugCapsuleGoogleMaps()]);
```

Guides: [Firebase](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/packages/bug_capsule/doc/integrations/firebase.md),
[location](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/packages/bug_capsule/doc/integrations/geolocator.md),
[Google Maps](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/packages/bug_capsule/doc/integrations/google_maps.md), [Stripe](https://github.com/BugCapsule/bug_capsule_flutter_sdk/blob/main/packages/bug_capsule/doc/integrations/stripe.md).
The repository copies of these guides are under `packages/bug_capsule/doc/integrations`.

Starting with `0.4.1-beta.13`, these integrations ship in the core SDK. Older
SDK versions use separate adapter packages. When upgrading, remove those
four dependencies and replace `package:bug_capsule_NAME/bug_capsule_NAME.dart`
with `package:bug_capsule/NAME.dart`. Keep the same integration constructors.
Adapter identifiers and protocol versions are unchanged so existing capsules
continue to match their recorded dependencies.

The bundled SDK requires Dart 3.10+ and Flutter 3.41+. Its dependency graph now
includes Firebase plugins and the location, Maps and Stripe platform interfaces,
even when their libraries are not imported. Firebase native build requirements
therefore apply to all consumers; do not initialize Firebase unless your app uses
it. Maps, geolocator and Stripe apps still install and configure their actual
service plugins. Adapters are activated only when registered.
`bug_capsule_native` and `bug_capsule_patch` remain separate native packages.
