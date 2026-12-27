// EA-22f/g: decisions D53 (a)–(e), D54 and D57 (shared vectors v6) end to end:
// the new pair spellings never reach the wire, deliberate keeps survive the
// device redactor, and everything sent is a backend fixed point.
import 'dart:convert';

import 'package:bug_capsule/src/experience/engine.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';

/// Synthetic values of the D53 spellings; none may leave the device.
const _leaks = ['qaGap7leak', 'hunter2x', '4829', 'live123zz', 'abcdefghijkl'];

/// An SDK-made id (a UUID `eventId`/`sessionId`, a hex trace or span id),
/// never an app value.
final _uuid = RegExp(
  r'^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{12}|[0-9a-f]{16}|[0-9a-f]{32})$',
);

/// Every map key and string value in a decoded JSON document.
Iterable<String> _strings(Object? o) sync* {
  if (o is String) yield o;
  if (o is List) {
    for (final e in o) {
      yield* _strings(e);
    }
  }
  if (o is Map) {
    for (final e in o.entries) {
      yield* _strings(e.key);
      yield* _strings(e.value);
    }
  }
}

/// What the inspector does with a developer key (`ValueKey<String>`).
String _keyOf(String raw) =>
    EaNormalize.elementKey(EaNormalize.devKey('key', raw))!;

void main() {
  test('D53 spellings never reach the wire; keeps survive (D54)', () async {
    final rig = await Rig.create();
    addTearDown(rig.close);
    rig.engine.start();
    // EA-22m (QA EA-34b R-7): a functional test; the D66 b budget is tested
    // in privacy_perf_test, so a loaded machine never drops a value here.
    rig.engine.scrubBudgetMicros = 1 << 40;
    rig.engine.newVisit('/home', 'initial', null, rig.m, rig.w);
    for (final screen in [
      '/reset/password=hunter2x',
      '/a/user[password]=qaGap7leak',
      'Account/password＝qaGap7leak',
      '/id/password="qaGap7leak"',
      'Token balance',
    ]) {
      rig.engine.newVisit(screen, 'navigation', 'push', rig.m, rig.w);
    }
    for (final raw in [
      'password:hunter2x',
      'pin[0]=4829',
      'api_key:live123zz',
      'checkout_pay',
    ]) {
      rig.engine.interaction(
        'ui.tap',
        EaTarget({'key': _keyOf(raw), 'role': 'button'}, 0.5, 0.5),
        null,
        rig.m,
        rig.w,
      );
    }
    for (final v in [
      'password＝qaGap7leak',
      'user[password]="qaGap7leak"',
      'Authorization: Bearer abcdefghijkl',
      'Proxy-Authorization=Basic abcdefghijkl',
      'pin[0]=4829',
      'Token balance',
      'Basic Settings',
      'password==hunter2x',
    ]) {
      rig.engine.track('settings_viewed', {'plan': v}, rig.m, rig.w);
    }
    // Drain: under load a timer-driven upload can be in flight when
    // flushNow runs, leaving events for the next batch.
    for (var i = 0, n = -1; i < 10 && n != rig.transport.batches.length; i++) {
      n = rig.transport.batches.length;
      await rig.flush();
    }
    expect(rig.transport.batches, isNotEmpty);

    final screens = <String>{};
    final elements = <String>{};
    final values = <String>[];
    for (final b in rig.transport.batches) {
      final text = utf8.decode(b);
      final j = jsonDecode(text) as Map<String, Object?>;
      // EA-22n (QA EA-35 R-F4): every key and string value is checked, except
      // SDK-made UUIDs (`…-4829-…` in a random event id is not a leak).
      for (final v in _strings(j)) {
        if (_uuid.hasMatch(v)) continue;
        for (final l in _leaks) {
          expect(v, isNot(contains(l)), reason: 'leak $l');
        }
      }
      expectNoCanary(b);
      for (final e in (j['events']! as List).cast<Map<String, Object?>>()) {
        if (e['screenKey'] case final String k) screens.add(k);
        if (e['element'] case {'key': final String k}) elements.add(k);
        final props = e['props'] as Map<String, Object?>?;
        if (e['type'] == 'nav.change' && props != null) {
          for (final f in ['from', 'to']) {
            if (props[f] case final String k) screens.add(k);
          }
        }
        if (props?['plan'] case final String v) values.add(v);
      }
    }
    exportFixture('batch-12-d53-spellings.json', rig.transport.batches.last);

    expect(screens, contains('Token balance'));
    expect(screens, contains('/reset/password=:redacted'));
    expect(values, containsAll(['Token balance', 'Basic Settings']));
    expect(values, contains('password==[REDACTED]'));
    expect(values, contains('Authorization: [REDACTED]'));
    expect(elements, contains('key:checkout_pay'));
    expect(values, hasLength(8));

    // Every key and value is a backend fixed point with nothing left to
    // count (D53 c): the server stores what the device sent.
    for (final k in screens) {
      expect(EaPrivacy.normalizeScreenKey(k, 'native'), k, reason: k);
      expect(EaPrivacy.countRedactions('screenKey', k), 0, reason: k);
    }
    for (final k in elements) {
      expect(EaPrivacy.normalizeElementKey(k), k, reason: k);
      expect(EaPrivacy.countRedactions('elementKey', k), 0, reason: k);
    }
    for (final v in values) {
      expect(EaPrivacy.scrubText(v), v, reason: v);
      expect(EaPrivacy.countRedactions('propertyValue', v), 0, reason: v);
    }
  });

  test('labels: a 40-unit cut never splits a surrogate pair (D53 c)', () {
    final text = '${'a' * 39}😀b';
    final cut = EaPrivacy.cutWhole(text, 40);
    expect(cut, 'a' * 39);
    expect(EaPrivacy.cutWhole('${'x' * 35}:redacted', 40), 'x' * 35);
    expect(EaPrivacy.cutWhole('${'x' * 250}[REDACTED]', 256), 'x' * 250);
  });

  test('URL-shaped keys keep %23 and %3F encoded; names decode them', () {
    expect(
      EaPrivacy.normalizeScreenKey('/search/what%3F', 'native'),
      '/search/what%3F',
    );
    expect(
      EaPrivacy.normalizeScreenKey('Search a%23b', 'native'),
      'Search a#b',
    );
    // Encoded `#` and `?` survive the fixed point, as the backend stores it.
    expect(
      EaPrivacy.normalizeScreenKey('/search/what%253F', 'native'),
      EaPrivacy.normalizeScreenKey(
        EaPrivacy.normalizeScreenKey('/search/what%253F', 'native'),
        'native',
      ),
    );
  });
}
