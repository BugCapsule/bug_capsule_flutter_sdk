import 'dart:convert';
import 'dart:io';

import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/src/experience/experience.dart'
    show ExperienceTestOverrides;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bug_capsule/src/experience/transport.dart' show EaRetry;

import 'ea_test_kit.dart' as kit;

/// Capture transport whose config carries (or not) the experience block.
class ConfigTransport implements BugCapsuleTransport {
  ConfigTransport(this.experience);
  Map<String, Object?>? experience;
  bool enabled = true;

  @override
  Future<ConfigFetchResult> fetchConfig() async => ConfigFetched(
    RemoteCaptureConfig(
      enabled: enabled,
      sampleRate: 1,
      maxCapsuleBytes: 5 * 1024 * 1024,
      captureNetworkBodies: false,
      redactKeys: const [],
      configTtlSeconds: 300,
      fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
      experience: experience,
    ),
  );

  @override
  Future<UploadResult> upload(List<int> bytes) async =>
      const UploadResult(UploadStatus.uploaded, serverId: 's1');

  @override
  void close() {}
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ConfigTransport capture;
  late kit.FakeTransport ea;
  final originalDebugPrint = debugPrint;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bugcapsule-ea-rt-');
    capture = ConfigTransport(kit.backendConfig());
    ea = kit.FakeTransport();
    debugPrint = (String? message, {int? wrapWidth}) {};
    BugCapsule.debugOverrides = BugCapsuleTestOverrides(
      storageDirectory: dir,
      transport: capture,
    );
  });

  tearDown(() async {
    await BugCapsuleExperience.resetForTest();
    await BugCapsule.resetForTest();
    BugCapsule.debugOverrides = null;
    debugPrint = originalDebugPrint;
    for (var i = 0; i < 20 && dir.existsSync(); i++) {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        await settle();
      }
    }
  });

  Future<void> init({bool collectionEnabled = true}) async {
    await BugCapsule.init(
      config: BugCapsuleConfig(
        appVersion: '2.4.0',
        appBuild: '42',
        mode: CaptureMode.qa,
        autoCaptureOnFailure: false,
        collectionEnabled: collectionEnabled,
        backend: const BugCapsuleBackendConfig(
          url: 'https://bugcapsule.test',
          ingestKey: 'bci_test',
        ),
      ),
      appRunner: () {},
    );
    await settle();
  }

  Future<ExperienceStatus> startEa([
    ExperienceOptions options = const ExperienceOptions(),
  ]) {
    BugCapsuleExperience.debugOverrides = ExperienceTestOverrides(
      transport: ea,
      timers: kit.ManualTimers(),
    );
    return BugCapsuleExperience.start(options);
  }

  Directory eaDir() => Directory('${dir.path}/experience');

  group('unchanged when not started', () {
    test('no experience files, no consent, and the config cache is '
        'byte-identical without the block', () async {
      capture.experience = null;
      await init();
      expect(eaDir().existsSync(), isFalse);
      expect(BugCapsuleExperience.status.state, ExperienceState.off);
      final cache = File('${dir.path}/remote_config.json');
      expect(cache.existsSync(), isTrue);
      expect(cache.readAsStringSync(), isNot(contains('experience')));
    });

    test(
      'a project with the block still captures nothing until start()',
      () async {
        await init();
        expect(eaDir().existsSync(), isFalse);
        BugCapsuleExperience.track('checkout_started');
        BugCapsuleExperience.identify('user-1');
        await BugCapsuleExperience.flush();
        expect(ea.batches, isEmpty);
      },
    );

    test('start() before BugCapsule.init stays off', () async {
      final s = await startEa();
      expect(s.state, ExperienceState.off);
    });
  });

  group('remote config', () {
    test('the experience block survives the cache round trip', () {
      final c = RemoteCaptureConfig.fromJson({
        'enabled': true,
        'sampleRate': 1,
        'maxCapsuleBytes': 1000,
        'captureNetworkBodies': false,
        'redactKeys': <String>[],
        'configTtlSeconds': 60,
        'experience': kit.backendConfig(),
      });
      expect(c.experience!['version'], 7);
      final again = RemoteCaptureConfig.fromJson(
        jsonDecode(jsonEncode(c.toJson())) as Map<String, Object?>,
      );
      expect(again.experience, c.experience);
    });

    test('a malformed block never breaks the capture config', () {
      final c = RemoteCaptureConfig.fromJson({
        'enabled': true,
        'sampleRate': 1,
        'maxCapsuleBytes': 1000,
        'captureNetworkBodies': false,
        'redactKeys': <String>[],
        'configTtlSeconds': 60,
        'experience': 'yes please',
      });
      expect(c.enabled, isTrue);
      expect(c.experience, isNull);
      expect(c.toJson().containsKey('experience'), isFalse);
    });
  });

  group('runtime wiring', () {
    test(
      'consent before start is persisted; nothing before analytics consent',
      () async {
        await init();
        await BugCapsuleExperience.setConsent(analytics: false);
        final s = await startEa();
        expect(s.state, ExperienceState.consentRequired);
        await BugCapsuleExperience.flush();
        expect(ea.batches, isEmpty);
        await BugCapsuleExperience.setConsent(analytics: true);
        expect(BugCapsuleExperience.status.state, ExperienceState.active);
        BugCapsuleExperience.track('checkout_started', {'step': 1});
        await BugCapsuleExperience.flush();
        await settle();
        expect(
          ea.types,
          containsAll(['session.start', 'screen.view', 'custom']),
        );
        final consent =
            jsonDecode(
                  File(
                    '${dir.path}/experience/consent.json',
                  ).readAsStringSync(),
                )
                as Map;
        expect(consent['analytics'], isTrue);
        expect(BugCapsuleExperience.consent.recording, isFalse);
      },
    );

    test(
      'setCollectionEnabled(false) stops and purges Experience Analytics',
      () async {
        await init();
        await BugCapsuleExperience.setConsent(analytics: true);
        ea.script.add((_) => const EaRetry('offline'));
        await startEa();
        BugCapsuleExperience.track('x');
        await BugCapsuleExperience.flush();
        await settle();
        expect(
          Directory('${dir.path}/experience/batches').listSync(),
          isNotEmpty,
        );
        await BugCapsule.setCollectionEnabled(false);
        await settle();
        expect(
          BugCapsuleExperience.status.state,
          ExperienceState.collectionDisabled,
        );
        expect(Directory('${dir.path}/experience/batches').listSync(), isEmpty);
      },
    );

    test(
      'clearLocalData deletes queued data but keeps the consent choice',
      () async {
        await init();
        await BugCapsuleExperience.setConsent(analytics: true);
        ea.script.add((_) => const EaRetry('offline'));
        await startEa();
        BugCapsuleExperience.track('x');
        await BugCapsuleExperience.flush();
        await settle();
        await BugCapsule.clearLocalData();
        await settle();
        final batches = Directory('${dir.path}/experience/batches');
        expect(batches.existsSync() ? batches.listSync() : const [], isEmpty);
        expect(
          File('${dir.path}/experience/consent.json').existsSync(),
          isTrue,
        );
        expect(BugCapsuleExperience.consent.analytics, isTrue);
      },
    );

    test('the global kill switch from config stops it', () async {
      await init();
      await BugCapsuleExperience.setConsent(analytics: true);
      await startEa();
      expect(BugCapsuleExperience.status.state, ExperienceState.active);
      capture.experience = kit.backendConfig(killed: true);
      await BugCapsule.refreshRemoteConfig();
      await settle();
      expect(BugCapsuleExperience.status.state, ExperienceState.disabled);
    });

    test('a handled error links to the monitoring event id', () async {
      await init();
      await BugCapsuleExperience.setConsent(analytics: true);
      await startEa();
      BugCapsule.captureException(StateError('CANARY-SECRET-7f3a'));
      await settle();
      await BugCapsuleExperience.flush();
      await settle();
      final err = ea.events.where((e) => e['type'] == 'error').toList();
      expect(err, hasLength(1));
      expect(err.single['props'], {'handled': true, 'kind': 'exception'});
      expect(err.single['errorEventId'], isNotNull);
      for (final b in ea.batches) {
        kit.expectNoCanary(b);
      }
    });

    test('stop() deletes queued data and detaches', () async {
      await init();
      await BugCapsuleExperience.setConsent(analytics: true);
      ea.script.add((_) => const EaRetry('offline'));
      await startEa();
      BugCapsuleExperience.track('x');
      await BugCapsuleExperience.flush();
      await settle();
      await BugCapsuleExperience.stop();
      await settle();
      expect(Directory('${dir.path}/experience/batches').listSync(), isEmpty);
      expect(BugCapsuleExperience.status.state, ExperienceState.off);
    });
  });
}
