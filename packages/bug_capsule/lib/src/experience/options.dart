import 'dart:async';

/// Maps an automatically derived screen name (route name or GoRouter path
/// pattern) to the name to report. Return null to keep it. Return patterns
/// (`/product/:id`), never ids.
typedef ExperienceScreenNameMapper = String? Function(String name);

/// Answers whether the device is on an unmetered network (Wi-Fi, Ethernet):
/// true / false, or null when unknown. Used only for
/// [ExperienceOptions.recordingWifiOnly] (or the project's `uploadOn: wifi`);
/// the SDK has no network-state dependency of its own.
typedef ExperienceNetworkCheck = FutureOr<bool?> Function();

/// What the app allows Experience Analytics to do
/// (`BugCapsuleExperience.start`). Every value defaults to the strictest
/// setting; the project settings (`/v1/sdk/config` `experience`) can only
/// narrow them: switches are `app ∧ project`, rates `min(app, project)`.
///
/// ```dart
/// BugCapsuleExperience.start(const ExperienceOptions(
///   recordingEnabled: true, // still needs the project setting and recording consent
///   propertyAllowlist: {'plan', 'step'},
/// ));
/// ```
class ExperienceOptions {
  const ExperienceOptions({
    this.analyticsSampleRate = 1,
    this.autocaptureScreens = true,
    this.autocaptureTaps = true,
    this.autocaptureGestures = true,
    this.autocaptureScroll = true,
    this.autocaptureErrors = true,
    this.autocaptureFreezes = true,
    this.recordingEnabled = false,
    this.recordingSampleRate = 1,
    this.recordingWifiOnly = false,
    this.isUnmeteredNetwork,
    this.propertyAllowlist,
    this.captureElementText = false,
    this.screenNameMapper,
    this.layoutVersion = '',
    this.queueMaxBatches = 200,
    this.queueMaxBytes = 5 * 1024 * 1024,
    this.queueMaxAge = const Duration(days: 3),
    this.chunkQueueMaxCount = 20,
    this.chunkQueueMaxBytes = 10 * 1024 * 1024,
    this.chunkQueueMaxAge = const Duration(days: 1),
    this.frozenFrameThreshold = const Duration(milliseconds: 700),
  });

  /// Upper bound of the analytics sample rate (default 1: the project rate
  /// applies).
  final double analyticsSampleRate;

  /// Screen visits from `BugCapsuleNavigatorObserver`, `BugCapsuleGoRouter`
  /// and `setScreenName`, plus `nav.change`.
  final bool autocaptureScreens;
  final bool autocaptureTaps;

  /// Double taps, long presses and swipes.
  final bool autocaptureGestures;
  final bool autocaptureScroll;

  /// Errors, linked to the monitoring event (and its capsule) when
  /// monitoring is on.
  final bool autocaptureErrors;

  /// Frozen frames (`freeze`, kind `jank`) from the engine's frame timings.
  final bool autocaptureFreezes;

  /// Visual session recording (masked frames): off unless true here, on in
  /// the project, and the user granted `recording` consent.
  final bool recordingEnabled;

  /// Upper bound of the recording sample rate.
  final double recordingSampleRate;

  /// Upload recordings on unmetered networks only (the project can require
  /// it too). Needs [isUnmeteredNetwork]; without an answer recordings wait.
  final bool recordingWifiOnly;
  final ExperienceNetworkCheck? isUnmeteredNetwork;

  /// Custom event / outcome property keys the app is willing to send (they
  /// must be on the project allowlist too). Null: the project's list.
  final Set<String>? propertyAllowlist;

  /// Visible text of tapped controls (≤ 40 chars, scrubbed) as
  /// `element.label`. Off by default (D27); needs the project setting
  /// `capture.elementText` too. Never for text fields or masked widgets.
  final bool captureElementText;

  final ExperienceScreenNameMapper? screenNameMapper;

  /// Layout version used in `layoutRev` (heatmaps never mix versions).
  final String layoutVersion;

  /// Persisted event queue bounds (the project's offline budget can lower
  /// the bytes).
  final int queueMaxBatches;
  final int queueMaxBytes;
  final Duration queueMaxAge;

  /// Persisted recording queue bounds.
  final int chunkQueueMaxCount;
  final int chunkQueueMaxBytes;
  final Duration chunkQueueMaxAge;

  /// A frame whose build + raster time reaches this is reported as a freeze
  /// (Flutter's "frozen frame" is 700 ms).
  final Duration frozenFrameThreshold;
}

/// Why Experience Analytics is (not) capturing.
enum ExperienceState {
  /// `BugCapsuleExperience.start` not called, or `stop` called.
  off,

  /// The user has not granted the `analytics` purpose.
  consentRequired,

  /// Waiting for the project config (nothing leaves the device until then).
  pending,
  active,

  /// This session was not selected by the analytics sample rate.
  sampledOut,

  /// The project or server has Experience Analytics off, or a kill switch
  /// fired.
  disabled,

  /// `BugCapsule.setCollectionEnabled(false)` or `BugCapsuleConfig.enabled`
  /// false, or a replay is running.
  collectionDisabled,

  /// No backend configured (no token / backend).
  notConfigured,

  /// The backend does not support Experience Analytics (404): off for this
  /// process.
  unsupported,
}

enum OutcomeStatus {
  success('success'),
  failure('failure'),
  abandoned('abandoned');

  const OutcomeStatus(this.wire);
  final String wire;
}

/// Snapshot of Experience Analytics on this device.
class ExperienceStatus {
  const ExperienceStatus({
    required this.state,
    this.sessionId,
    this.recording,
    this.analyticsConsent = false,
    this.recordingConsent = false,
    this.recorded = 0,
    this.sealed = 0,
    this.dropped = 0,
    this.sent = 0,
    this.rejected = 0,
    this.queuedBatches = 0,
    this.queuedChunks = 0,
    this.propsDroppedBudget = 0,
    this.eventsDroppedBudget = 0,
  });

  final ExperienceState state;

  /// The current session id (null when not capturing).
  final String? sessionId;

  /// Why this session has (no) recording: `recording`, `not_sampled`,
  /// `consent_denied`, ...
  final String? recording;
  final bool analyticsConsent;
  final bool recordingConsent;
  final int recorded;
  final int sealed;
  final int dropped;
  final int sent;
  final int rejected;
  final int queuedBatches;
  final int queuedChunks;

  /// Local diagnostic `ea_props_dropped_budget`: properties dropped because
  /// their event took longer than the 16 ms scrub budget on the UI isolate.
  final int propsDroppedBudget;

  /// Local diagnostic `ea_events_dropped_budget`: screen views and taps
  /// dropped because their key took longer than that budget.
  final int eventsDroppedBudget;

  @override
  String toString() =>
      'ExperienceStatus(state: ${state.name}, sessionId: $sessionId, '
      'recording: $recording, consent: ($analyticsConsent, $recordingConsent), '
      'recorded: $recorded, sealed: $sealed, dropped: $dropped, sent: $sent, '
      'rejected: $rejected, queued: ($queuedBatches, $queuedChunks), '
      'budgetDrops: ($propsDroppedBudget, $eventsDroppedBudget))';
}
