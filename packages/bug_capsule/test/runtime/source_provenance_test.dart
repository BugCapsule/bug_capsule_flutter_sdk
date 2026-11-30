import 'dart:io';

import 'package:bug_capsule/bug_capsule.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Build provenance (`build.gitSha`): a build without BUGCAPSULE_GIT_SHA keeps
/// producing `partial` capsules, and now says so at startup and in status so
/// the gap is fixed before the build ships rather than discovered in replay.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late List<String> logs;
  final originalDebugPrint = debugPrint;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bugcapsule-provenance-');
    logs = [];
    debugPrint = (String? message, {int? wrapWidth}) => logs.add(message ?? '');
    BugCapsule.debugOverrides = BugCapsuleTestOverrides(storageDirectory: dir);
  });

  tearDown(() async {
    await BugCapsule.resetForTest();
    BugCapsule.debugOverrides = null;
    debugPrint = originalDebugPrint;
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<void> start({
    String? gitSha,
    CaptureMode mode = CaptureMode.qa,
    bool enabled = true,
    double productionSampleRate = 1,
    BugCapsuleTransport? transport,
  }) async {
    BugCapsule.debugOverrides = BugCapsuleTestOverrides(
      storageDirectory: dir,
      transport: transport,
    );
    var ran = false;
    await BugCapsule.init(
      config: BugCapsuleConfig(
        appVersion: '1.0.0',
        appBuild: '1',
        mode: mode,
        gitSha: gitSha,
        enabled: enabled,
        productionSampleRate: productionSampleRate,
        autoCaptureOnFailure: false,
      ),
      appRunner: () => ran = true,
    );
    expect(ran, isTrue);
  }

  Iterable<String> provenanceWarnings() =>
      logs.where((l) => l.contains('BUGCAPSULE_GIT_SHA was not set'));

  test('a recording build without a SHA warns once, reports it in status and '
      'still writes a partial (not ineligible) capsule', () async {
    await start();
    expect(BugCapsule.isRecording, isTrue);

    final warnings = provenanceWarnings().toList();
    expect(warnings, hasLength(1));
    expect(warnings.single, startsWith('[bugcapsule] '));
    expect(warnings.single, contains('partial (build.gitSha)'));
    expect(
      warnings.single,
      contains(r'--dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)'),
    );

    final i = BugCapsule.status.instrumentation;
    expect(i.sourcePinned, isFalse);
    expect(i.sourceGap, 'BUGCAPSULE_GIT_SHA was not set at build time');
    expect(
      i.toJson(),
      allOf(
        containsPair('sourcePinned', false),
        containsPair(
          'sourceGap',
          'BUGCAPSULE_GIT_SHA was not set at build time',
        ),
      ),
    );
    // The cross-SDK setup steps are unchanged.
    expect(i.missing, ['network', 'navigation', 'app_state']);

    BugCapsule.fail('checkout.total');
    final r = (await BugCapsule.capture())!;
    final capsule = CapsuleCodec.decode(await r.file.readAsBytes());
    final e = capsule.manifest.eligibility;
    expect(e.status, EligibilityStatus.partial);
    final gap = e.missing.singleWhere((m) => m.dependency == 'build.gitSha');
    expect(gap.reason, 'BUGCAPSULE_GIT_SHA was not set at build time');
    expect(gap.blocking, isFalse);
    expect(provenanceWarnings(), hasLength(1), reason: 'once per launch');
  });

  test('production capture without a SHA warns too', () async {
    await start(mode: CaptureMode.production);
    expect(BugCapsule.isRecording, isTrue);
    expect(provenanceWarnings(), hasLength(1));
    expect(BugCapsule.status.instrumentation.sourcePinned, isFalse);
  });

  test(
    'a pinned build is silent and its capsule has no build.gitSha gap',
    () async {
      await start(gitSha: 'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0');
      expect(provenanceWarnings(), isEmpty);
      final i = BugCapsule.status.instrumentation;
      expect(i.sourcePinned, isTrue);
      expect(i.sourceGap, isNull);

      BugCapsule.fail('checkout.total');
      final r = (await BugCapsule.capture())!;
      final capsule = CapsuleCodec.decode(await r.file.readAsBytes());
      expect(
        capsule.manifest.eligibility.missing.map((m) => m.dependency),
        isNot(contains('build.gitSha')),
      );
      expect(
        capsule.manifest.gitSha,
        'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0',
      );
    },
  );

  test('an empty SHA counts as missing', () async {
    await start(gitSha: '');
    expect(provenanceWarnings(), hasLength(1));
    expect(BugCapsule.status.instrumentation.sourcePinned, isFalse);
  });

  test(
    'a production launch left out by sampling still warns: the build owner '
    'must see it on every launch, not one in ten',
    () async {
      await start(mode: CaptureMode.production, productionSampleRate: 0);
      expect(BugCapsule.isRecording, isFalse);
      expect(provenanceWarnings(), hasLength(1));
      expect(BugCapsule.status.instrumentation.sourcePinned, isFalse);
    },
  );

  test('enabled: false does not warn', () async {
    await start(enabled: false);
    expect(BugCapsule.isRecording, isFalse);
    expect(provenanceWarnings(), isEmpty);
  });

  test('a cached kill switch does not warn', () async {
    final transport = _Transport()..enabled = false;
    await start(transport: transport);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(transport.fetches, greaterThan(0));
    await BugCapsule.resetForTest();
    logs.clear();

    transport.offline = true;
    await start(transport: transport);
    expect(BugCapsule.isRecording, isFalse);
    expect(provenanceWarnings(), isEmpty);
  });

  test('consent off does not warn', () async {
    await BugCapsule.setCollectionEnabled(false);
    await start();
    expect(BugCapsule.isRecording, isFalse);
    expect(provenanceWarnings(), isEmpty);
  });

  test('status before init does not claim a pinned source', () {
    final i = BugCapsule.status.instrumentation;
    expect(i.sourcePinned, isFalse);
    expect(i.sourceGap, isNull);
  });
}

class _Transport implements BugCapsuleTransport {
  bool enabled = true;
  bool offline = false;
  int fetches = 0;

  @override
  Future<ConfigFetchResult> fetchConfig() async {
    fetches++;
    if (offline) return const ConfigFetchFailed('offline');
    return ConfigFetched(
      RemoteCaptureConfig(
        enabled: enabled,
        sampleRate: 1,
        maxCapsuleBytes: 5 * 1024 * 1024,
        captureNetworkBodies: false,
        redactKeys: const [],
        configTtlSeconds: 300,
        fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  Future<UploadResult> upload(List<int> bytes) async =>
      const UploadResult(UploadStatus.uploaded, serverId: 'srv-1');

  @override
  void close() {}
}
