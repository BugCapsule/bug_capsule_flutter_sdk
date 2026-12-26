import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bug_capsule/src/experience/engine.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/options.dart';
import 'package:bug_capsule/src/experience/recorder.dart';
import 'package:bug_capsule/src/experience/store.dart';
import 'package:bug_capsule/src/experience/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';

/// A recorder that stores real `mobile.frames` chunks (masked synthetic
/// frames, real JPEG) whenever the engine closes a chunk.
class FakeRecorder implements Recorder {
  FakeRecorder(this.h);
  final RecorderHost h;
  bool live = false;
  bool running = false;
  int visits = 0;
  final List<bool> stored = [];

  @override
  void start(bool live) {
    this.live = live;
    running = true;
  }

  @override
  void promote() => live = true;
  @override
  void newVisit() => visits++;
  @override
  void checkpoint() {}
  @override
  void stop() => running = false;

  /// Encodes [frames] masked frames and hands one chunk to the engine.
  Future<bool> emit(int frames) async {
    final list = <EncodedFrame>[];
    for (var i = 0; i < frames; i++) {
      const w = 64, hh = 96;
      final px = Uint8List(w * hh * 4);
      for (var p = 0; p < px.length; p += 4) {
        px[p] = 30 + i;
        px[p + 1] = 120;
        px[p + 2] = 200;
        px[p + 3] = 255;
      }
      // A "text" area that must come out as one flat gray box.
      final rects = Float64List.fromList([8, 10, 56, 30]);
      list.add(
        maskAndEncode(px, w, hh, rects, h.quality, h.t(1000 + i * 500))!,
      );
    }
    final index = h.nextChunkIndex();
    final gz = FrameChunks.gzipped(
      h.sessionId,
      index,
      list.first.t,
      list.last.t,
      h.screenVisitId(),
      list,
    );
    final ok = await h.store(gz);
    stored.add(ok);
    return ok;
  }
}

void main() {
  late Rig rig;
  FakeRecorder? recorder;

  Future<Rig> make({
    ExperienceOptions? options,
    bool withRecorder = false,
    int seed = 7,
  }) async {
    recorder = null;
    rig = await Rig.create(
      options:
          options ??
          (withRecorder
              ? const ExperienceOptions(recordingEnabled: true)
              : const ExperienceOptions()),
      seed: seed,
      recorderFactory: withRecorder ? (h) => recorder = FakeRecorder(h) : null,
    );
    return rig;
  }

  tearDown(() async => rig.close());

  group('off by default', () {
    test('without analytics consent nothing is captured or stored', () async {
      await make();
      rig.analytics = false;
      rig.engine.start();
      expect(rig.engine.state, ExperienceState.consentRequired);
      rig.engine.track('checkout_started', null, rig.m, rig.w);
      rig.engine.newVisit('/home', 'initial', null, rig.m, rig.w);
      await rig.flush();
      expect(rig.transport.batches, isEmpty);
      expect(rig.files('batches'), isEmpty);
      expect(
        rig.engine.store.get(ExperienceEngine.anonKey),
        isNull,
        reason: 'no device id before consent',
      );
    });

    test('an older backend (no experience block) leaves it off', () async {
      await make();
      rig.host.block = null;
      rig.engine.start();
      expect(rig.engine.state, ExperienceState.disabled);
      expect(rig.transport.batches, isEmpty);
    });

    test('no backend: not configured, nothing stored', () async {
      await make();
      rig.host.configured = false;
      rig.engine.start();
      expect(rig.engine.state, ExperienceState.notConfigured);
      rig.engine.track('x', null, rig.m, rig.w);
      await rig.flush();
      expect(rig.files('batches'), isEmpty);
    });
  });

  test(
    'waits for a config fetched in this process, then sends the session',
    () async {
      await make();
      rig.host
        ..fetched = false
        ..fresh = false;
      rig.engine.start();
      expect(rig.engine.state, ExperienceState.pending);
      rig.engine.newVisit('/product/42', 'initial', null, rig.m, rig.w);
      // The allowlist is unknown until the config arrives: properties are
      // dropped (fail closed), the event is kept.
      rig.engine.track('viewed', {'plan': 'pro'}, rig.m, rig.w);
      await rig.flush();
      expect(
        rig.transport.batches,
        isEmpty,
        reason: 'nothing leaves before config',
      );

      rig.host.fetched = true;
      rig.engine.evaluate();
      await rig.flush();
      expect(rig.engine.state, ExperienceState.active);
      final b = rig.transport.decoded.single;
      expect(b['schema'], 1);
      expect(b['platform'], 'flutter');
      expect(b['sentAt'], rig.w);
      final session = b['session']! as Map;
      expect(session['consent'], {
        'analytics': 'granted',
        'recording': 'granted',
      });
      expect(session['monitoringSid'], rig.host.sid);
      expect((session['sampling']! as Map)['analytics'], {
        'rate': 1,
        'reason': 'sampled_in',
      });
      expect(rig.transport.types, ['session.start', 'screen.view', 'custom']);
      final view = rig.transport.events[1];
      expect(view['screenKey'], '/product/:id');
      expect((view['props']! as Map)['source'], 'initial');
      expect(view['layoutRev'], ':ltr:portrait:<480');
      final custom = rig.transport.events[2];
      expect(custom['props'], {'name': 'viewed'});
      expect([for (final e in rig.transport.events) e['seq']], [0, 1, 2]);
      exportFixture(
        'batch-01-session-start.json',
        rig.transport.batches.single,
      );
    },
  );

  group('consent', () {
    test(
      'withdrawing analytics deletes queued batches and in-flight results',
      () async {
        await make();
        rig.engine.start();
        rig.engine.newVisit('/cart', 'initial', null, rig.m, rig.w);
        rig.transport.script.add((_) => const EaRetry('offline'));
        await rig.flush();
        expect(rig.files('batches'), isNotEmpty, reason: 'kept for retry');

        rig.engine.track('later', null, rig.m, rig.w);
        rig.analytics = false;
        rig.engine.onAnalyticsConsentWithdrawn();
        await rig.store.settle();
        expect(rig.engine.state, ExperienceState.consentRequired);
        expect(rig.files('batches'), isEmpty);
        expect(rig.engine.session, isNull);
        expect(rig.engine.store.get(ExperienceEngine.sessionKey), isNull);
        // A retry timer that fires now does nothing.
        rig.timers.runAll();
        await rig.flush();
        expect(rig.transport.batches, hasLength(1));
      },
    );

    test('a result arriving after withdrawal is ignored', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/cart', 'initial', null, rig.m, rig.w);
      final gate = rig.transport.gate = Completer<void>();
      final f = rig.engine.flushNow();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      rig.analytics = false;
      rig.engine.onAnalyticsConsentWithdrawn();
      gate.complete();
      await f;
      await rig.store.settle();
      expect(rig.engine.stats.sent, 0);
      expect(rig.files('batches'), isEmpty);
    });

    test('withdrawing recording drops chunks; analytics continue', () async {
      await make(withRecorder: true);
      rig.engine.start();
      rig.engine.newVisit('/checkout', 'initial', null, rig.m, rig.w);
      expect(rig.engine.session!.recState, RecordingState.recording);
      expect(await recorder!.emit(2), isTrue);
      await rig.store.settle();
      expect(rig.files('chunks'), hasLength(1));

      rig.recording = false;
      rig.engine.onRecordingConsentWithdrawn();
      await rig.store.settle();
      expect(rig.files('chunks'), isEmpty);
      expect(recorder!.running, isFalse);
      expect(rig.engine.state, ExperienceState.active);
      rig.engine.track('still_counted', null, rig.m, rig.w);
      await rig.flush();
      final last = rig.transport.decoded.last;
      final s = last['session']! as Map;
      expect((s['consent']! as Map)['recording'], 'denied');
      expect(
        ((s['sampling']! as Map)['recording'] as Map)['state'],
        'consent_denied',
      );
      expect(rig.transport.chunks, isEmpty);
      expect(rig.transport.types, contains('custom'));
    });

    test('collection switched off purges like a withdrawal', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add((_) => const EaRetry('offline'));
      await rig.flush();
      expect(rig.files('batches'), isNotEmpty);
      rig.host.collectingV = false;
      rig.engine.onCollectionDisabled();
      await rig.store.settle();
      expect(rig.engine.state, ExperienceState.collectionDisabled);
      expect(rig.files('batches'), isEmpty);
    });
  });

  group('kill switch', () {
    Future<void> queueOne() async {
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add((_) => const EaRetry('offline'));
      await rig.flush();
      expect(rig.files('batches'), isNotEmpty);
    }

    test('project experience.enabled=false stops and deletes', () async {
      await make();
      await queueOne();
      rig.host.block = backendConfig(killed: true);
      rig.engine.evaluate();
      await rig.store.settle();
      expect(rig.engine.state, ExperienceState.disabled);
      expect(rig.files('batches'), isEmpty);
    });

    test('global capture kill switch stops and deletes', () async {
      await make();
      await queueOne();
      rig.host.enabled = false;
      rig.engine.evaluate();
      await rig.store.settle();
      expect(rig.engine.state, ExperienceState.disabled);
      expect(rig.files('batches'), isEmpty);
    });

    test('403 capture_disabled stops, deletes and refreshes config', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add(
        (_) => const EaDisabled('experience_kill_switch'),
      );
      await rig.flush();
      expect(rig.engine.state, ExperienceState.disabled);
      expect(rig.files('batches'), isEmpty);
      expect(rig.host.refreshes, 1);
      rig.engine.evaluate();
      expect(
        rig.engine.state,
        ExperienceState.disabled,
        reason: 'refusal holds for the process',
      );
    });

    test('404 (backend without the feature) keeps the queue', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add((_) => const EaUnsupported());
      await rig.flush();
      expect(rig.engine.state, ExperienceState.unsupported);
      expect(rig.files('batches'), hasLength(1));
    });

    test('classification of HTTP answers', () {
      expect(EaSendResult.classify(200, {}, null), isA<EaOk>());
      expect(
        EaSendResult.classify(403, {'code': 'capture_disabled'}, null),
        isA<EaDisabled>(),
      );
      expect(EaSendResult.classify(404, null, null), isA<EaUnsupported>());
      expect(
        EaSendResult.classify(429, null, const Duration(seconds: 9)),
        isA<EaRetry>(),
      );
      expect(EaSendResult.classify(503, null, null), isA<EaRetry>());
      expect(
        EaSendResult.classify(409, {'reason': 'session_unknown'}, null),
        isA<EaRetry>(),
      );
      expect(
        EaSendResult.classify(400, {'code': 'bad_request'}, null),
        isA<EaRejected>(),
      );
      expect(
        EaSendResult.classify(413, {'code': 'payload_too_large'}, null),
        isA<EaRejected>(),
      );
    });
  });

  test(
    'backoff with jitter honours Retry-After; final 4xx is not retried',
    () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.transport.script.add((_) => const EaRetry('x'));
      await rig.flush();
      final first = rig.engine.backoffMs(QueueKind.batch);
      expect(first, inInclusiveRange(1600, 2400));
      final sends = rig.transport.batches.length;
      await rig.flush();
      expect(
        rig.transport.batches,
        hasLength(sends),
        reason: 'inside the backoff',
      );
      rig.clock.advance(first + 1);
      rig.transport.script.add(
        (_) => const EaRetry('x', retryAfter: Duration(seconds: 30)),
      );
      rig.timers.runAll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await rig.store.settle();
      expect(rig.transport.batches, hasLength(sends + 1));
      expect(rig.engine.backoffMs(QueueKind.batch), 30000);
      rig.clock.advance(30001);
      rig.transport.script
        ..clear()
        ..add((_) => const EaRejected('bad_request'));
      await rig.flush();
      expect(
        rig.files('batches'),
        isEmpty,
        reason: 'rejected is final; the rest was sent',
      );
      expect(rig.engine.stats.rejected, 1);
    },
  );

  test('queue bounds evict the oldest and report the loss', () async {
    await make(options: const ExperienceOptions(queueMaxBatches: 2));
    rig.engine.start();
    rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
    for (var i = 0; i < 4; i++) {
      rig.transport.script.add((_) => const EaRetry('offline'));
      rig.engine.track('e$i', null, rig.m, rig.w);
      await rig.flush();
      rig.clock.advance(rig.engine.backoffMs(QueueKind.batch) + 1);
    }
    expect(rig.files('batches').length, lessThanOrEqualTo(2));
    await rig.flush();
    final dropped = rig.transport.decoded
        .map((b) => b['dropped'] as int? ?? 0)
        .fold(0, (a, b) => a + b);
    expect(dropped, greaterThan(0));
  });

  group('identity', () {
    test(
      'forward only; account switch isolates sessions and device ids',
      () async {
        await make();
        rig.engine.start();
        rig.engine.newVisit('/login', 'initial', null, rig.m, rig.w);
        rig.engine.track('before_login', null, rig.m, rig.w);
        final anon1 = rig.engine.session!.anonymousId;
        final s1 = rig.engine.session!.id;
        rig.engine.identify('user-alice', rig.m, rig.w);
        rig.engine.track('as_alice', null, rig.m, rig.w);
        await rig.flush();
        // Events before identify are in a batch without userId.
        final before = rig.transport.decoded
            .where(
              (b) => (b['events']! as List).any(
                (e) =>
                    (e as Map)['type'] == 'custom' &&
                    (e['props'] as Map)['name'] == 'before_login',
              ),
            )
            .single;
        expect((before['session']! as Map).containsKey('userId'), isFalse);
        final after = rig.transport.decoded.last;
        expect((after['session']! as Map)['userId'], 'user-alice');

        rig.engine.identify('user-bob', rig.m, rig.w);
        rig.engine.track('as_bob', null, rig.m, rig.w);
        await rig.flush();
        final s2 = rig.engine.session!;
        expect(s2.id, isNot(s1));
        expect(
          s2.anonymousId,
          isNot(anon1),
          reason: 'new device id per account',
        );
        for (final b in rig.transport.decoded) {
          final s = b['session']! as Map;
          final names = [
            for (final e in b['events']! as List)
              if ((e as Map)['type'] == 'custom') (e['props'] as Map)['name'],
          ];
          if (s['id'] == s1) {
            expect(s['userId'], isNot('user-bob'));
            expect(names, isNot(contains('as_bob')));
          } else {
            expect(s['anonymousId'], isNot(anon1));
            expect(s['userId'], anyOf(isNull, 'user-bob'));
            expect(names, isNot(contains('as_alice')));
          }
        }
        final ends = rig.transport.events.where(
          (e) => e['type'] == 'session.end',
        );
        expect(
          [for (final e in ends) (e['props'] as Map)['reason']],
          ['reset'],
        );
        exportFixture('batch-02-identity.json', rig.transport.batches.last);
      },
    );

    test('reset rotates the device id and ends the session', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      final anon = rig.engine.session!.anonymousId;
      rig.engine.identify('u1', rig.m, rig.w);
      rig.engine.reset(rig.m, rig.w);
      expect(rig.engine.session!.anonymousId, isNot(anon));
      await rig.flush();
      expect(
        rig.transport.types,
        containsAll(['identity.reset', 'session.end']),
      );
      expect(
        (rig.transport.decoded.last['session']! as Map).containsKey('userId'),
        isFalse,
      );
    });

    test('no user id is sent while the project has identity off', () async {
      await make();
      rig.host.block = configWith(
        (c) => (c['identity']! as Map)['enabled'] = false,
      );
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.engine.identify('user-alice', rig.m, rig.w);
      rig.engine.track('x', null, rig.m, rig.w);
      await rig.flush();
      for (final b in rig.transport.batches) {
        expect(utf8.decode(b), isNot(contains('user-alice')));
      }
    });

    test('the raw user id is never persisted in the session state', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      rig.engine.identify('user-alice@example.com', rig.m, rig.w);
      await rig.store.settle();
      final state = File(
        '${rig.dir.path}/experience/state.json',
      ).readAsStringSync();
      expect(state, isNot(contains('alice')));
    });
  });

  group('sessions', () {
    test('a return within the background timeout keeps the session', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/checkout/payment', 'initial', null, rig.m, rig.w);
      final id = rig.engine.session!.id;
      rig.engine.onBackground(rig.m, rig.w);
      rig.clock.advance(25000); // external payment app
      rig.engine.onForeground(rig.m, rig.w);
      expect(rig.engine.session!.id, id);
      rig.engine.onBackground(rig.m, rig.w);
      rig.clock.advance(31000);
      rig.engine.onForeground(rig.m, rig.w);
      expect(rig.engine.session!.id, isNot(id));
      expect(rig.engine.session!.continuationOf, id);
      await rig.flush();
      final ends = rig.transport.events.where(
        (e) => e['type'] == 'session.end',
      );
      expect(
        [for (final e in ends) (e['props'] as Map)['reason']],
        ['background'],
      );
      expect(
        rig.engine.screen!.key,
        '/checkout/payment',
        reason: 'the new session starts on the same screen',
      );
    });

    test(
      'a restarted process resumes the session without duplicate seq',
      () async {
        await make();
        rig.engine.start();
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        rig.engine.track('one', null, rig.m, rig.w);
        rig.engine.onBackground(rig.m, rig.w);
        await rig.flush();
        final id = rig.engine.session!.id;
        final seqs = [for (final e in rig.transport.events) e['seq']! as int];
        await rig.restart();
        rig.clock.advance(5000);
        rig.engine.start();
        expect(rig.engine.session!.id, id);
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        rig.engine.track('two', null, rig.m, rig.w);
        await rig.flush();
        final all = [for (final e in rig.transport.events) e['seq']! as int];
        expect(all.toSet(), hasLength(all.length), reason: 'no duplicate seq');
        expect(all.length, greaterThan(seqs.length));
      },
    );

    test('a session left open by a killed process is closed', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      final id = rig.engine.session!.id;
      await rig.restart();
      rig.clock.advance(60000);
      rig.engine.start();
      expect(rig.engine.session!.id, isNot(id));
      await rig.flush();
      final end = rig.transport.decoded.firstWhere(
        (b) =>
            (b['session']! as Map)['id'] == id &&
            (b['events']! as List).any(
              (e) => (e as Map)['type'] == 'session.end',
            ),
      );
      expect(end, isNotNull);
    });

    test(
      'a sampled-out session sends nothing; the rate is the denominator',
      () async {
        await make(seed: 3);
        rig.host.block = configWith(
          (c) => (c['analytics']! as Map)['sampleRate'] = 0.0001,
        );
        rig.engine.start();
        expect(rig.engine.state, ExperienceState.sampledOut);
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        rig.engine.track('x', null, rig.m, rig.w);
        await rig.flush();
        expect(rig.transport.batches, isEmpty);
      },
    );
  });

  group('screens and interactions', () {
    test('route names are normalized; overrides start a visit', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit(
        '/orders/9f8e7d6c5b4a39281706f5e4d3c2b1a0?token=abc',
        'initial',
        null,
        rig.m,
        rig.w,
      );
      rig.engine.setScreenName('checkout/payment', rig.m, rig.w);
      rig.engine.newVisit(
        '/checkout/payment',
        'navigation',
        'pop',
        rig.m,
        rig.w,
      );
      await rig.flush();
      final views = rig.transport.events
          .where((e) => e['type'] == 'screen.view')
          .toList();
      expect(
        [for (final v in views) v['screenKey']],
        ['/orders/:id', 'checkout/payment', '/checkout/payment'],
      );
      expect((views[1]['props']! as Map)['source'], 'override');
      final navs = rig.transport.events.where((e) => e['type'] == 'nav.change');
      expect(
        [for (final n in navs) (n['props'] as Map)['kind']],
        ['push', 'pop'],
      );
      final leaves = rig.transport.events.where(
        (e) => e['type'] == 'screen.leave',
      );
      expect(leaves, hasLength(2));
      expect(rig.transport.batches.join(), isNot(contains('token')));
    });

    test('a tap that navigates gets a ui.response', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit('/cart', 'initial', null, rig.m, rig.w);
      rig.engine.interaction(
        'ui.tap',
        const EaTarget(
          {'key': 'key:checkout', 'tag': 'ElevatedButton', 'role': 'button'},
          0.5,
          0.9,
        ),
        null,
        rig.m,
        rig.w,
      );
      rig.clock.advance(300);
      rig.engine.newVisit('/checkout', 'navigation', 'push', rig.m, rig.w);
      rig.engine.swipe(0.5, 0.5, 'left', 0.6, rig.m, rig.w);
      rig.engine.scroll(
        0.7,
        {'w': 390, 'h': 844, 'scrollY': 400, 'docH': 2000},
        rig.m,
        rig.w,
      );
      rig.engine.interaction(
        'ui.long_press',
        const EaTarget(
          {'key': 'type:ListTile#0123456789', 'tag': 'ListTile'},
          0.2,
          0.3,
        ),
        {'durationMs': 650},
        rig.m,
        rig.w,
      );
      rig.engine.freeze(900, 'jank', rig.m, rig.w);
      rig.engine.error(
        errorEventId: '0123456789abcdef0123456789abcdef',
        traceId: '4bf92f3577b34da6a3ce929d0e0e4736',
        capsuleId: 'cap_123',
        handled: false,
        kind: 'flutter_error',
        mono: rig.m,
        wall: rig.w,
      );
      rig.engine.outcome(
        'checkout',
        OutcomeStatus.success,
        {'amount': 12.5, 'currency': 'EUR'},
        rig.m,
        rig.w,
      );
      await rig.flush();
      final resp = rig.transport.events.singleWhere(
        (e) => e['type'] == 'ui.response',
      );
      expect(resp['props'], {
        'forSeq': 2,
        'kind': 'navigation',
        'afterMs': 300,
      });
      final err = rig.transport.events.singleWhere((e) => e['type'] == 'error');
      expect(err['errorEventId'], '01234567-89ab-cdef-0123-456789abcdef');
      expect(err['traceId'], '4bf92f3577b34da6a3ce929d0e0e4736');
      expect(err['capsuleId'], 'cap_123');
      final outcome = rig.transport.events.singleWhere(
        (e) => e['type'] == 'outcome',
      );
      expect(outcome['props'], {
        'amount': 12.5,
        'currency': 'EUR',
        'name': 'checkout',
        'status': 'success',
      });
      exportFixture('batch-03-interactions.json', rig.transport.batches.last);
    });

    test('ui events without a screen are not sent (validator rule)', () async {
      await make();
      rig.engine.start();
      rig.engine.interaction(
        'ui.tap',
        const EaTarget({'key': 'k'}, 0.1, 0.1),
        null,
        rig.m,
        rig.w,
      );
      await rig.flush();
      expect(rig.transport.types, isNot(contains('ui.tap')));
    });
  });

  group('privacy', () {
    test('canaries never reach a payload', () async {
      await make();
      rig.engine.start();
      rig.engine.newVisit(
        '/login?otp=482913&password=hunter2-Pa55word!',
        'initial',
        null,
        rig.m,
        rig.w,
      );
      rig.engine.setScreenName('CANARY-SECRET-7f3a', rig.m, rig.w);
      rig.engine.track(
        'payment',
        {
          'plan': 'card 4111 1111 1111 1111',
          'step': 'token=CANARY-SECRET-7f3a',
          'password': 'hunter2-Pa55word!',
          'otp': '482913',
          'note': 'CANARY-SECRET-7f3a',
        },
        rig.m,
        rig.w,
      );
      rig.engine.outcome(
        'checkout',
        OutcomeStatus.failure,
        {
          'coupon_applied': 'api_key=CANARY-SECRET-7f3a',
          'pin': '482913',
          'secret': 'CANARY-SECRET-7f3a',
        },
        rig.m,
        rig.w,
      );
      await rig.flush();
      expect(rig.transport.batches, isNotEmpty);
      for (final b in rig.transport.batches) {
        expectNoCanary(b);
      }
      final custom = rig.transport.events.singleWhere(
        (e) => e['type'] == 'custom',
      );
      final props = custom['props']! as Map;
      expect(props.containsKey('password'), isFalse);
      expect(props.containsKey('otp'), isFalse);
      expect(props.containsKey('note'), isFalse, reason: 'not allowlisted');
      exportFixture('batch-04-canaries.json', rig.transport.batches.last);
    });

    test('override names that are secrets are redacted', () {
      // A secret-named token (`SECRET-7f3a`, backend free-text rule).
      expect(EaNormalize.screenKey('CANARY-SECRET-7f3a'), ':redacted');
      expect(
        EaNormalize.screenKey('/reset/4111111111111111'),
        '/reset/:redacted',
      );
    });
  });

  group('recording', () {
    test('chunks upload only after a batch said the session records', () async {
      await make(withRecorder: true);
      rig.engine.start();
      rig.engine.newVisit('/checkout', 'initial', null, rig.m, rig.w);
      expect(recorder!.live, isTrue);
      await recorder!.emit(3);
      await rig.store.settle();
      expect(
        rig.transport.chunks,
        isEmpty,
        reason: 'no batch acknowledged yet',
      );
      await rig.flush();
      expect(rig.transport.batches, isNotEmpty);
      expect(rig.transport.chunks, hasLength(1));
      final chunk =
          jsonDecode(utf8.decode(gzip.decode(rig.transport.chunks.single)))
              as Map;
      expect(chunk['kind'], 'mobile.frames');
      expect(chunk['sessionId'], rig.engine.session!.id);
      final data = chunk['data'] as Map;
      expect(
        EaNormalize.sha256Hex(utf8.encode(jsonEncode(data))),
        chunk['sha256'],
      );
      for (final f in data['frames'] as List) {
        expect((f as Map)['masked'], isTrue);
        final jpeg = base64Decode(f['base64'] as String);
        expect(jpeg.sublist(0, 2), [0xff, 0xd8]);
        expect(jpeg.length, lessThanOrEqualTo(Ea.maxFrameBytes));
      }
      exportFixture('batch-05-recording.json', rig.transport.batches.first);
      exportFixture(
        'chunk-01-frames.json',
        gzip.decode(rig.transport.chunks.single),
      );
    });

    test(
      'the server stop directive ends the recording and drops chunks',
      () async {
        await make(withRecorder: true);
        rig.engine.start();
        rig.engine.newVisit('/checkout', 'initial', null, rig.m, rig.w);
        await rig.flush();
        rig.transport.recordingDirective = 'stop';
        await recorder!.emit(1);
        await rig.flush();
        expect(recorder!.running, isFalse);
        expect(rig.files('chunks'), isEmpty);
        rig.engine.track('after', null, rig.m, rig.w);
        await rig.flush();
        final s = rig.transport.decoded.last['session']! as Map;
        expect(
          ((s['sampling']! as Map)['recording'] as Map)['state'],
          anyOf('partial', 'not_sampled'),
        );
      },
    );

    test('recording is sampled independently of analytics', () async {
      await make(withRecorder: true, seed: 11);
      rig.host.block = configWith(
        (c) => (c['recording']! as Map)['sampleRate'] = 0.0,
      );
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      expect(rig.engine.state, ExperienceState.active);
      expect(rig.engine.session!.recState, RecordingState.notSampled);
      expect(recorder, isNull);
      await rig.flush();
      final s = rig.transport.decoded.first['session']! as Map;
      expect((s['sampling']! as Map)['recording'], {
        'state': 'not_sampled',
        'rate': 0,
        'reason': 'random',
      });
    });

    test('app recording off: disabled on the wire, no recorder', () async {
      await make(withRecorder: true, options: const ExperienceOptions());
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      expect(rig.engine.session!.recState, RecordingState.disabled);
    });

    test('Wi-Fi only holds chunks on a metered or unknown network', () async {
      await make(
        withRecorder: true,
        options: const ExperienceOptions(
          recordingEnabled: true,
          recordingWifiOnly: true,
        ),
      );
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      await recorder!.emit(1);
      await rig.flush();
      expect(rig.transport.chunks, isEmpty);
      rig.host.unmeteredV = true;
      await rig.flush();
      expect(rig.transport.chunks, hasLength(1));
    });

    test(
      'a reject-worthy chunk is refused by the shape rules (negatives)',
      () async {
        // Negative fixtures for the backend validator.
        exportFixture(
          'reject-chunk-unmasked.json',
          utf8.encode(
            jsonEncode({
              'schema': 1,
              'sessionId': '3b241101-e2bb-4255-8caf-4136c566a962',
              'chunkIndex': 0,
              'kind': 'mobile.frames',
              'tStart': 0,
              'tEnd': 0,
              'sha256': '0' * 64,
              'data': {
                'frames': [
                  {
                    't': 0,
                    'w': 1,
                    'h': 1,
                    'format': 'jpeg',
                    'quality': 60,
                    'base64': '/9j/4A==',
                    'masked': false,
                  },
                ],
              },
            }),
          ),
        );
        await make();
        rig.engine.start();
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        await rig.flush();
        final b = rig.transport.decoded.first;
        final bad = jsonDecode(jsonEncode(b)) as Map<String, Object?>;
        bad['platform'] = 'windows';
        exportFixture(
          'reject-batch-platform.json',
          utf8.encode(jsonEncode(bad)),
        );
        final noEl = jsonDecode(jsonEncode(b)) as Map<String, Object?>;
        noEl['events'] = [
          {
            'eventId': '7d0b6a2e-58a3-4c1e-9e43-2a1f0b6c9d11',
            'seq': 9,
            'type': 'ui.tap',
            't': 1,
            'ts': rig.w,
            'screenKey': '/a',
            'screenVisitId': '7d0b6a2e-58a3-4c1e-9e43-2a1f0b6c9d12',
            'pos': {'x': 0.5, 'y': 0.5},
          },
        ];
        exportFixture(
          'reject-batch-tap-without-element.json',
          utf8.encode(jsonEncode(noEl)),
        );
      },
    );
  });

  test('clearLocalData keeps consent; rotates device id and session', () async {
    await make();
    rig.engine.start();
    rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
    final anon = rig.engine.session!.anonymousId;
    await rig.engine.onLocalDataCleared();
    expect(rig.engine.state, ExperienceState.active);
    expect(rig.engine.session!.anonymousId, isNot(anon));
  });

  test('stop() deletes queued data', () async {
    await make();
    rig.engine.start();
    rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
    rig.transport.script.add((_) => const EaRetry('offline'));
    await rig.flush();
    expect(rig.files('batches'), isNotEmpty);
    await rig.engine.stop();
    expect(rig.files('batches'), isEmpty);
    expect(rig.engine.state, ExperienceState.off);
  });
}
