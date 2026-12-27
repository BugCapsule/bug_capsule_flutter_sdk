// EA-22l (D68 c): the UI isolate only captures; values are scrubbed in a
// background isolate (native) or idle-time slices (web) within 250 ms per
// event, fail closed and counted; raw values stay in memory until scrubbed;
// events keep their order. Synthetic data only.
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/engine.dart' show EaTarget;
import 'package:bug_capsule/src/experience/inspector.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/options.dart';
import 'package:bug_capsule/src/experience/scrub_worker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';

String cut(String s, int n) => (s * (n ~/ s.length + 2)).substring(0, n);

/// D68 c benign shapes: 256 units of mixed Latin/Arabic/emoji/CJK and
/// EA-33b's ok85, kv256, digits256, mixed256 (and the rest of its set).
final benign = <String, String>{
  'mixed4script256': cut(
    'Order #A-20931 for Mona (القاهرة) — 3× 🍕 + 2× 🥤, deliver to Building '
    '12, floor 4; note: ring twice, ありがとう、顾客选择了专业年度计划. ',
    256,
  ),
  'mixed256': cut(
    'Order #A-20931 for Mona (القاهرة) — 3× 🍕 + 2× 🥤, deliver to Building '
    '12, floor 4; note: ring twice, ありがとう. ',
    256,
  ),
  'mixed250': cut(
    'Order #A-20931 for Mona (القاهرة) — 3× 🍕 + 2× 🥤, deliver to Building '
    '12, floor 4; note: ring twice, ありがとう. ',
    250,
  ),
  'ok85': 'ok ' * 85,
  'kv256': cut(
    'plan=pro; seats=2; region=eu-west; tier=gold; ref=campaign_spring_2026; ',
    256,
  ),
  'digits256': cut('Order 2026-12-22 total 1234.50 items 7 ref 98765 ', 256),
  'sentence256': cut(
    'Customer chose the Pro annual plan with 2 seats; coupon SPRING applied '
    'at step 3 of 4 (payment), total 49.99 USD. ',
    256,
  ),
  'arabic256': cut(
    'اختار العميل الخطة السنوية الاحترافية مع مقعدين؛ تم تطبيق القسيمة في '
    'الخطوة ٣ من ٤ (الدفع)، الإجمالي ٤٩٫٩٩ دولار. ',
    256,
  ),
  'cjk256': cut('顾客选择了专业年度计划，两个席位，第三步优惠券已应用。', 256),
  'emoji256': cut('great 👍🏽 fast 🚀 love it ❤️ ', 256),
  'url256': cut(
    'https://shop.example.com/catalog/shoes/running?color=blue&size=42&page=3 ',
    256,
  ),
  'json256': cut(
    '{"plan":"pro","seats":2,"coupon":"SPRING","step":3,"items":[{"sku":"A-1"}]} ',
    256,
  ),
};

final allow47 = [for (var i = 0; i < 47; i++) 'p$i'];

Map<String, Object?> props50(String v) => {
  for (final k in allow47) k: v,
  'value': v,
  'currency': v,
  'step': v,
};

Future<Rig> rigWith(EaScrubber Function(Rig r)? scrubber) async {
  final host = FakeHost()
    ..block = configWith((c) {
      c['propertyAllowlist'] = [...allow47, 'plan', 'note'];
      c['capture'] = {'elementText': true};
      (c['analytics']! as Map<String, Object?>)['maxEventsPerSession'] = 100000;
    });
  final r = await Rig.create(host: host);
  if (scrubber != null) r.engine.scrubber = scrubber(r);
  r.engine.start();
  await r.flush();
  return r;
}

/// A worker whose jobs wait for [open] (to look at state while they wait).
class GatedScrubber implements EaScrubber {
  GatedScrubber(this.inner);
  final EaScrubber inner;
  final gate = Completer<void>();
  void open() => gate.complete();
  @override
  Future<Object?> run(EaScrubJob job) async {
    await gate.future;
    return inner.run(job);
  }

  @override
  Future<void> close() => inner.close();
}

class SilentScrubber implements EaScrubber {
  @override
  Future<Object?> run(EaScrubJob job) => Completer<Object?>().future;
  @override
  Future<void> close() async {}
}

class FailingScrubber implements EaScrubber {
  @override
  Future<Object?> run(EaScrubJob job) => Future.error(StateError('down'));
  @override
  Future<void> close() async {}
}

EaRawTarget rawTarget({String key = 'pay_btn', String? label}) => EaRawTarget(
  keys: [EaRawTarget.keyOf('key', key)],
  type: 'ElevatedButton',
  path: const [('ElevatedButton', 0, 1), ('Column', 1, 2)],
  tagType: 'ElevatedButton',
  role: 'button',
  label: label,
  box: const {'x': 0.1, 'y': 0.2, 'w': 0.5, 'h': 0.1},
  interactive: true,
  x: 0.3,
  y: 0.25,
  relX: 0.4,
  relY: 0.5,
);

/// The same calls on any rig.
void script(Rig r) {
  r.engine.setScreenName('checkout/payment', r.m, r.w);
  r.clock.m += 10;
  r.engine.track(
    'qa_mix',
    {
      'plan': 'pro password=qyHidden1 and 4111 1111 1111 1111',
      'note': 'ok',
      'p0': benign['mixed256'],
      'p1': 'x' * 2000,
      'p2': 12,
      'p3': true,
      'p4': [1, 2],
      'notallowed': 'qyNotAllowed',
    },
    r.m,
    r.w,
  );
  r.clock.m += 10;
  r.engine.interactionCaptured(
    'ui.tap',
    rawTarget(label: 'Pay now'),
    null,
    r.m,
    r.w,
  );
  r.engine.interactionCaptured(
    'ui.tap',
    rawTarget(key: 'id ${'x' * 80}', label: 'card 4111 1111 1111 1111'),
    null,
    r.m,
    r.w,
  );
  r.engine.swipe(0.5, 0.5, 'left', 0.4, r.m, r.w);
  r.engine.newVisit(
    '/orders/9f8e7d6c5b4a?token=qyHidden2',
    'navigation',
    'push',
    r.m,
    r.w,
  );
  r.engine.outcome(
    'checkout',
    OutcomeStatus.success,
    {'value': 49.99},
    r.m,
    r.w,
  );
  r.engine.setScreenName('\u00ad' * 1022, r.m, r.w);
  r.engine.setScreenName('x:${'\u00ad' * 1020}', r.m, r.w);
}

List<String> projection(Rig r) => [
  for (final e in r.transport.events)
    jsonEncode({
      'type': e['type'],
      'seq': e['seq'],
      'screenKey': e['screenKey'],
      'props': e['props'],
      'element': e['element'],
    }),
];

void main() {
  test('isolate, sliced and inline scrubs send the same events', () async {
    final inline = await rigWith(null);
    // The inline path's 16 ms budget (D66) would drop properties on a loaded
    // host; equality is about the scrub, so it is lifted here.
    inline.engine.scrubBudgetMicros = 1 << 40;
    final iso = await rigWith((r) => EaIsolateScrubber(() => r.host.redactor));
    final sliced = await rigWith(
      (r) => EaSlicedScrubber(() => r.host.redactor),
    );
    try {
      for (final r in [inline, iso, sliced]) {
        script(r);
        await r.flush();
      }
      final want = projection(inline);
      expect(want.length, greaterThan(8));
      expect(projection(iso), want);
      expect(projection(sliced), want);
      final wire = [
        for (final b in iso.transport.batches) utf8.decode(b),
      ].join();
      for (final c in ['qyHidden1', 'qyHidden2', 'qyNotAllowed', '4111']) {
        expect(wire, isNot(contains(c)));
      }
      expect(iso.engine.stats.propsDroppedBudget, 0);
      expect(iso.engine.stats.eventsDroppedBudget, 0);
    } finally {
      for (final r in [inline, iso, sliced]) {
        await r.engine.scrubber?.close();
        await r.close();
      }
    }
  });

  test('D68 c benign gate: 50 props × 256 units, 0 drops over 5 runs; '
      'UI-isolate time per call', () async {
    final rows = <String>[];
    for (var run = 0; run < 5; run++) {
      final r = await rigWith((r) => EaIsolateScrubber(() => r.host.redactor));
      try {
        r.engine.setScreenName('checkout', r.m, r.w);
        final ui = <double>[];
        for (final e in benign.entries) {
          for (var k = 0; k < 4; k++) {
            r.clock.m += 20;
            final sw = Stopwatch()..start();
            r.engine.track('qa_benign', props50(e.value), r.m, r.w);
            ui.add(sw.elapsedMicroseconds / 1000);
          }
        }
        await r.engine.whenScrubbed();
        expect(
          r.engine.stats.propsDroppedBudget,
          0,
          reason: 'run $run: ${r.host.logs.where((l) => l.contains('budget'))}',
        );
        expect(r.engine.stats.eventsDroppedBudget, 0);
        ui.sort();
        rows.add(
          'run $run: ${ui.length} track calls, UI-isolate median '
          '${ui[ui.length ~/ 2].toStringAsFixed(3)} ms, max '
          '${ui.last.toStringAsFixed(3)} ms, budget drops 0',
        );
      } finally {
        await r.engine.scrubber?.close();
        await r.close();
      }
    }
    // Each value as one background job: 50 values within 250 ms.
    final core = Redactor();
    for (final e in benign.entries) {
      var worst = 0.0;
      for (var k = 0; k < 5; k++) {
        final (entries, skipped) = EaCapture.props(
          props50(e.value),
          allow47.toSet(),
        );
        final b = EaBudget(EaBudget.backgroundMicros);
        final (kept, _, dropped) =
            EaPropsJob(
                  entries,
                  allow47.toSet(),
                  skipped,
                ).runNow(core.scrubTextAfterShared, core.isSensitiveKey, b)!
                as (Map<String, Object?>, int, int);
        expect(dropped, 0, reason: e.key);
        expect(kept, hasLength(50), reason: e.key);
        if (b.elapsedMicros / 1000 > worst) worst = b.elapsedMicros / 1000;
      }
      rows.add(
        '${e.key}: background job, 50 props, worst of 5 '
        '${worst.toStringAsFixed(1)} ms of 250',
      );
    }
    // ignore: avoid_print
    print(rows.join('\n'));
  });

  test('UI-isolate time of setScreenName and tap calls stays capture-only '
      'on adversarial values', () async {
    final r = await rigWith((r) => EaIsolateScrubber(() => r.host.redactor));
    try {
      final shy = '\u00ad' * 1022;
      final values = {
        'screen benign': () => r.engine.setScreenName('checkout/pay', r.m, r.w),
        'screen :x+shy1022': () => r.engine.setScreenName(':x$shy', r.m, r.w),
        'screen shy1022+>x': () => r.engine.setScreenName('$shy>x', r.m, r.w),
        'tap benign': () => r.engine.interactionCaptured(
          'ui.tap',
          rawTarget(label: 'Pay'),
          null,
          r.m,
          r.w,
        ),
        'tap :x+shy1022 key+label': () => r.engine.interactionCaptured(
          'ui.tap',
          rawTarget(key: ':x${'\u00ad' * 60}', label: ':x$shy'),
          null,
          r.m,
          r.w,
        ),
        'track :x+shy1022 ×50': () =>
            r.engine.track('qa_adv', props50(':x$shy'), r.m, r.w),
      };
      final out = <String>[];
      for (final e in values.entries) {
        var best = double.infinity;
        for (var k = 0; k < 3; k++) {
          r.clock.m += 20;
          final sw = Stopwatch()..start();
          e.value();
          final ms = sw.elapsedMicroseconds / 1000;
          if (ms < best) best = ms;
        }
        out.add('${e.key}: ${best.toStringAsFixed(3)} ms');
        expect(best, lessThan(4), reason: e.key);
      }
      await r.engine.whenScrubbed();
      // ignore: avoid_print
      print(out.join('\n'));
    } finally {
      await r.engine.scrubber?.close();
      await r.close();
    }
  });

  test('raw values stay in memory until scrubbed; withdrawn consent drops '
      'them', () async {
    late GatedScrubber gated;
    final r = await rigWith(
      (r) => gated = GatedScrubber(EaIsolateScrubber(() => r.host.redactor)),
    );
    r.engine.scrubWait = const Duration(milliseconds: 50);
    r.engine.scrubTimeout = const Duration(seconds: 60);
    try {
      r.engine.newVisit('/home', 'initial', null, r.m, r.w);
      r.engine.track(
        'qa_raw',
        {'plan': 'password=qyRawSecret', 'note': 'qyRawNote'},
        r.m,
        r.w,
      );
      r.engine.onBackground(r.m, r.w);
      expect(r.engine.scrubsPending, 3);
      await r.flush();
      String disk() => [
        for (final k in ['batches', 'chunks'])
          for (final f in r.files(k)) f.readAsBytesSync().toString(),
      ].join();
      String wire() =>
          [for (final b in r.transport.batches) utf8.decode(b)].join();
      // Nothing of the waiting events is persisted or sent.
      expect(wire(), isNot(contains('qyRaw')));
      expect(wire(), isNot(contains('qa_raw')));
      expect(disk(), isNot(contains('qyRaw')));
      gated.open();
      await r.engine.whenScrubbed();
      await r.flush();
      expect(wire(), isNot(contains('qyRawSecret')));
      expect(wire(), contains('password=[REDACTED]'));
      expect(wire(), contains('qyRawNote'));
      // Order: screen.view, custom, then the background lifecycle.
      final types = [for (final e in r.transport.events) e['type']];
      expect(
        types.indexOf('custom'),
        lessThan(types.lastIndexOf('app.lifecycle')),
      );
    } finally {
      await r.engine.scrubber?.close();
      await r.close();
    }

    late GatedScrubber g2;
    final s = await rigWith(
      (r) => g2 = GatedScrubber(EaIsolateScrubber(() => r.host.redactor)),
    );
    s.engine.scrubTimeout = const Duration(seconds: 60);
    try {
      s.engine.track('qa_withdrawn', {'note': 'qyWithdrawn'}, s.m, s.w);
      expect(s.engine.scrubsPending, 1);
      s.engine.onAnalyticsConsentWithdrawn();
      expect(s.engine.scrubsPending, 0);
      g2.open();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await s.flush();
      final wire = [for (final b in s.transport.batches) utf8.decode(b)].join();
      expect(wire, isNot(contains('qyWithdrawn')));
    } finally {
      await s.engine.scrubber?.close();
      await s.close();
    }
  });

  test('events queued behind a pending scrub keep their order', () async {
    late GatedScrubber gated;
    final r = await rigWith(
      (r) => gated = GatedScrubber(EaIsolateScrubber(() => r.host.redactor)),
    );
    r.engine.scrubTimeout = const Duration(seconds: 60);
    try {
      r.engine.newVisit('/home', 'initial', null, r.m, r.w);
      r.clock.m += 5;
      r.engine.track('qa_first', {'note': 'a'}, r.m, r.w);
      r.clock.m += 5;
      r.engine.swipe(0.5, 0.5, 'left', 0.4, r.m, r.w);
      r.clock.m += 5;
      r.engine.freeze(900, 'jank', r.m, r.w);
      r.clock.m += 5;
      r.engine.track('qa_second', {'note': 'b'}, r.m, r.w);
      gated.open();
      await r.flush();
      final seq = [
        for (final e in r.transport.events)
          if (e['type'] != 'session.start')
            e['type'] == 'custom' ? (e['props']! as Map)['name'] : e['type'],
      ];
      expect(seq, [
        'screen.view',
        'qa_first',
        'ui.swipe',
        'freeze',
        'qa_second',
      ]);
      final ts = [for (final e in r.transport.events) e['seq']! as int];
      expect(ts, [for (var i = 0; i < ts.length; i++) ts.first + i]);
    } finally {
      await r.engine.scrubber?.close();
      await r.close();
    }
  });

  test(
    'fail closed: a failing worker or a spent budget drops and counts',
    () async {
      final r = await rigWith((_) => FailingScrubber());
      try {
        r.engine.track(
          'qa_fail',
          {'plan': 'qyFailPlan', 'note': 'n'},
          r.m,
          r.w,
        );
        r.engine.setScreenName('checkout/qyFailScreen', r.m, r.w);
        r.engine.interactionCaptured('ui.tap', rawTarget(), null, r.m, r.w);
        await r.flush();
        expect(r.engine.stats.propsDroppedBudget, 2);
        expect(r.engine.stats.eventsDroppedBudget, 2);
        final wire = [
          for (final b in r.transport.batches) utf8.decode(b),
        ].join();
        expect(wire, isNot(contains('qyFail')));
        expect(wire, contains('qa_fail'));
      } finally {
        await r.close();
      }

      final z = await rigWith(
        (r) => EaIsolateScrubber(() => r.host.redactor, budgetMicros: 0),
      );
      try {
        z.engine.newVisit('/home', 'initial', null, z.m, z.w);
        z.engine.track(
          'qa_zero',
          {'plan': 'qyZeroPlan', 'note': 'n'},
          z.m,
          z.w,
        );
        z.engine.setScreenName('checkout/qyZeroScreen', z.m, z.w);
        await z.flush();
        expect(z.engine.stats.propsDroppedBudget, 2);
        expect(z.engine.stats.eventsDroppedBudget, 2);
        final wire = [
          for (final b in z.transport.batches) utf8.decode(b),
        ].join();
        expect(wire, isNot(contains('qyZero')));
        expect(z.engine.stats.diagnostics, {
          'ea_props_dropped_budget': 2,
          'ea_events_dropped_budget': 2,
        });
      } finally {
        await z.engine.scrubber?.close();
        await z.close();
      }
    },
  );

  test('a worker that never answers fails closed after the timeout and '
      'later events go on', () async {
    final r = await rigWith((_) => SilentScrubber());
    r.engine.scrubTimeout = const Duration(milliseconds: 100);
    try {
      r.engine.newVisit('/home', 'initial', null, r.m, r.w);
      r.engine.track('qa_silent', {'note': 'qySilent'}, r.m, r.w);
      r.engine.freeze(900, 'jank', r.m, r.w);
      await r.flush();
      expect(r.engine.scrubsPending, 0);
      expect(r.engine.stats.propsDroppedBudget, 1);
      expect(r.engine.stats.eventsDroppedBudget, 1);
      final wire = [for (final b in r.transport.batches) utf8.decode(b)].join();
      expect(wire, isNot(contains('qySilent')));
      expect(wire, contains('qa_silent'));
      expect(wire, contains('"freeze"'));
    } finally {
      await r.close();
    }
  });

  test('a stuck scrub isolate is replaced; its events fail closed', () async {
    // An app rule with catastrophic backtracking hangs the isolate.
    final evil = Redactor(patterns: [RegExp(r'(a+)+$')]);
    final r = await rigWith((_) => EaIsolateScrubber(() => evil));
    r.engine.scrubTimeout = const Duration(milliseconds: 300);
    r.engine.scrubWait = const Duration(seconds: 10);
    try {
      r.engine.newVisit('/home', 'initial', null, r.m, r.w);
      r.engine.track('qa_stuck', {'note': '${'a' * 60}!'}, r.m, r.w);
      await r.flush();
      expect(r.engine.stats.propsDroppedBudget, 1);
      await Future<void>.delayed(EaIsolateScrubber.stuckAfter);
      r.engine.track('qa_after', {'note': 'qyAfter'}, r.m, r.w);
      await r.flush();
      final wire = [for (final b in r.transport.batches) utf8.decode(b)].join();
      expect(wire, contains('qyAfter'));
      expect(wire, contains('qa_stuck'));
      expect(r.engine.stats.propsDroppedBudget, 1);
    } finally {
      await r.engine.scrubber?.close();
      await r.close();
    }
  });

  test('a stuck isolate is killed on its own timer, with no new job '
      '(EA-22n)', () async {
    final evil = Redactor(patterns: [RegExp(r'(a+)+\$')]);
    var calls = 0;
    final w = EaIsolateScrubber(
      () => calls++ == 0 ? evil : Redactor(),
      stuckTimeout: const Duration(milliseconds: 300),
    );
    try {
      final (entries, skipped) = EaCapture.props(
        {'note': '${'a' * 60}!'},
        {'note'},
      );
      final sw = Stopwatch()..start();
      Object? error;
      try {
        await w
            .run(EaPropsJob(entries, const {'note'}, skipped))
            .timeout(const Duration(seconds: 20));
      } catch (e) {
        error = e;
      }
      // Failed closed by the watchdog, not by the 20 s guard.
      expect(error, isA<StateError>());
      expect('$error', contains('scrub isolate stuck'));
      expect(sw.elapsed, lessThan(const Duration(seconds: 10)));
      expect(
        sw.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 300)),
      );
      // The next job gets a new isolate.
      final (ok, okSkipped) = EaCapture.props({'note': 'pin=1234'}, {'note'});
      final (kept, _, _) =
          await w.run(EaPropsJob(ok, const {'note'}, okSkipped))
              as (Map<String, Object?>, int, int);
      expect(kept['note'], 'pin=[REDACTED]');
    } finally {
      await w.close();
    }
  });

  test('the watchdog kills the stuck isolate: it exits on its own timer, and '
      'its job fails closed (R-36-F2)', () async {
    // The isolate's own exit message is the signal, not elapsed time: the VM
    // sends it only when the isolate has stopped, and a stuck regex never
    // reaches its next event, so only an immediate kill ends it.
    final evil = Redactor(patterns: [RegExp(r'(a+)+\$')]);
    var calls = 0;
    final spawned = <Isolate>[];
    final exits = ReceivePort();
    final exited = <Object?>[];
    final firstExit = Completer<void>();
    exits.listen((m) {
      exited.add(m);
      if (!firstExit.isCompleted) firstExit.complete();
    });
    const timeout = Duration(milliseconds: 300);
    final w = EaIsolateScrubber(
      () => calls++ == 0 ? evil : Redactor(),
      stuckTimeout: timeout,
      debugOnSpawn: (i) {
        i.addOnExitListener(exits.sendPort, response: spawned.length);
        spawned.add(i);
      },
    );
    try {
      final (entries, skipped) = EaCapture.props(
        {'note': '${'a' * 60}!'},
        {'note'},
      );
      final sw = Stopwatch()..start();
      Object? error;
      try {
        await w.run(EaPropsJob(entries, const {'note'}, skipped));
      } catch (e) {
        error = e;
      }
      // Failed closed: no result, the watchdog's reason.
      expect(error, isA<StateError>());
      expect('$error', contains('scrub isolate stuck'));
      expect(sw.elapsed, greaterThanOrEqualTo(timeout));
      // The stuck isolate itself stops, without close() or another job.
      // (The guard only turns a missing exit into a failure; it never
      // decides a pass.)
      await firstExit.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => fail('the stuck isolate was not killed'),
      );
      expect(spawned, hasLength(1));
      expect(exited, [0]);
      // The next job runs on a new isolate; the old one stays gone.
      final (ok, okSkipped) = EaCapture.props({'note': 'pin=1234'}, {'note'});
      final (kept, _, _) =
          await w.run(EaPropsJob(ok, const {'note'}, okSkipped))
              as (Map<String, Object?>, int, int);
      expect(kept['note'], 'pin=[REDACTED]');
      expect(spawned, hasLength(2));
      expect(identical(spawned[0], spawned[1]), isFalse);
      expect(exited, [0]);
    } finally {
      await w.close();
      exits.close();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test(
    'web slices: one value per idle slot; waiting time is not counted',
    () async {
      var slots = 0;
      final w = EaSlicedScrubber(
        () => Redactor(),
        budgetMicros: 20000,
        between: () async {
          slots++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        },
      );
      final (entries, skipped) = EaCapture.props(
        {for (var i = 0; i < 5; i++) 'p$i': 'value $i password=x'},
        {for (var i = 0; i < 5; i++) 'p$i'},
      );
      final (
        kept,
        _,
        dropped,
      ) = await w.run(
            EaPropsJob(entries, const {'p0', 'p1', 'p2', 'p3', 'p4'}, skipped),
          )
          as (Map<String, Object?>, int, int);
      expect(dropped, 0);
      expect(kept['p0'], 'value 0 password=[REDACTED]');
      expect(slots, 6);
    },
  );

  test('label capture collapses spaces exactly like the regex', () {
    final r = Random(0x68c);
    final atoms = [
      'a', 'é', '😀', ' ', '\t', '\n', '\u00a0', '\u2028', '\ufeff', //
      '\u0085', '\u200b', '\u3000', '\u180e', 'x' * 40,
    ];
    for (var n = 0; n < 3000; n++) {
      final s = [
        for (var i = 0; i < r.nextInt(30); i++) atoms[r.nextInt(atoms.length)],
      ].join();
      final want = s.replaceAll(RegExp(r'\s+'), ' ').trim();
      expect(
        EaCapture.collapsedLabel(s),
        want.length > 1024 ? null : want,
        reason: jsonEncode(s),
      );
    }
    expect(EaCapture.collapsedLabel('x ' * 600), isNull);
  });

  test('capture keeps over-long and unsupported values out of the job', () {
    final (entries, skipped) = EaCapture.props(
      {
        'plan': 'y' * 5000,
        'note': [1],
        'value': 3,
        'other': 'qyOther',
      },
      {'plan', 'note'},
    );
    expect(skipped, 1);
    expect(entries[0].$2, isA<EaOverlong>());
    expect(entries[1].$2, isA<EaUnsupportedValue>());
    expect(entries[2].$2, 3);
    final core = Redactor();
    final job = EaPropsJob(entries, const {'plan', 'note'}, skipped);
    final (kept, dropped, _) =
        job.runNow(
              core.scrubTextAfterShared,
              core.isSensitiveKey,
              EaBudget(EaBudget.backgroundMicros),
            )!
            as (Map<String, Object?>, int, int);
    final (want, wantDropped) = EaNormalize.cleanProps(
      {
        'plan': 'y' * 5000,
        'note': [1],
        'value': 3,
        'other': 'qyOther',
      },
      {'plan', 'note'},
      core.scrubTextAfterShared,
      core.isSensitiveKey,
    );
    expect(kept, want);
    expect(dropped, wantDropped.length);
  });

  testWidgets('tap capture on the UI isolate: no scrub, element as resolve', (
    tester,
  ) async {
    final core = Redactor();
    final shy = '\u00ad' * 1022;
    final rows = <String>[];
    for (final (name, key, text) in [
      ('benign', 'checkout_pay', 'Pay now'),
      ('mixed256', 'checkout_pay', benign['mixed256']!),
      (':x+shy1022', ':x$shy', ':x$shy'),
      ('shy1022+>x', '$shy>x', '$shy>x'),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: ElevatedButton(
                key: ValueKey<String>(key),
                onPressed: () {},
                child: Text(text, maxLines: 1),
              ),
            ),
          ),
        ),
      );
      final pos = tester.getCenter(find.byType(ElevatedButton));
      final hit = EaInspector.hitTest(pos, tester.view.viewId)!;
      var cap = double.infinity;
      var res = double.infinity;
      EaRawTarget? raw;
      EaTarget? resolved;
      for (var k = 0; k < 3; k++) {
        final a = Stopwatch()..start();
        raw = EaInspector.capture(hit, elementText: true);
        cap = min(cap, a.elapsedMicroseconds / 1000);
        final b = Stopwatch()..start();
        resolved = EaInspector.resolve(
          hit,
          elementText: true,
          scrub: core.scrubTextAfterShared,
        );
        res = min(res, b.elapsedMicroseconds / 1000);
      }
      expect(raw!.resolve(core.scrubTextAfterShared), resolved!.element);
      expect(cap, lessThan(4), reason: name);
      rows.add(
        'tap $name: UI capture ${cap.toStringAsFixed(3)} ms '
        '(inline resolve with scrub ${res.toStringAsFixed(3)} ms)',
      );
    }
    // ignore: avoid_print
    print(rows.join('\n'));
  });
}
