// EA-22j: permanent cost gates for the shared privacy rules (v9 spec items 3
// and 5, D62 c/f; QA EA-31b P2-1). Times are the best of 3 runs, in a debug
// (JIT) test build; the bounds are the spec's.
import 'dart:convert';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';

/// Best of [runs] wall-clock times of [f], in milliseconds.
double bestMs(void Function() f, {int runs = 3}) {
  var best = double.infinity;
  for (var i = 0; i < runs; i++) {
    final sw = Stopwatch()..start();
    f();
    sw.stop();
    final ms = sw.elapsedMicroseconds / 1000;
    if (ms < best) best = ms;
  }
  return best;
}

String repeatTo(String unit, int units) {
  final sb = StringBuffer();
  while (sb.length < units) {
    sb.write(unit);
  }
  return sb.toString().substring(0, units);
}

void main() {
  final device = Redactor().scrubTextAfterShared;
  final app = Redactor(
    extraKeys: ['favcolor'],
    patterns: [RegExp('Token [a-z]+')],
  ).scrubTextAfterShared;
  String? prop(String v, String Function(String) scrub) =>
      EaNormalize.cleanProps(
            {'plan': v},
            {'plan'},
            scrub,
            (_) => false,
          ).$1['plan']
          as String?;

  // Every surface the SDK scrubs: the shared rules and the engine paths.
  final surfaces = <String, Object? Function(String)>{
    'prop': EaPrivacy.scrubText,
    'label': EaPrivacy.safeLabel,
    'element': (s) => EaPrivacy.normalizeElementKey(s),
    'screen': (s) => EaPrivacy.normalizeScreenKey('/$s', 'path'),
    'prop sent': (s) => prop(s, device),
    'prop sent app': (s) => prop(s, app),
    'label sent': (s) => EaNormalize.label(s, device),
    'element sent': EaNormalize.elementKey,
    'screen sent': (s) => EaNormalize.screenKey('/$s', device),
  };

  // QA EA-31b P2-1 units (spec item 5).
  const units = [
    '%25', '%25253D', '%2525', '%253D', '%25x', '%', 'pin1234', 'a', '4 ', //
    '1-', '&#61;', '1, ', '٤١', '4111&nbsp;', '=\u200f', 'token=\u200f', 'a/',
    ';/', '1.', 'b-',
  ];

  // EA-22l (D68 b, EA-33b B-3): a name-class run (the non-letters of
  // `[\p{L}\p{N}_.\-\u00ad]`) never backtracks: 1,022 units of it before,
  // after or around every separator form, on every surface, ≤ 10 ms.
  test('D68 b gate: name-class runs × separators × positions × surfaces '
      '≤ 10 ms per value', () {
    final core = Redactor();
    const chars = ['\u00ad', '_', '.', '-'];
    const seps = [
      ':', '=', '>', '\uff1d', '\uff1a', '->', '=>', '&#61;', r'\u003a', //
      ': ', ' = ', '\u00ad:', '=\u00ad',
    ];
    final surfaces = <String, void Function(String)>{
      'prop': (v) => EaNormalize.cleanProps(
        {'plan': v},
        {'plan'},
        core.scrubTextAfterShared,
        core.isSensitiveKey,
      ),
      'label': (v) => EaNormalize.label(v, core.scrubTextAfterShared),
      'elementKey': (v) => EaNormalize.elementKey(EaNormalize.devKey('key', v)),
      'elementKeyRaw': (v) => EaNormalize.elementKey('id/$v'),
      'screenKey': (v) => EaNormalize.screenKey(v, core.scrubTextAfterShared),
      'route': (v) => EaNormalize.screenKey('/$v', core.scrubTextAfterShared),
    };
    for (final f in surfaces.values) {
      f('warm password=x :x');
    }
    var worst = 0.0;
    var where = '';
    var n = 0;
    for (final c in chars) {
      for (final sep in seps) {
        final k = 1022 - sep.length;
        final values = {
          'prefix': '${sep}x${c * (k - 1)}',
          'suffix': '${c * (k - 1)}${sep}x',
          'between': 'x${c * ((k - 1) ~/ 2)}$sep${c * (k - 1 - (k - 1) ~/ 2)}',
          'secret': 'pw$sep${c * (k - 2)}',
        };
        for (final v in values.entries) {
          for (final s in surfaces.entries) {
            final ms = bestMs(() => s.value(v.value));
            n++;
            if (ms > worst) {
              worst = ms;
              where =
                  'U+${c.codeUnitAt(0).toRadixString(16)} '
                  '${jsonEncode(sep)} ${v.key} ${s.key}';
            }
            expect(
              ms,
              lessThanOrEqualTo(10),
              reason:
                  'U+${c.codeUnitAt(0).toRadixString(16)} '
                  '${jsonEncode(sep)} ${v.key} ${s.key}',
            );
          }
        }
      }
    }
    // ignore: avoid_print
    print('D68 b: $n values, worst ${worst.toStringAsFixed(2)} ms ($where)');
  });

  test('D62 f gate: every QA EA-31b unit at 1,024 and 65,536 units costs '
      '≤ 50 ms per value on every surface', () {
    final slow = <String>[];
    var worst = 0.0;
    var worstAt = '';
    for (final u in units) {
      for (final n in [1024, 65536]) {
        final s = repeatTo(u, n);
        for (final MapEntry(key: name, value: f) in surfaces.entries) {
          final ms = bestMs(() => f(s));
          if (ms > worst) {
            worst = ms;
            worstAt = '$name ${Uri.encodeComponent(u)}×$n';
          }
          if (ms > 50) slow.add('$name ${Uri.encodeComponent(u)}×$n $ms ms');
        }
      }
    }
    // ignore: avoid_print
    print('D62 f worst ${worst.toStringAsFixed(1)} ms at $worstAt');
    expect(slow, isEmpty);
  });

  test(
    'D62 f caps: whole value over 1,024 units, keys cut before the scrub',
    () {
      expect(EaPrivacy.scrubText('x' * 1025), '[REDACTED]');
      expect(EaPrivacy.countRedactions('propertyValue', 'x' * 1025), 1);
      expect(EaPrivacy.scrubText('x' * 1024), 'x' * 256);
      expect(EaPrivacy.safeLabel('Pay ${'x' * 1021}'), '[REDACTED]');
      expect(EaPrivacy.scrubText('1-' * 512 + 'x'), '[REDACTED]');
      expect(EaPrivacy.scrubText('ok ' * 342), '[REDACTED]');
      expect(prop('x' * 70000, device), '[REDACTED]');
      // A trailing high surrogate is dropped by the pre-cut.
      expect(EaPrivacy.cutUnits('${'a' * 1023}😀', 1024), 'a' * 1023);
      // The 1,024 pre-cut changes no canonical key: a secret after it is gone.
      expect(
        EaPrivacy.normalizeElementKey('id/${'a' * 1100}password=Qzkleak'),
        isNot(contains('Qzkleak')),
      );
      expect(
        EaPrivacy.normalizeElementKey('id/${'a' * 1100}').length,
        lessThanOrEqualTo(200),
      );
    },
  );

  test('D62 c: the 7,600-slash route takes < 100 ms', () {
    final s = '/a/password=x${'/' * 7600}';
    expect(EaPrivacy.normalizeScreenKey(s, 'path'), '/a/password=:redacted');
    expect(
      bestMs(() => EaPrivacy.normalizeScreenKey(s, 'path')),
      lessThan(100),
    );
  });

  test('D62 c: 250 slash keys cost ≤ 1.5× a benign batch', () {
    final bad = [for (var i = 0; i < 250; i++) '/a/password=x${'/' * 7587}$i'];
    final good = [for (var i = 0; i < 250; i++) '/a/${'b' * 7597}$i'];
    void run(List<String> keys) {
      for (final k in keys) {
        EaPrivacy.normalizeScreenKey(k, 'path');
      }
    }

    run(bad);
    run(good);
    final b = bestMs(() => run(bad));
    final g = bestMs(() => run(good));
    expect(b, lessThanOrEqualTo(1.5 * g + 5), reason: 'bad $b ms, benign $g');
  });

  test('D62 c: 2-character repeats to 7,600 units take < 100 ms', () {
    final slow = <String>[];
    for (final u in [
      'b-', 'b.', '1-', ';/', 'ab-', '/=', '=/', 'a=', ':/', '%2', '&#', //
      '\u200f=', '|t', '1 ', 'a,',
    ]) {
      final s = repeatTo(u, 7600);
      for (final MapEntry(key: name, value: f) in surfaces.entries) {
        final ms = bestMs(() => f(s));
        if (ms >= 100) slow.add('$name $u $ms ms');
      }
    }
    expect(slow, isEmpty);
  });

  test('D62 f: a batch of 30 near-8 KB adversarial props costs ≤ 1.5× the '
      'benign batch', () {
    Map<String, Object?> batch(String unit) => {
      for (var i = 0; i < 30; i++) 'p$i': repeatTo(unit, 7800),
    };
    final keys = {for (var i = 0; i < 30; i++) 'p$i'};
    void run(String unit) =>
        EaNormalize.cleanProps(batch(unit), keys, device, (_) => false);
    run('ok ');
    final benign = bestMs(() => run('ok '));
    for (final u in ['1-', '%25', '1, ']) {
      final ms = bestMs(() => run(u));
      expect(ms, lessThanOrEqualTo(1.5 * benign + 5), reason: '$u $ms ms');
    }
  });

  // v9 spec, Flutter item: `track()` scrubs on the calling (UI) isolate, so
  // every QA EA-31b unit must return within the 50 ms budget, also with
  // every allowlisted prop long, a long screen name and a long event label.
  test(
    'track() and screen names never block the calling isolate > 50 ms',
    () async {
      final rig = await Rig.create();
      try {
        rig.engine.start();
        await rig.flush();
        final slow = <String>[];
        var worst = 0.0;
        var worstAt = '';
        for (final u in units) {
          for (final n in [1024, 65536]) {
            final s = repeatTo(u, n);
            final props = {
              'plan': s,
              'step': s,
              'amount': s,
              'coupon_applied': s,
            };
            final t = bestMs(
              () => rig.engine.track('viewed', props, rig.m, rig.w),
            );
            final v = bestMs(() => rig.engine.setScreenName(s, rig.m, rig.w));
            for (final (what, ms) in [('track', t), ('screen', v)]) {
              final at = '$what ${Uri.encodeComponent(u)}×$n';
              if (ms > worst) {
                worst = ms;
                worstAt = at;
              }
              if (ms > 50) slow.add('$at $ms ms');
            }
          }
        }
        // ignore: avoid_print
        print('track/screen worst ${worst.toStringAsFixed(1)} ms at $worstAt');
        expect(slow, isEmpty);
        await rig.flush();
        final custom = rig.transport.events.where((e) => e['type'] == 'custom');
        expect(custom, isNotEmpty);
        for (final e in custom) {
          for (final v in (e['props']! as Map).values) {
            if (v is String) expect(v.length, lessThanOrEqualTo(256));
          }
        }
      } finally {
        await rig.close();
      }
    },
  );

  // ------------------------------------------------- D66 b: event budget

  Future<Rig> budgetRig() async {
    final host = FakeHost()
      ..block = configWith((c) {
        c['propertyAllowlist'] = [for (var i = 0; i < 47; i++) 'p$i'];
        (c['analytics']! as Map<String, Object?>)['maxEventsPerSession'] =
            100000;
      });
    final r = await Rig.create(host: host);
    r.engine.start();
    await r.flush();
    return r;
  }

  Map<String, Object?> props50(String v) => {
    for (var i = 0; i < 47; i++) 'p$i': v,
    'value': v,
    'currency': v,
    'step': v,
  };

  // A custom event carries its name in its props.
  Iterable<Map<String, Object?>> named(Rig r, String name) =>
      r.transport.events.where(
        (e) => e['type'] == 'custom' && (e['props'] as Map?)?['name'] == name,
      );
  int propCount(Map<String, Object?> e) =>
      (e['props']! as Map).keys.where((k) => k != 'name').length;

  void step(Rig r) {
    r.clock.w += 50;
    r.clock.m += 50;
  }

  test(
    'D66 b: a benign 50-prop event fits the 16 ms budget with no drops',
    () async {
      final r = await budgetRig();
      try {
        final props = props50('ok ' * 341);
        for (var i = 0; i < 3; i++) {
          step(r);
          r.engine.track('warm', props, r.m, r.w);
        }
        // EA-22m (QA EA-34b R-7): drops are judged on the run the time is
        // judged on (the best of 3), so a run slowed by other load is not
        // counted against the event.
        final runs = <(double, int)>[];
        for (var i = 0; i < 3; i++) {
          r.engine.stats.propsDroppedBudget = 0;
          final ms = bestMs(() {
            step(r);
            r.engine.track('benign', props, r.m, r.w);
          }, runs: 1);
          runs.add((ms, r.engine.stats.propsDroppedBudget));
        }
        runs.sort((a, b) => a.$1.compareTo(b.$1));
        final (ms, dropped) = runs.first;
        // ignore: avoid_print
        print('benign 50-prop track ${ms.toStringAsFixed(1)} ms');
        expect(ms, lessThan(EaBudget.uiMicros / 1000));
        expect(dropped, 0);
        // The same event through cleanProps: all 50 kept. A functional check,
        // so the budget is not the clock's (EA-22m, R-7). (The engine then
        // drops the props of an event over 8 KB, as before.)
        final budget = EaBudget(1 << 40);
        final (kept, _) = EaNormalize.cleanProps(
          props,
          {for (var i = 0; i < 47; i++) 'p$i'},
          r.host.redactor.scrubTextAfterShared,
          (_) => false,
          budget: budget,
        );
        expect(kept, hasLength(50));
        expect(budget.dropped, 0);
      } finally {
        await r.close();
      }
    },
  );

  test('D66 b: adversarial 50-prop events stay within the budget plus one '
      'value; every drop is counted', () async {
    final r = await budgetRig();
    try {
      final shapes = <String>[
        '${'١' * 1020}%3Dx',
        '${'１' * 1020}%3Dx',
        ('wrap password=${'"=\u200f"' * 300}').substring(0, 1024),
        for (final u in units) repeatTo(u, 1024),
      ];
      final over = <String>[];
      for (final v in shapes) {
        // The cost of one value of this shape on its own.
        final one = bestMs(
          () => EaNormalize.cleanProps(
            {'plan': v},
            {'plan'},
            r.host.redactor.scrubTextAfterShared,
            (_) => false,
          ),
          runs: 5,
        );
        final ms = bestMs(() {
          step(r);
          r.engine.track('adv', props50(v), r.m, r.w);
        }, runs: 5);
        // Every property is either kept or counted as a budget drop.
        final budget = EaBudget();
        final (kept, dropped) = EaNormalize.cleanProps(
          props50(v),
          {for (var i = 0; i < 47; i++) 'p$i'},
          r.host.redactor.scrubTextAfterShared,
          (_) => false,
          budget: budget,
        );
        expect(kept.length + budget.dropped, 50);
        expect(dropped, hasLength(budget.dropped));
        // 4 ms of slack for a loaded test host (files run in parallel).
        final bound = EaBudget.uiMicros / 1000 + one + 4;
        if (ms > bound) {
          over.add('${Uri.encodeComponent(v.substring(0, 12))} $ms > $bound');
        }
      }
      expect(over, isEmpty);
    } finally {
      await r.close();
    }
  });

  test('D66 b: over-budget properties, screens and taps are dropped and '
      'counted', () async {
    final r = await budgetRig();
    try {
      r.engine.scrubBudgetMicros = 0;
      step(r);
      r.engine.track('spent', {'p0': 'a', 'p1': 'b', 'value': 3}, r.m, r.w);
      expect(r.engine.stats.propsDroppedBudget, 3);
      step(r);
      r.engine.setScreenName('checkout/payment', r.m, r.w);
      step(r);
      r.engine.newVisit('/cart', 'navigation', 'push', r.m, r.w);
      expect(r.engine.stats.eventsDroppedBudget, 2);
      expect(r.engine.stats.diagnostics, {
        'ea_props_dropped_budget': 3,
        'ea_events_dropped_budget': 2,
      });
      await r.flush();
      expect(propCount(named(r, 'spent').single), 0);
      expect(
        r.transport.events.where((e) => e['type'] == 'screen.view'),
        isEmpty,
      );
      // Back within budget: nothing more is dropped.
      r.engine.scrubBudgetMicros = EaBudget.uiMicros;
      step(r);
      r.engine.track('ok', {'p0': 'a'}, r.m, r.w);
      step(r);
      r.engine.setScreenName('checkout/payment', r.m, r.w);
      expect(r.engine.stats.propsDroppedBudget, 3);
      expect(r.engine.stats.eventsDroppedBudget, 2);
      await r.flush();
      expect(
        r.transport.events.where((e) => e['type'] == 'screen.view'),
        hasLength(1),
      );
    } finally {
      await r.close();
    }
  });
}
