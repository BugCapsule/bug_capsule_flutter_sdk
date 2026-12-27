## 0.2.1 — 2026-12-27

Support bug_capsule 0.6.0 with the verified Android and iOS runtime from 0.2.0.

## 0.2.0

- Support BugCapsule 0.5.x on Android and iOS. Requires Dart 3.10 and Flutter 3.41 or later.

## 0.1.0

- Stable release for BugCapsule 0.4.1.

## 0.1.0-dev.2 — 2026-11-09

- Harden HTTP delivery, signed keyring invalidation and receipt acknowledgement.
- Embed engine 84e0431, including safe BASE fallback on activation journal failure.
- Verified real SDK crash-triggered signed rollback on Android and iOS simulators.

## 0.1.0-dev.1

- First hosted prerelease of the signed module/surface patch runtime for Android and iOS.
- Bundle native JNI libraries and an iOS device/simulator XCFramework; no native runtime download during application execution.
- Provide authenticated HTTP update/receipt transport, signed authorization, rollback, and capture/replay integration with bug_capsule.
