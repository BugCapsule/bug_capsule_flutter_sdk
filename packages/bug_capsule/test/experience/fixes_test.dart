// EA-22b: regression tests for QA EA-16 findings and decisions D38–D41.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/src/experience/engine.dart';
import 'package:bug_capsule/src/experience/experience.dart'
    show ExperienceTestOverrides;
import 'package:bug_capsule/src/experience/inspector.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/store.dart';
import 'package:bug_capsule/src/experience/transport.dart';
import 'package:bug_capsule/src/runtime/experience_link.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';
import 'engine_test.dart' show FakeRecorder;
import 'runtime_test.dart' show ConfigTransport;

void main() {
  group('engine', () {
    late Rig rig;
    FakeRecorder? recorder;

    Future<void> make({
      ExperienceOptions options = const ExperienceOptions(),
      bool withRecorder = false,
    }) async {
      recorder = null;
      rig = await Rig.create(
        options: withRecorder
            ? const ExperienceOptions(recordingEnabled: true)
            : options,
        recorderFactory: withRecorder
            ? (h) => recorder = FakeRecorder(h)
            : null,
      );
    }

    tearDown(() async => rig.close());

    List<String> namesWithUser(String user) => [
      for (final b in rig.transport.decoded)
        if ((b['session']! as Map)['userId'] == user)
          for (final e in b['events']! as List)
            (e as Map)['type'] == 'custom'
                ? 'custom:${(e['props'] as Map)['name']}'
                : e['type'] as String,
    ];

    test('D39: identify while the config is pending never stamps earlier '
        'events and is emitted at its position', () async {
      await make();
      rig.host
        ..fetched = false
        ..fresh = false;
      rig.engine.start();
      expect(rig.engine.state, ExperienceState.pending);
      rig.engine.newVisit('/shop', 'initial', null, rig.m, rig.w);
      rig.engine.track('pre_login_browse', null, rig.m, rig.w);
      rig.engine.identify('user-alice', rig.m, rig.w);
      rig.engine.track('post_login', null, rig.m, rig.w);
      rig.host.fetched = true;
      rig.engine.evaluate();
      await rig.flush();
      final withUser = namesWithUser('user-alice');
      expect(withUser, ['identity.identify', 'custom:post_login']);
      final types = rig.transport.types;
      expect(
        types.indexOf('identity.identify'),
        greaterThan(types.indexOf('custom')),
      );
      final all = [for (final e in rig.transport.events) e['seq']! as int];
      expect(all, [for (var i = 0; i < all.length; i++) i]);
      exportFixture(
        'batch-07-identify-pending.json',
        rig.transport.batches.last,
      );
    });

    test('D39: identify before capture starts applies from the session '
        'start and is emitted', () async {
      await make();
      rig.analytics = false;
      rig.engine.start();
      rig.engine.identify('user-bob', rig.m, rig.w);
      rig.analytics = true;
      rig.engine.evaluate();
      rig.engine.newVisit('/home', 'initial', null, rig.m, rig.w);
      await rig.flush();
      expect(rig.transport.types, contains('identity.identify'));
      final first = rig.transport.decoded.first['session']! as Map;
      expect(
        first.containsKey('userId'),
        isFalse,
        reason: 'session.start is sealed before the identify',
      );
      expect(namesWithUser('user-bob'), contains('screen.view'));
    });

    test('D39: reset while pending drops the buffered events', () async {
      await make();
      rig.host
        ..fetched = false
        ..fresh = false;
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.engine.identify('user-alice', rig.m, rig.w);
      rig.engine.track('alice_private', null, rig.m, rig.w);
      rig.engine.reset(rig.m, rig.w);
      rig.host.fetched = true;
      rig.engine.evaluate();
      await rig.flush();
      expect(
        utf8.decode(rig.transport.batches.expand((b) => b).toList()),
        isNot(contains('alice_private')),
      );
      expect(namesWithUser('user-alice'), isEmpty);
    });

    test('D40: secrets in route segments become :redacted', () {
      final cases = {
        '/pay/4111 1111 1111 1111': '/pay/:redacted',
        '/pay/4111-1111-1111-1111': '/pay/:redacted',
        '/pay/4111%201111%201111%201111': '/pay/:redacted',
        '/reset/hunter2-Pa55word!': '/reset/:redacted',
        '/verify/otp-482913': '/verify/:redacted',
        '/u/jane.doe@example.com/edit': '/u/:redacted/edit',
        '/k/sk_live_abcdefgh1234': '/k/:redacted',
        '/call/+20 100 123 4567': '/call/:redacted',
        '/product/shoes': '/product/shoes',
        'checkout/payment': 'checkout/payment',
        '/product/42': '/product/:id',
        // D46: whitespace collapses to one space, never `-`.
        '/my orders': '/my orders',
      };
      cases.forEach((raw, want) {
        expect(EaNormalize.screenKey(raw), want, reason: raw);
      });
      expect(
        EaNormalize.screenKey('/t/plain', (s) => s == 'plain' ? 'x' : s),
        '/t/:redacted',
        reason: 'whatever the device Redactor would change',
      );
    });

    test('D40: route canaries never reach the wire', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/home', 'initial', null, rig.m, rig.w);
      for (final r in [
        '/pay/4111 1111 1111 1111',
        '/pay/4111-1111-1111-1111',
        '/reset/hunter2-Pa55word!',
        '/verify/otp-482913',
      ]) {
        rig.engine.newVisit(r, 'navigation', 'push', rig.m, rig.w);
      }
      rig.engine.setScreenName('pay/4111-1111-1111-1111', rig.m, rig.w);
      await rig.flush();
      for (final b in rig.transport.batches) {
        expectNoCanary(b);
      }
      exportFixture('batch-08-routes.json', rig.transport.batches.last);
    });

    test('D41: status table', () {
      EaSendResult c(int s, [Map<String, Object?>? j]) =>
          EaSendResult.classify(s, j, const Duration(seconds: 7));
      expect(c(401), isA<EaRetry>());
      expect((c(401) as EaRetry).retryAfter, const Duration(seconds: 7));
      expect(c(403, {'code': 'capture_disabled'}), isA<EaDisabled>());
      expect(c(404), isA<EaUnsupported>());
      for (final s in [400, 413, 422]) {
        expect(c(s), isA<EaRejected>(), reason: '$s');
      }
      expect(c(409, {'reason': 'session_unknown'}), isA<EaRetry>());
      expect(c(409, {'reason': 'chunk_conflict'}), isA<EaRejected>());
      expect((c(507) as EaRejected).code, 'quota_exceeded');
      for (final s in [408, 429, 500, 502, 503]) {
        expect(c(s), isA<EaRetry>(), reason: '$s');
      }
    });

    test('D41: 401 keeps the queue and retries', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add(
        (_) => EaSendResult.classify(401, {'code': 'unauthorized'}, null),
      );
      await rig.flush();
      expect(rig.engine.state, ExperienceState.active);
      expect(rig.files('batches'), isNotEmpty);
      expect(rig.engine.backoffMs(QueueKind.batch), greaterThan(0));
      rig.clock.advance(rig.engine.backoffMs(QueueKind.batch) + 1);
      await rig.flush();
      expect(rig.files('batches'), isEmpty);
    });

    test('D41: 507 ends the recording for the session', () async {
      await make(withRecorder: true);
      rig.engine.start();
      rig.engine.newVisit('/checkout', 'initial', null, rig.m, rig.w);
      await rig.flush();
      rig.transport.chunkScript.add(
        () => EaSendResult.classify(507, {'code': 'recording_budget'}, null),
      );
      await recorder!.emit(1);
      await rig.flush();
      expect(rig.engine.session!.recState, RecordingState.budgetExceeded);
      expect(recorder!.running, isFalse);
      expect(rig.files('chunks'), isEmpty);
      expect(rig.engine.backoffMs(QueueKind.chunk), 0, reason: 'not retried');
    });

    test('retries carry attempt; sentAt is new on every attempt', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script
        ..clear()
        ..add((_) => const EaRetry('x'));
      await rig.flush();
      final first = rig.transport.decoded.first;
      rig.clock.advance(rig.engine.backoffMs(QueueKind.batch) + 1);
      await rig.flush();
      String firstId(Map<String, Object?> b) =>
          ((b['events']! as List).first as Map)['eventId']! as String;
      final decoded = rig.transport.decoded;
      final againAt = decoded.indexWhere(
        (b) => firstId(b) == firstId(first),
        1,
      );
      final again = decoded[againAt];
      expect(first.containsKey('attempt'), isFalse);
      expect(again['attempt'], 2);
      expect(again['sentAt'], greaterThan(first['sentAt']! as int));
      exportFixture('batch-09-attempt.json', rig.transport.batches[againAt]);
    });

    test('ui.response window follows friction.deadClick', () async {
      Future<bool> responds(
        int afterMs,
        Map<String, Object?>? deadClick,
      ) async {
        await make();
        if (deadClick != null) {
          rig.host.block = configWith(
            (c) => (c['friction']! as Map)['deadClick'] = deadClick,
          );
        }
        rig.engine.start();
        rig.engine.newVisit('/cart', 'initial', null, rig.m, rig.w);
        rig.engine.interaction(
          'ui.tap',
          const EaTarget({'key': 'key:pay', 'role': 'button'}, 0.5, 0.5),
          null,
          rig.m,
          rig.w,
        );
        rig.clock.advance(afterMs);
        rig.engine.newVisit('/pay', 'navigation', 'push', rig.m, rig.w);
        await rig.flush();
        final r = rig.transport.types.contains('ui.response');
        await rig.close();
        return r;
      }

      expect(
        await responds(2500, null),
        isTrue,
        reason: 'backend default 3000',
      );
      expect(
        await responds(700, {'responseMs': 300, 'slowMs': 500, 'deadMs': 800}),
        isTrue,
      );
      expect(
        await responds(900, {'responseMs': 300, 'slowMs': 500, 'deadMs': 800}),
        isFalse,
      );
      await make(); // for tearDown
    });

    test(
      'losses of an older session are not charged to the current one',
      () async {
        await make(options: const ExperienceOptions(queueMaxBatches: 2));
        rig.engine.start();
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        rig.transport.script.add((_) => const EaRetry('offline'));
        await rig.flush();
        final oldId = rig.engine.session!.id;
        rig.engine.reset(rig.m, rig.w);
        final newId = rig.engine.session!.id;
        for (var i = 0; i < 3; i++) {
          rig.engine.track('e$i', null, rig.m, rig.w);
          await rig.engine.flushNow();
        }
        // The old session's records were evicted: nothing charged to the new
        // session for them.
        expect(
          rig.files('batches').map((f) => f.path).join(),
          isNot(contains(oldId)),
        );
        rig.clock.advance(10 * 60000);
        await rig.flush();
        for (final b in rig.transport.decoded) {
          if ((b['session']! as Map)['id'] == newId) {
            final d = b['dropped'] as int? ?? 0;
            expect(
              d,
              lessThanOrEqualTo(3),
              reason: 'only the new session own losses',
            );
          }
        }
        // Own losses are reported by the owning session.
        final store = rig.store;
        expect(store.list(QueueKind.batch).length, lessThanOrEqualTo(2));
      },
    );

    test('analytics withdrawal deletes the device id', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.store.settle();
      expect(rig.store.get(ExperienceEngine.anonKey), isNotNull);
      rig.analytics = false;
      rig.engine.onAnalyticsConsentWithdrawn();
      expect(rig.store.get(ExperienceEngine.anonKey), isNull);
    });
  });

  test('store losses are attributed to the session that owned them', () async {
    final dir = Directory.systemTemp.createTempSync('bc-ea-loss-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final st = await ExperienceStore.open(dir);
    const a = '3b241101-e2bb-4255-8caf-4136c566a962';
    const b = '7d0b6a2e-58a3-4c1e-9e43-2a1f0b6c9d12';
    const lim = QueueLimits(2, 1 << 20, 1 << 40);
    await st.enqueue(QueueKind.batch, a, utf8.encode('{}'), lim, events: 4);
    await st.enqueue(
      QueueKind.batch,
      a,
      utf8.encode('{}'),
      lim,
      events: 5,
      carried: 1,
    );
    final r1 = await st.enqueue(
      QueueKind.batch,
      b,
      utf8.encode('{}'),
      lim,
      events: 2,
    );
    final r2 = await st.enqueue(
      QueueKind.batch,
      b,
      utf8.encode('{}'),
      lim,
      events: 3,
    );
    expect(r1.bySession, {a: 4});
    expect(r2.bySession, {a: 6});
    final tooBig = await st.enqueue(
      QueueKind.batch,
      b,
      utf8.encode('x' * 10),
      const QueueLimits(9, 5, 1 << 40),
      events: 7,
    );
    expect(tooBig.kept, isFalse);
    expect(tooBig.bySession, {b: 7});
  });

  group('element keys', () {
    test('developer key text never reaches the key', () {
      expect(EaNormalize.devKey('key', 'checkout_pay'), 'key:checkout_pay');
      expect(EaNormalize.devKey('id', 'cart.item'), 'id:cart.item');
      final k = EaNormalize.devKey('key', 'Pay now');
      expect(k, matches(RegExp(r'^key#[a-z]{8}$')));
      expect(EaNormalize.devKey('key', 'Pay now'), k, reason: 'stable');
      expect(EaNormalize.devKey('key', 'دفع الآن'), startsWith('key#'));
      expect(
        EaNormalize.devKey('key', '4111-1111-1111-1111'),
        startsWith('key#'),
      );
      expect(EaNormalize.elementKey(k), k);
    });

    test('secret tokens in element keys are redacted', () {
      expect(
        EaNormalize.elementKey('row-jane.doe@example.com'),
        isNot(contains('jane')),
      );
    });
  });

  group('runtime', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Directory dir;
    late ConfigTransport capture;
    late FakeTransport ea;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('bugcapsule-ea-fix-');
      capture = ConfigTransport(backendConfig());
      ea = FakeTransport();
      BugCapsule.debugOverrides = BugCapsuleTestOverrides(
        storageDirectory: dir,
        transport: capture,
      );
    });

    tearDown(() async {
      await BugCapsuleExperience.resetForTest();
      await BugCapsule.resetForTest();
      BugCapsule.debugOverrides = null;
      for (var i = 0; i < 20 && dir.existsSync(); i++) {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }
    });

    Future<void> init() async {
      await BugCapsule.init(
        config: const BugCapsuleConfig(
          appVersion: '2.4.0',
          appBuild: '42',
          mode: CaptureMode.qa,
          autoCaptureOnFailure: false,
          backend: BugCapsuleBackendConfig(
            url: 'https://bugcapsule.test',
            ingestKey: 'bci_test',
          ),
        ),
        appRunner: () {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }

    Future<ExperienceStatus> startEa() {
      BugCapsuleExperience.debugOverrides = ExperienceTestOverrides(
        transport: ea,
        timers: ManualTimers(),
      );
      return BugCapsuleExperience.start();
    }

    Map<String, Object?> consentFile() =>
        jsonDecode(
              File('${dir.path}/experience/consent.json').readAsStringSync(),
            )
            as Map<String, Object?>;

    List<FileSystemEntity> batches() {
      final d = Directory('${dir.path}/experience/batches');
      return d.existsSync() ? d.listSync() : const [];
    }

    test(
      'D38: withdrawal before start() is saved and purges at once',
      () async {
        await init();
        await BugCapsuleExperience.setConsent(analytics: true);
        ea.script.add((_) => const EaRetry('offline'));
        await startEa();
        BugCapsuleExperience.track('x');
        await BugCapsuleExperience.flush();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(batches(), isNotEmpty);
        // A new process: the app withdraws consent before calling start().
        await BugCapsuleExperience.resetForTest();
        await BugCapsule.resetForTest();
        await init();
        await BugCapsuleExperience.setConsent(analytics: false);
        expect(consentFile()['analytics'], isFalse);
        expect(batches(), isEmpty);
        final s = await startEa();
        expect(s.state, ExperienceState.consentRequired);
        await BugCapsuleExperience.flush();
        final sent = ea.batches.length;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(ea.batches.length, sent);
      },
    );

    test(
      'D38: a choice made before BugCapsule.init is saved at init',
      () async {
        await BugCapsuleExperience.setConsent(
          analytics: true,
          recording: false,
        );
        expect(
          File('${dir.path}/experience/consent.json').existsSync(),
          isFalse,
        );
        await init();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        final c = consentFile();
        expect(c['analytics'], isTrue);
        expect(c['recording'], isFalse);
      },
    );

    test(
      'clearLocalData while capturing keeps the new session.start',
      () async {
        await init();
        await BugCapsuleExperience.setConsent(analytics: true);
        await startEa();
        BugCapsuleExperience.track('before');
        await BugCapsuleExperience.flush();
        final before = BugCapsuleExperience.status.sessionId;
        await BugCapsule.clearLocalData();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        BugCapsuleExperience.track('after');
        await BugCapsuleExperience.flush();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        final after = BugCapsuleExperience.status.sessionId;
        expect(after, isNot(before));
        final types = [
          for (final b in ea.decoded)
            if ((b['session']! as Map)['id'] == after)
              for (final e in b['events']! as List) (e as Map)['type'],
        ];
        expect(types.first, 'session.start');
        expect(types, contains('custom'));
      },
    );
  });

  group('navigator observer', () {
    testWidgets('does not name routes while nothing listens', (tester) async {
      var calls = 0;
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          navigatorObservers: [
            BugCapsuleNavigatorObserver(
              routeName: (r) {
                calls++;
                return r.settings.name;
              },
            ),
          ],
          onGenerateRoute: (s) => MaterialPageRoute<void>(
            settings: s,
            builder: (_) => Text('${s.name}'),
          ),
        ),
      );
      unawaited(nav.currentState!.pushNamed('/orders'));
      await tester.pumpAndSettle();
      expect(calls, 0);
      // Named once, when Experience Analytics asks for its first screen.
      expect(ExperienceLink.lastRouteName, '/orders');
      expect(calls, 1);
      ExperienceLink.lastRoute = null;
    });
  });

  group('masking', () {
    testWidgets(
      'ShapeDecoration images are masked; FlutterLogoDecoration is not',
      (tester) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                Container(
                  key: const ValueKey('shape'),
                  width: 100,
                  height: 100,
                  decoration: ShapeDecoration(
                    shape: const StadiumBorder(),
                    image: DecorationImage(image: MemoryImage(_png)),
                  ),
                ),
                Container(
                  key: const ValueKey('plain'),
                  width: 100,
                  height: 100,
                  decoration: const ShapeDecoration(
                    shape: StadiumBorder(),
                    color: Color(0xFF00FF00),
                  ),
                ),
                const DecoratedBox(
                  key: ValueKey('custom'),
                  decoration: FlutterLogoDecoration(),
                  child: SizedBox(width: 50, height: 50),
                ),
              ],
            ),
          ),
        );
        final rects = EaInspector.maskRects(
          RendererBinding.instance.renderViews.first,
        )!;
        bool covered(String k) {
          final r = tester.getRect(find.byKey(ValueKey(k)));
          return rects.any(
            (m) =>
                m.inflate(0.5).contains(r.topLeft) &&
                m.inflate(0.5).contains(r.bottomRight),
          );
        }

        expect(covered('shape'), isTrue);
        expect(
          covered('custom'),
          isFalse,
          reason: 'FlutterLogoDecoration is image-free (EA-22c)',
        );
        expect(covered('plain'), isFalse);
      },
    );
  });
}

/// 1×1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);
