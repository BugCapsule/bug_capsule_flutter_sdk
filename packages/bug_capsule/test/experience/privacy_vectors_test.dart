// EA-22d/e/f/g/h/i: the shared privacy and screen-key vectors (decisions
// D44–D47, D49–D60; backend `test/fixtures/experience/privacy-vectors.json` v8,
// copied to `test/fixtures/experience/`).
import 'dart:convert';
import 'dart:io';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/nfc.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

const _vendored = 'test/fixtures/experience/privacy-vectors.json';

/// The backend checkout next to the SDK repos (workspace layout); absent
/// in CI of the SDK repo alone.
File? _upstream() {
  for (final p in [
    '../../../bug_capsule_backend',
    '../../../../../../../../bug_capsule_backend',
    Platform.environment['BUGCAPSULE_BACKEND_DIR'] ?? '',
  ]) {
    if (p.isEmpty) continue;
    final f = File('$p/test/fixtures/experience/privacy-vectors.json');
    if (f.existsSync()) return f;
  }
  return null;
}

void main() {
  final text = File(_vendored).readAsStringSync();
  final doc = jsonDecode(text) as Map<String, Object?>;
  List<Map<String, Object?>> list(String k) =>
      (doc[k]! as List).cast<Map<String, Object?>>();
  String q(Object? s) => jsonEncode(s);

  void check(String what, List<(String, bool)> cases) {
    final bad = [
      for (final (d, ok) in cases)
        if (!ok) d,
    ];
    expect(bad, isEmpty, reason: '$what: ${bad.length} mismatches');
  }

  test('vendored vectors match the backend copy (drift check)', () {
    final up = _upstream();
    if (up == null) {
      markTestSkipped('backend checkout not found next to this repo');
      return;
    }
    expect(
      text,
      up.readAsStringSync(),
      reason: 'privacy-vectors.json differs from the backend; copy it again',
    );
  });

  // The engine runs every value through the app's device redactor too
  // (D54, D57 e), in its Experience form `scrubTextAfterShared`: the core
  // `Redactor` with default rules must not drift.
  final redactor = Redactor();
  final device = redactor.scrubTextAfterShared;

  test('vector file is v9 with every category', () {
    expect((doc['version']! as num).toInt(), greaterThanOrEqualTo(9));
    for (final k in [
      'secretNames',
      'secretRoutes',
      'keptNames',
      'routes',
      'elementKeys',
      'propertyValues',
      'numericPropertyValues',
      'deviceModels',
      'redactionCounts',
      'idempotence',
      'labels',
    ]) {
      expect(list(k), isNotEmpty, reason: k);
    }
    final rules = doc['rules']! as Map<String, Object?>;
    for (final k in [
      'authSchemes',
      'pairSpellings',
      'elementFallbacks',
      'd56',
      'd57',
    ]) {
      expect(rules[k], isA<String>(), reason: k);
    }
  });

  test('secret names and routes are redacted on the device', () {
    final cases = <(String, bool)>[];
    for (final v in [...list('secretNames'), ...list('secretRoutes')]) {
      final input = v['input']! as String;
      final want = v['expected']! as String;
      final port = EaPrivacy.normalizeScreenKey(input);
      final sdk = EaNormalize.screenKey(input);
      final dev = EaNormalize.screenKey(input, device);
      cases
        ..add(('device ${q(input)} -> ${q(dev)} want ${q(want)}', dev == want))
        ..add(('port ${q(input)} -> ${q(port)} want ${q(want)}', port == want))
        ..add((
          'screenKey ${q(input)} -> ${q(sdk)} want ${q(want)}',
          sdk == want,
        ));
      if (v['isSecretSegment'] != null) {
        final got = EaPrivacy.isSecretSegment(EaPrivacy.percentDecode(input));
        cases.add(('isSecretSegment ${q(input)}', got == v['isSecretSegment']));
      }
    }
    check('secrets', cases);
  });

  test('legitimate names are kept (D45, D50)', () {
    check('kept names', [
      for (final v in list('keptNames'))
        for (final out in [
          EaPrivacy.normalizeScreenKey(v['input']! as String),
          EaNormalize.screenKey(v['input']! as String),
          EaNormalize.screenKey(v['input']! as String, device),
        ])
          (
            '${q(v['input'])} -> ${q(out)} want ${q(v['expected'])}',
            out == v['expected'],
          ),
    ]);
  });

  test('routes follow the canonical normalization (D46, D47)', () {
    final cases = <(String, bool)>[];
    for (final v in list('routes')) {
      final input = v['input']! as String;
      final mode = v['routeMode'] as String?;
      final want = v['expected']! as String;
      final out = EaPrivacy.normalizeScreenKey(input, mode);
      cases.add((
        'port ${q(input)} mode=$mode -> ${q(out)} want ${q(want)}',
        out == want,
      ));
      final sdk = EaNormalize.screenKey(input);
      if (sdk != null) {
        final again = EaPrivacy.normalizeScreenKey(sdk, 'native');
        cases.add((
          'fixed point ${q(input)} -> ${q(sdk)} -> ${q(again)}',
          again == sdk,
        ));
      }
      // What the SDK sends with routeMode native is the backend's answer
      // unless the vector relies on hash-route inference.
      final hashInferred =
          mode == 'hash' || (mode == null && RegExp('#!?/').hasMatch(input));
      if (!hashInferred && mode != 'path' && input.trim().isNotEmpty) {
        cases.add((
          'screenKey ${q(input)} -> ${q(sdk)} want ${q(want)}',
          sdk == want,
        ));
      }
    }
    check('routes', cases);
    expect(EaNormalize.screenKey(''), isNull, reason: 'blank names ignored');
  });

  test('every key the SDK sends is a backend fixed point', () {
    final inputs = [
      for (final k in ['secretNames', 'secretRoutes', 'keptNames', 'routes'])
        for (final v in list(k)) v['input']! as String,
    ];
    check('fixed point', [
      for (final input in inputs)
        if (EaNormalize.screenKey(input) case final k?)
          (
            '${q(input)} -> ${q(k)}',
            EaPrivacy.normalizeScreenKey(k, 'native') == k,
          ),
    ]);
  });

  test('element keys match the backend', () {
    check('element keys', [
      for (final v in list('elementKeys'))
        if (EaNormalize.elementKey(v['input']! as String) case final out)
          (
            '${q(v['input'])} -> ${q(out)} want ${q(v['expected'])}',
            out == v['expected'],
          ),
    ]);
  });

  test('property values are scrubbed like the backend (N-4, D49)', () {
    final cases = <(String, bool)>[];
    for (final v in list('propertyValues')) {
      final input = v['input']! as String;
      final want = v['expected']! as String;
      final out = EaPrivacy.scrubText(input);
      final (props, _) = EaNormalize.cleanProps(
        {'plan': input},
        {'plan'},
        (s) => s,
        (_) => false,
      );
      // D54: through the real core Redactor, as the engine sends it.
      final (dev, _) = EaNormalize.cleanProps(
        {'plan': input},
        {'plan'},
        device,
        (_) => false,
      );
      cases
        ..add((
          'device ${q(input)} -> ${q(dev['plan'])} want ${q(want)}',
          dev['plan'] == want,
        ))
        ..add(('scrub ${q(input)} -> ${q(out)} want ${q(want)}', out == want))
        ..add((
          'sensitive ${q(input)}',
          EaPrivacy.looksSensitive(input) == v['sensitive'],
        ))
        ..add((
          'cleanProps ${q(input)} -> ${q(props['plan'])}',
          props['plan'] == want,
        ));
    }
    check('property values', cases);
  });

  test('numeric property values (D49 d)', () {
    final cases = <(String, bool)>[];
    for (final v in list('numericPropertyValues')) {
      final input = v['input']! as num;
      final want = v['expected'];
      bool same(Object? a) => a is num && want is num ? a == want : a == want;
      final out = EaPrivacy.scrubNumber(input);
      final (props, _) = EaNormalize.cleanProps(
        {'amount': input},
        {'amount'},
        (s) => s,
        (_) => false,
      );
      cases
        ..add(('scrubNumber $input -> $out want $want', same(out)))
        ..add((
          'cleanProps $input -> ${props['amount']}',
          same(props['amount']),
        ));
    }
    check('numeric values', cases);
  });

  test('redaction counts match the backend; markers are not counted again '
      '(D51, v4)', () {
    final cases = <(String, bool)>[];
    for (final v in list('redactionCounts')) {
      final surface = v['surface']! as String;
      final input = v['input']! as String;
      final want = (v['redactions']! as num).toInt();
      final got = EaPrivacy.countRedactions(surface, input);
      cases.add(('$surface ${q(input)} -> $got want $want', got == want));
    }
    check('redaction counts', cases);
  });

  test('secret-named pairs: value redacted, name kept (D51)', () {
    expect(
      EaNormalize.elementKey('id/password=hunter2x'),
      'id/password=:redacted',
    );
    expect(
      EaNormalize.screenKey('/reset/password=hunter2x'),
      '/reset/password=:redacted',
    );
    expect(EaPrivacy.scrubText('user_pin=4821 ok'), 'user_pin=[REDACTED] ok');
    final (props, _) = EaNormalize.cleanProps(
      {'plan': 'session=abcdef'},
      {'plan'},
      (s) => s,
      (_) => false,
    );
    expect(props['plan'], 'session=[REDACTED]');
    expect(EaNormalize.elementKey('id/password'), 'id/password');
    expect(EaNormalize.elementKey('id/mode=dark'), 'id/mode=dark');
    expect(EaPrivacy.looksSensitive('token=[REDACTED]'), isFalse);
  });

  test('idempotence: every row reproduced, then a fixed point with 0 '
      'redactions and no partial marker (D53 c, v5)', () {
    final cases = <(String, bool)>[];
    final partial = RegExp(r':redact(?!ed)|\[REDAC(?!TED\])');
    String norm(String surface, String s) => switch (surface) {
      'screenKey' => EaPrivacy.normalizeScreenKey(s),
      'elementKey' => EaPrivacy.normalizeElementKey(s),
      'propertyValue' => EaPrivacy.scrubText(s),
      _ => throw ArgumentError(surface),
    };
    for (final v in list('idempotence')) {
      final surface = v['surface']! as String;
      final input = v['input']! as String;
      final want = v['expected']! as String;
      final n = (v['redactions']! as num).toInt();
      final out = norm(surface, input);
      final got = EaPrivacy.countRedactions(surface, input);
      final again = norm(surface, want);
      final againN = EaPrivacy.countRedactions(surface, want);
      final d = '$surface ${q(input)}';
      cases
        ..add(('$d -> ${q(out)} want ${q(want)}', out == want))
        ..add(('$d count $got want $n', got == n))
        ..add(('$d again -> ${q(again)}', again == want))
        ..add(('$d again count $againN', againN == 0))
        ..add(('$d partial marker', !partial.hasMatch(out)));
      // What the SDK itself sends for the row.
      switch (surface) {
        case 'elementKey':
          final sdk = EaNormalize.elementKey(input);
          cases.add((
            'sdk $d -> ${q(sdk)}',
            sdk == (want.trim().isEmpty ? null : want),
          ));
        case 'propertyValue':
          final (props, _) = EaNormalize.cleanProps(
            {'plan': input},
            {'plan'},
            device,
            (_) => false,
          );
          cases.add(('sdk $d -> ${q(props['plan'])}', props['plan'] == want));
        case 'screenKey':
          final sdk = EaNormalize.screenKey(input, device);
          if (sdk != null) {
            cases.add((
              'sdk $d -> ${q(sdk)} not a fixed point',
              EaPrivacy.normalizeScreenKey(sdk, 'native') == sdk &&
                  EaPrivacy.countRedactions('screenKey', sdk) == 0,
            ));
          }
      }
    }
    check('idempotence', cases);
  });

  test('labels match the backend (D56 d): pure, sent and stored', () {
    final cases = <(String, bool)>[];
    for (final v in list('labels')) {
      final input = v['input']! as String;
      final want = v['expected'] as String?;
      final n = (v['redactions']! as num).toInt();
      final out = EaPrivacy.safeLabel(input);
      final got = EaPrivacy.countRedactions('label', input);
      final sent = EaNormalize.label(input, device);
      cases
        ..add((
          'safeLabel ${q(input)} -> ${q(out)} want ${q(want)}',
          out == want,
        ))
        ..add(('count ${q(input)} $got want $n', got == n))
        // What the SDK sends is kept unchanged by the server.
        ..add((
          'sent ${q(input)} -> ${q(sent)}',
          sent == null || EaPrivacy.safeLabel(sent) == sent,
        ))
        ..add(('sent ${q(input)} = ${q(want)}', sent == want));
    }
    check('labels', cases);
  });

  test('pair spellings and auth schemes (D53 a, e; D57)', () {
    const leaks = ['qaGap7leak', 'hunter2x', 'live123zz', 'abcdefghijkl'];
    final keys = [
      'id/password="qaGap7leak"',
      "id/password='qaGap7leak'",
      'id/user[password]=qaGap7leak',
      'id/password[0]=qaGap7leak',
      'id/password==qaGap7leak',
      'id/password＝qaGap7leak',
      'id/password = qaGap7leak',
      'id/password:qaGap7leak',
      'id/password => qaGap7leak',
      'id/password -> qaGap7leak',
      'id/ｐａｓｓｗｏｒｄ=qaGap7leak',
      'id/pass\u00adword=qaGap7leak',
      'input[user%5Bpassword%5D=qaGap7leak]',
      'testid:password:hunter2x',
      'testid:api_key:live123zz',
      '#token:Zq9secretQ',
      'id/Authorization Bearer abcdefghijkl',
      'id/Basic dXNlcjpwYXNz',
    ];
    for (final k in keys) {
      final out = EaNormalize.elementKey(k)!;
      expect(
        [...leaks, 'dXNlcjpwYXNz'].where(out.contains),
        isEmpty,
        reason: '$k -> $out',
      );
      expect(EaPrivacy.normalizeElementKey(out), out, reason: k);
    }
    expect(EaNormalize.elementKey('testid:checkout'), 'testid:checkout');
    expect(EaNormalize.elementKey('key:checkout'), 'key:checkout');
    expect(EaNormalize.elementKey('testid:3f2a9c1b'), 'testid::id');
    expect(EaNormalize.elementKey('svg:deadbeef'), 'svg:deadbeef');
    expect(EaNormalize.elementKey('my-widget:00ff00aa'), 'my-widget::id');
    expect(
      EaNormalize.elementKey('type:ElevatedButton#qwertyui'),
      'type:ElevatedButton#qwertyui',
    );
    String prop(String v, [String Function(String)? scrub]) =>
        EaNormalize.cleanProps(
              {'plan': v},
              {'plan'},
              scrub ?? device,
              (_) => false,
            ).$1['plan']!
            as String;
    for (final kept in [
      'Token balance',
      'Basic Settings',
      'Digest emails',
      'Bearer instructions',
      'ApiKey management',
      'Token abcdefgh',
    ]) {
      expect(prop(kept), kept);
      expect(EaNormalize.screenKey(kept, device), kept);
    }
    expect(prop('Bearer abc123def456'), 'Bearer [REDACTED]');
    expect(prop('bEaReR abc123def456'), 'bEaReR [REDACTED]');
    expect(prop('password==hunter2x'), 'password==[REDACTED]');
    expect(prop('password==[REDACTED]'), 'password==[REDACTED]');
    expect(prop('password => hunter2x'), 'password => [REDACTED]');
    expect(
      EaNormalize.screenKey('/reset/password=hunter2x', device),
      '/reset/password=:redacted',
    );
    // Every one of these is a backend fixed point with nothing left to count.
    for (final v in [
      'Proxy-Authorization=Basic abcdefgh',
      'Authorization: Bearer abcdefghijkl',
      'addHeader("Authorization", "Bearer abcdefghijkl")',
      'refresh=abcdefgh',
      'x-csrf-token: abcdefgh',
    ]) {
      final out = prop(v);
      expect(out, isNot(contains('abcdefgh')), reason: '$v -> $out');
      expect(EaPrivacy.scrubText(out), out, reason: v);
      expect(EaPrivacy.countRedactions('propertyValue', out), 0, reason: v);
    }
  });

  test('cards in mixed digit scripts (D56 a)', () {
    // 456 then the card in Arabic-Indic digits: one pass finds it.
    const mixed = '456٤١١١ ١١١١ ١١١١ ١١١١';
    expect(EaPrivacy.hasCardNumber(mixed), isTrue);
    expect(EaPrivacy.scrubText('ref $mixed'), isNot(contains('١١١١')));
  });

  test('D57 e: app extraKeys and patterns still apply to Experience values '
      '(QA EA-28 I-P2-3)', () {
    final app = Redactor(
      extraKeys: ['favcolor'],
      patterns: [
        RegExp('Token [a-z]+'),
        RegExp(r'bearer\s+\S+', caseSensitive: false),
        RegExp(r'^Basic Settings$'),
        RegExp(r'Digest\s(?:emails|weekly)'),
        RegExp(r'ApiKey\x20management'),
      ],
    );
    final scrub = app.scrubTextAfterShared;
    String prop(String v) =>
        EaNormalize.cleanProps(
              {'plan': v},
              {'plan'},
              scrub,
              (_) => false,
            ).$1['plan']!
            as String;
    expect(prop('favcolor=blue'), 'favcolor=[REDACTED]');
    expect(prop('Token mysecretz'), '[REDACTED]');
    for (final v in [
      'Bearer abcdefghijkl',
      'Basic Settings',
      'Digest weekly',
      'ApiKey management',
      'bearer instructions',
    ]) {
      final out = prop(v);
      expect(out, contains('[REDACTED]'), reason: v);
      // Stable: the server and a second device pass change nothing.
      expect(EaPrivacy.scrubText(out), out, reason: v);
      expect(EaNormalize.deviceScrub(out, scrub), out, reason: v);
      expect(EaNormalize.label(v, scrub), isNot(v), reason: 'label $v');
    }
    expect(EaNormalize.label('Token mysecretz', scrub), '[REDACTED]');
    // A scheme word plus its token is one pair value.
    expect(prop('favcolor=Token abcdefghij'), 'favcolor=[REDACTED]');
    // Without app rules the plain phrase stays.
    expect(
      EaNormalize.cleanProps(
        {'plan': 'Token balance'},
        {'plan'},
        device,
        (_) => false,
      ).$1['plan'],
      'Token balance',
    );
    // The screen name an app pattern matches is a secret segment.
    expect(EaNormalize.screenKey('Token mysecretz', scrub), ':redacted');
  });

  test('D57 e: markers are left alone; the public scrubText is unchanged', () {
    expect(device('password==[REDACTED]'), 'password==[REDACTED]');
    expect(
      device('user[password]=[REDACTED]/password==[REDACTED]/checkout'),
      'user[password]=[REDACTED]/password==[REDACTED]/checkout',
    );
    // A value the device redacts goes through its end (D58 f), markers
    // inside it included.
    expect(device('token=abc[REDACTED]xyz'), 'token=[REDACTED]');
    expect(device('token=[REDACTED]xyz'), 'token=[REDACTED]xyz');
    expect(device('Token balance'), 'Token balance');
    // Public capsule redaction keeps its stricter built-in scheme rule.
    expect(redactor.scrubText('Token balance'), 'Token [REDACTED]');
    expect(redactor.scrubText('password==[REDACTED]'), 'password=[REDACTED]');
    for (final v in [
      'a [REDACTED][REDACTED] b',
      'pin=1234 x',
      'Token balance',
    ]) {
      final once = device(v);
      expect(device(once), once, reason: v);
    }
  });

  test('device models agree with the free-text rule', () {
    check('device models', [
      for (final v in list('deviceModels'))
        (
          q(v['input']),
          EaPrivacy.looksSensitive(v['input']! as String) ==
              v['sensitiveAsFreeText'],
        ),
    ]);
  });

  test('NFC matches the backend corpus (Node normalize)', () {
    final f = File('test/fixtures/experience/nfc-corpus.json');
    final corpus = (jsonDecode(f.readAsStringSync()) as List)
        .cast<List<Object?>>();
    final bad = [
      for (final [input as String, want as String] in corpus)
        if (EaNfc.nfc(input) != want) q(input),
    ];
    expect(bad, isEmpty, reason: '${bad.length} of ${corpus.length}');
  });

  // v7 item 10 (D58 f, QA EA-30 X-P2-3): no `[REDACTED]` or `:redacted` is
  // followed (through `\`, spaces or format characters) by a quote and then a
  // value it was hiding, on what the device sends and on what is stored. A
  // hidden value is a word of the input that the backend's canonical output
  // does not keep.
  final markerThenQuote = RegExp(
    r'''(?:\[REDACTED\]|:redacted)(?:[\\\s]|\p{Cf})*["'](?:[\\\s]|\p{Cf})*([\p{L}\p{N}_\-]{3,})''',
    unicode: true,
  );
  List<String> follows(String? out, String input, String? kept) => [
    if (out != null)
      for (final m in markerThenQuote.allMatches(out))
        if (input.contains(m[1]!) && !(kept ?? '').contains(m[1]!)) m[1]!,
  ];
  final appDevice = Redactor(
    extraKeys: ['favcolor', 'nickname'],
    patterns: [RegExp('Token [a-z]+')],
  ).scrubTextAfterShared;

  test('item 10: a marker is never followed by the value it hides', () {
    final bad = <String>[];
    var n = 0;
    void at(String where, String? out, String input, String? kept) {
      n++;
      final f = follows(out, input, kept);
      if (f.isNotEmpty) bad.add('$where ${q(input)} -> ${q(out)} $f');
    }

    for (final scrub in [device, appDevice]) {
      for (final v in list('propertyValues')) {
        final input = v['input']! as String;
        final want = v['expected']! as String;
        final sent =
            EaNormalize.cleanProps(
                  {'plan': input},
                  {'plan'},
                  scrub,
                  (_) => false,
                ).$1['plan']
                as String?;
        at('device-step', scrub(input), input, want);
        at('prop sent', sent, input, want);
        at(
          'prop stored',
          sent == null ? null : EaPrivacy.scrubText(sent),
          input,
          want,
        );
      }
      for (final v in list('labels')) {
        final input = v['input']! as String;
        final want = v['expected'] as String?;
        final sent = EaNormalize.label(input, scrub);
        at('label sent', sent, input, want);
        at(
          'label stored',
          sent == null ? null : EaPrivacy.safeLabel(sent),
          input,
          want,
        );
      }
      for (final v in list('routes')) {
        final input = v['input']! as String;
        final want = v['expected']! as String;
        final sent = EaNormalize.screenKey(input, scrub);
        at('route sent', sent, input, want);
        at(
          'route stored',
          sent == null ? null : EaPrivacy.normalizeScreenKey(sent, 'native'),
          input,
          want,
        );
        at(
          'route port',
          EaPrivacy.normalizeScreenKey(input, v['routeMode'] as String?),
          input,
          want,
        );
      }
    }
    for (final v in list('elementKeys')) {
      final input = v['input']! as String;
      final want = v['expected']! as String;
      final sent = EaNormalize.elementKey(input);
      at('element sent', sent, input, want);
      at(
        'element stored',
        sent == null ? null : EaPrivacy.normalizeElementKey(sent),
        input,
        want,
      );
    }
    expect(bad, isEmpty, reason: '${bad.length} of $n');
    expect(n, greaterThan(1000));

    // The QA EA-30 X-P2-3 rows and app-only pairs (extraKeys): the device
    // redacts the whole value, quotes included, never just the format
    // character in front of it.
    for (final scrub in [device, appDevice]) {
      for (final (input, secret) in [
        ('session=\u200f"bluebirdqx"', 'bluebirdqx'),
        ('Pay session=\u200f"bluebirdqx"', 'bluebirdqx'),
        ('key=\u200f"bluebirdqx"', 'bluebirdqx'),
        ('favcolor=\u200f"blue sky" ok', 'blue sky'),
        ('favcolor=\u200f\u200b \'bluebirdqx\' ok', 'bluebirdqx'),
        ('favcolor:\u2060"bluebirdqx"', 'bluebirdqx'),
        (r'{\"favcolor\":\u200f\"bluebirdqx\"}', 'bluebirdqx'),
        ('favcolor=\\"bluebirdqx\\" ok', 'bluebirdqx'),
        ('favcolor=ab"bluebirdqx" ok', 'bluebirdqx'),
        ('nickname = "bluebirdqx"', 'bluebirdqx'),
        ('favcolor=Token bluebirdqx', 'bluebirdqx'),
      ]) {
        final sent =
            EaNormalize.cleanProps(
                  {'plan': input},
                  {'plan'},
                  scrub,
                  (_) => false,
                ).$1['plan']
                as String;
        final app = identical(scrub, appDevice);
        final hidden =
            app || !input.contains('favcolor') && !input.contains('nickname');
        if (hidden) {
          expect(sent, isNot(contains(secret)), reason: q(input));
          expect(
            EaNormalize.label(input, scrub) ?? '',
            isNot(contains(secret)),
            reason: q(input),
          );
        }
        expect(follows(sent, input, ''), isEmpty, reason: q(input));
        // Stable on the server and on a second device pass.
        expect(EaPrivacy.scrubText(sent), sent, reason: q(input));
        expect(EaNormalize.deviceScrub(sent, scrub), sent, reason: q(input));
      }
    }
    expect(
      appDevice('favcolor=\u200f"blue sky" ok'),
      'favcolor=\u200f[REDACTED] ok',
    );
    expect(
      EaNormalize.cleanProps(
        {'plan': 'session=\u200f"bluebirdqx"'},
        {'plan'},
        device,
        (_) => false,
      ).$1['plan'],
      'session=\u200f"[REDACTED]"',
    );
  });

  // QA EA-29 `rlm-repro29.mts`: 6 format marks × 4 values × 3 shapes.
  test('rlm-repro29: 72 cases never leave the device (D58 a)', () {
    const marks = ['\u200f', '\u200e', '\u200b', '\u2060', '\u061c', ''];
    const values = [
      'bluebirdq',
      'hunter2x',
      'ab12',
      'CorrectHorseBatteryStaple',
    ];
    var n = 0;
    for (final m in marks) {
      for (final v in values) {
        for (final s in [
          'password=$m"$v"',
          "pwd:$m'$v'",
          'note token=$m"$v" end',
        ]) {
          n++;
          for (final scrub in [device, appDevice]) {
            final prop =
                EaNormalize.cleanProps(
                      {'plan': s},
                      {'plan'},
                      scrub,
                      (_) => false,
                    ).$1['plan']
                    as String;
            final label = EaNormalize.label('Pay $s', scrub);
            expect(prop, isNot(contains(v)), reason: q(s));
            expect(prop, EaPrivacy.scrubText(s), reason: q(s));
            expect(EaPrivacy.scrubText(prop), prop, reason: q(s));
            expect(label == null || !label.contains(v), isTrue, reason: q(s));
            final stored = label == null ? null : EaPrivacy.safeLabel(label);
            expect(stored == null || !stored.contains(v), isTrue, reason: q(s));
          }
          expect(EaPrivacy.safeLabel('Pay $s'), isNull, reason: q(s));
        }
      }
    }
    expect(n, 72);
  });

  test('D58 forms: escapes, format characters, name:/value, digits', () {
    String el(String k) => EaPrivacy.normalizeElementKey(k);
    // g: whitespace escapes are card separators.
    expect(el('id/pay 4111&nbsp;1111&nbsp;1111&nbsp;1111'), 'id/pay :redacted');
    expect(
      EaPrivacy.scrubText(r'card ٤١١١\u0020١١١١\u0020١١١١\u0020١١١١'),
      'card [REDACTED]',
    );
    expect(EaPrivacy.scrubText('see&nbsp;you'), 'see&nbsp;you');
    // c: encoded separators.
    expect(
      EaPrivacy.scrubText('password&equals;bluebirdq'),
      'password&equals;[REDACTED]',
    );
    expect(EaPrivacy.scrubText(r'password\u003dbluebirdq'), '[REDACTED]');
    // c': a pair behind three encodings.
    expect(
      EaPrivacy.scrubText('password%25253D%2522bluebirdq%2522'),
      isNot(contains('bluebirdq')),
    );
    expect(el('id/password%25253Dbluebirdq'), isNot(contains('bluebirdq')));
    // b: `name:/value`.
    expect(el('testid:password:/bluebirdq'), 'testid:password:/:redacted');
    expect(
      EaPrivacy.normalizeScreenKey('/login/password:/bluebirdq', 'native'),
      isNot(contains('bluebirdq')),
    );
    // h: digits glued to a secret name.
    expect(EaPrivacy.scrubText('otp_1=9'), 'otp_1=[REDACTED]');
    // (The D50 token rule also masks the glued name: backend output.)
    expect(EaPrivacy.scrubText('password2: x'), '[REDACTED] [REDACTED]');
    for (final kept in ['v2=3', 'page2=5', 'id1=7', '123=456']) {
      expect(EaPrivacy.scrubText(kept), kept);
    }
    expect(el('key1:abc123'), 'key1::redacted');
    // The capsule Redactor key list is unchanged (no pin/otp).
    expect(redactor.scrubText('pin1234=5678'), 'pin1234=5678');
  });

  // v8 (D60) acceptance: EA-11i's generic `AFTER` check (any input text after
  // a marker and a quote) over every vector output, sent and stored, with
  // both Redactor configs. The only hits allowed are the two item 2 exception
  // rows, where the quoted text is a secret *name* keying the next pair,
  // whose value is redacted (D60 note).
  final after = RegExp(
    r'''(?<!["']\\?)(?:\[REDACTED\]|:redacted)\\?(?:\s|\p{Cf})*["']([^"'\s]+)''',
    unicode: true,
  );
  final keyAfterQuote = RegExp(r'''^\\?["'](?:\s|\p{Cf})*(?:=>|->|[:=：＝])''');
  test('D60: a marker is followed by input text only for a quoted secret '
      'name keying the next pair', () {
    final hits = <String>{};
    final exempt = <String>{};
    var n = 0;
    void at(String? out, String input) {
      if (out == null) return;
      n++;
      for (final m in after.allMatches(out)) {
        final text = m[1]!;
        // Input text (letters or digits), not punctuation such as `\")`.
        if (!_wordChar.hasMatch(text) || !input.contains(text)) continue;
        final keyed =
            EaPrivacy.isSecretName(text) &&
            keyAfterQuote.hasMatch(out.substring(m.end));
        (keyed ? exempt : hits).add('${q(input)} -> ${q(out)}');
      }
    }

    for (final scrub in [device, appDevice]) {
      for (final v in list('propertyValues')) {
        final input = v['input']! as String;
        final sent =
            EaNormalize.cleanProps(
                  {'plan': input},
                  {'plan'},
                  scrub,
                  (_) => false,
                ).$1['plan']
                as String?;
        at(sent, input);
        at(sent == null ? null : EaPrivacy.scrubText(sent), input);
      }
      for (final v in list('labels')) {
        final input = v['input']! as String;
        final sent = EaNormalize.label(input, scrub);
        at(sent, input);
        at(sent == null ? null : EaPrivacy.safeLabel(sent), input);
      }
      for (final v in list('routes')) {
        final input = v['input']! as String;
        at(EaNormalize.screenKey(input, scrub), input);
      }
    }
    for (final v in list('elementKeys')) {
      final input = v['input']! as String;
      at(EaNormalize.elementKey(input), input);
    }
    expect(hits, isEmpty, reason: 'of $n outputs');
    expect(
      {for (final e in exempt) e.substring(0, e.indexOf(' -> '))},
      {
        q('Bearer abc123def456= "Authorization": "Basic 605db17x"'),
        q("password=xtoken='Qz' 'token': 'Qz2'"),
        // v9: two more rows of the same class (D62).
        q(r'Authorization: Bearer x9=\"Authorization\": "Qzkleak"'),
        q('Authorization: Bearer x9="Authorization": "Qzkleak"'),
      },
    );
  });

  test('D60: spec examples, device step included', () {
    for (final (input, want) in [
      ('password=x/token="Qzkleak"', 'password=[REDACTED]/token="[REDACTED]"'),
      ('pin=1/secret="Qzk leak" ok', 'pin=[REDACTED]/secret="[REDACTED]" ok'),
      (
        "token&colon;Qzk/pwd:\u200f'Qzk9 Leak'",
        "token&colon;[REDACTED]/pwd:\u200f'[REDACTED]'",
      ),
      ('password:/token="Qzkleak"', 'password:/token="[REDACTED]"'),
      (
        'Authorization: Bearer x/token="Qzkleak"',
        'Authorization: [REDACTED]/token="[REDACTED]"',
      ),
      ('password=x/y/z ok', 'password=[REDACTED] ok'),
      ('password=abc/mode="dark"', 'password=[REDACTED]'),
      ('password=xtoken="Qzkleak"', 'password=[REDACTED]'),
      (
        "refresh_token := Qzk9Leakpwd:\u200f'Qzk9 Leak'/",
        'refresh_token := [REDACTED]/',
      ),
      (r'password=xpwd\u003d"Qzkleak" ok', 'password=[REDACTED] ok'),
      ('Authorization: Bearer token="Qzkleak"', 'Authorization: [REDACTED]'),
      ("Token balancepin='4821' ok", 'Token [REDACTED] ok'),
      ('Token balance ok', 'Token balance ok'),
    ]) {
      expect(EaPrivacy.scrubText(input), want, reason: q(input));
      // (The app pattern `Token [a-z]+` redacts `Token balance` on purpose.)
      for (final scrub in [
        device,
        if (!input.startsWith('Token ')) appDevice,
      ]) {
        expect(
          EaNormalize.cleanProps(
            {'plan': input},
            {'plan'},
            scrub,
            (_) => false,
          ).$1['plan'],
          want,
          reason: q(input),
        );
      }
    }
    // Item 3 for app-only keys on the device: the value stops before the
    // next secret pair, which keeps its own redaction; nothing leaks.
    for (final input in [
      'favcolor=x/token="Qzkleak"',
      'favcolor=x/nickname="Qzkleak"',
      'nickname=x\u200ftoken=Qzkleak ok',
      'favcolor=Bearer abc/nickname:Qzkleak',
    ]) {
      final out = appDevice(EaPrivacy.scrubText(input));
      expect(out, isNot(contains('Qzkleak')), reason: q(input));
      expect(appDevice(out), out, reason: q(input));
      expect(EaPrivacy.scrubText(out), out, reason: q(input));
    }
    expect(
      appDevice(EaPrivacy.scrubText('favcolor=x/token="Qzkleak"')),
      'favcolor=[REDACTED]/token="[REDACTED]"',
    );
    // Item 4: `=>` inside an element-key value is a mark, not the end.
    expect(
      EaPrivacy.normalizeElementKey("id/password=>'Qzkleak'"),
      isNot(contains('Qzkleak')),
    );
  });

  // The backend's D60 generator (`test/experience-unit.test.ts`, seed 0xd60),
  // ported: 3,000 chains of 2–4 pairs × 4 surfaces, on the pure port and on
  // the production path (device Redactor, default and app config).
  test(
    'D60 generated chains (seed 0xd60): no secret survives, fixed points',
    () {
      var seed = 0xd60;
      int u32(int x) => x & 0xFFFFFFFF;
      int imul(int a, int b) => (a.toSigned(32) * b.toSigned(32)).toSigned(32);
      double rand() {
        seed = (seed + 0x6d2b79f5).toSigned(32);
        var t = imul(seed ^ (u32(seed) >> 15), 1 | seed);
        t = (t + imul(t ^ (u32(t) >> 7), 61 | t)).toSigned(32) ^ t;
        return u32(t ^ (u32(t) >> 14)) / 4294967296;
      }

      T pick<T>(List<T> a) => a[(rand() * a.length).floor()];
      const names = [
        'password', 'pwd', 'token', 'secret', 'pin', 'otp', 'api_key', //
        'session_id', 'cvv', 'pin1234', 'refresh_token', 'mode', 'page',
        'Authorization',
      ];
      const seps = [
        '=', ':', '==', ': ', '=\u200f', ':=', '=>', '&#61;', '\uff1d', //
      ];
      const between = [
        '/', '=', ':', '>', ';', '\u200f', '\u2060', '/\u200b', ' ', '&', //
        ',', ' and ',
      ];
      final quoted = RegExp(r'''^\\?["']''');
      final plain = RegExp(r'^(?:mode|page)$');
      final bad = <String>[];
      var checks = 0;
      for (var i = 0; i < 3000; i++) {
        final secrets = <String>[];
        var x = pick(['', 'note ', 'x/']);
        var glued = false;
        final n = 2 + (rand() * 3).floor();
        for (var j = 0; j < n; j++) {
          final name = pick(names);
          final v = 'Qz${i}k${j}leak';
          if (!plain.hasMatch(name)) secrets.add(v);
          final value = pick([
            v,
            '"$v"',
            "'$v two'",
            '\\"$v\\"',
            'Bearer ${v}9x',
          ]);
          final glue = j > 0
              ? pick(quoted.hasMatch(value) ? [...between, '', ''] : between)
              : '';
          if (j > 0 && glue.isEmpty) glued = true;
          x += glue + name + pick(seps) + value;
        }
        final surfaces = <(String, String?)>[
          ('prop', EaPrivacy.scrubText(x)),
          ('label', EaPrivacy.safeLabel('Pay $x')),
          ('element', EaPrivacy.normalizeElementKey('id/$x')),
          ('screen', EaPrivacy.normalizeScreenKey('/a/$x')),
          for (final (k, scrub) in [
            ('default', device),
            ('app', appDevice),
          ]) ...[
            (
              'prop sent $k',
              EaNormalize.cleanProps(
                    {'plan': x},
                    {'plan'},
                    scrub,
                    (_) => false,
                  ).$1['plan']
                  as String?,
            ),
            ('label sent $k', EaNormalize.label('Pay $x', scrub)),
            ('screen sent $k', EaNormalize.screenKey('/a/$x', scrub)),
          ],
          ('element sent', EaNormalize.elementKey('id/$x')),
        ];
        for (final (surface, out) in surfaces) {
          checks++;
          // D60 is a text rule: a glued name is not a pair in keys (as in v7).
          if (out == null ||
              (glued &&
                  (surface.startsWith('element') ||
                      surface.startsWith('screen')))) {
            continue;
          }
          for (final v in secrets) {
            if (out.contains(v)) {
              bad.add('$surface keeps $v: ${q(x)} -> ${q(out)}');
            }
          }
          for (final m in after.allMatches(out)) {
            if (secrets.any((v) => m[1]!.contains(v))) {
              bad.add('$surface marker then value: ${q(x)} -> ${q(out)}');
            }
          }
        }
        final once = EaPrivacy.scrubText(x);
        if (EaPrivacy.scrubText(once) != once ||
            EaPrivacy.countRedactions('propertyValue', once) != 0) {
          bad.add('prop not a fixed point: ${q(x)}');
        }
      }
      expect(bad, isEmpty, reason: '${bad.length} of $checks');
      expect(checks, 3000 * 11);
    },
  );

  // ------------------------------------------------------------------ v9, D62

  String? sentProp(String v, String Function(String) scrub) =>
      EaNormalize.cleanProps(
            {'plan': v},
            {'plan'},
            scrub,
            (_) => false,
          ).$1['plan']
          as String?;

  test('D62 spec examples: scheme chain, gap P, boundary set (device step '
      'included)', () {
    for (final (input, want) in [
      // (a) the scheme chain
      (
        'Authorization: x mode=Bearer abc123def456',
        'Authorization: [REDACTED]',
      ),
      (
        'Authorization=abc mode=Bearer abc123def456',
        'Authorization=[REDACTED]',
      ),
      ('password=x/Bearer abc123def456', 'password=[REDACTED]'),
      (
        'note token=x Basic dXNlcjpwYXNz end',
        'note token=[REDACTED] Basic [REDACTED] end',
      ),
      (
        'Authorization: x mode=Bearer abc123def456 ok/token=Qzkleak',
        'Authorization: [REDACTED] ok/token=[REDACTED]',
      ),
      // (The spec's Redactor example; in Experience text the v7 password-like
      // token pass takes the whole value, as on the backend.)
      ('password2->Bearer v', '[REDACTED]'),
      // (b′) gap P
      ('password=("Qzkleak")', 'password=("[REDACTED]")'),
      ('{"password": ["Qzkleak"]}', '{"password": ["[REDACTED]"]}'),
      ('pwd:-"Qzkleak"', 'pwd:-"[REDACTED]"'),
      ('password=r"Qzkleak"', 'password=r"[REDACTED]"'),
      ("password=b'Qzkleak'", "password=b'[REDACTED]'"),
      ('token={"Qzkleak"}', 'token={"[REDACTED]"}'),
      ('password=([{"Qzkleak"}])', 'password=([{"[REDACTED]"}])'),
      ('api_key = U"Qzk leak" ok', 'api_key = U"[REDACTED]" ok'),
      ('password = @"Qzkleak"', 'password = @"[REDACTED]"'),
      (r'password=$"Qzkleak"', '[REDACTED]"'),
      ('secret=~"Qzk leak" ok', 'secret=~"[REDACTED]" ok'),
      ('mode=("dark")', 'mode=("dark")'),
      ('mode=@"dark"', 'mode=@"dark"'),
      ('password=,"next"', 'password=,"next"'),
      // (h) the boundary set, by code point
      (
        'password=abc|token = Qzkleak',
        'password=[REDACTED]|token = [REDACTED]',
      ),
      (
        'password=abc+token = Qzkleak',
        'password=[REDACTED]+token = [REDACTED]',
      ),
      (
        'password=abc#token = Qzkleak',
        'password=[REDACTED]#token = [REDACTED]',
      ),
      (
        'password=abc?token = Qzkleak',
        'password=[REDACTED]?token = [REDACTED]',
      ),
      (
        'password=abc\ttoken = Qzkleak',
        'password=[REDACTED]\ttoken = [REDACTED]',
      ),
      ('pin=Token abc1|PASSWD = Qzkleak', 'pin=[REDACTED]|PASSWD = [REDACTED]'),
      (
        'pwd=abc\u{1D173}api_key = Qzkleak',
        'pwd=[REDACTED]\u{1D173}api_key = [REDACTED]',
      ),
      (
        "'pwd'=abc\u{E0001}user.x-api-key&colon;'Qzkleak'",
        "'pwd'=[REDACTED]\u{E0001}user.x-api-key&colon;'[REDACTED]'",
      ),
      ('mode=a|b+c#d?e', 'mode=a|b+c#d?e'),
    ]) {
      expect(EaPrivacy.scrubText(input), want, reason: q(input));
      expect(sentProp(input, device), want, reason: q(input));
      expect(sentProp(input, appDevice), want, reason: q(input));
    }
    // Labels follow: these are now dropped.
    expect(EaPrivacy.safeLabel('Pay pwd=("Qzkleak")'), isNull);
    expect(EaPrivacy.safeLabel('Pay {"password": ["Qzkleak"]}'), isNull);
    expect(EaNormalize.label('Pay pwd=("Qzkleak")', device), isNull);
  });

  test('D62 b′: gap P for app extraKeys pairs (D54)', () {
    for (final (input, want) in [
      ('favcolor=@"bluesky"', 'favcolor=@"[REDACTED]"'),
      ('favcolor=("bluesky")', 'favcolor=("[REDACTED]")'),
      ('favcolor = r"blue sky" ok', 'favcolor = r"[REDACTED]" ok'),
      (r'favcolor=$\"bluesky\" ok', r'favcolor=$\"[REDACTED]\" ok'),
      ('note nickname: ~"Qzk leak" end', 'note nickname: ~"[REDACTED]" end'),
      // Without a prefix, the quoted value is replaced whole, as before.
      ('favcolor="bluesky"', 'favcolor=[REDACTED]'),
    ]) {
      expect(sentProp(input, appDevice), want, reason: q(input));
      expect(appDevice(want), want, reason: q(want));
    }
    // Default config: no app key, nothing changes.
    expect(sentProp('favcolor=@"bluesky"', device), 'favcolor=@"bluesky"');
    expect(
      sentProp('favcolor->bluesky ok', appDevice),
      'favcolor->[REDACTED] ok',
    );
    expect(
      sentProp('favcolor -> @"blue sky" ok', appDevice),
      'favcolor -> @"[REDACTED]" ok',
    );
  });

  // The backend's "D62 b generated" test, ported and widened (spec
  // acceptance): secret names × v7 separators × prefixes (including
  // `@ $ * ~ ! < + %` and combinations) × plain, single and escaped quotes,
  // on prop, sentence and label surfaces, the device step and app keys.
  test('D62 b generated: a quoted secret after a prefix never survives; '
      'results are fixed points', () {
    const names = [
      'password', 'pwd', 'token', 'secret', 'api_key', 'pin', 'otp', //
      'refresh_token', 'Authorization',
    ];
    const seps = ['=', ': ', ':', ' = ', '=>', '->', '\uff1d', '&#61;'];
    const pres = [
      '(', '[', '{', '-', '([', '[{', '({[', 'r', 'u', 'b', 'f', 'R', 'B', //
      '(r', '[u', '-b', '@', r'$', '*', '~', '!', '<', '+', '%', '@(',
      r'$@', '~r', '!b', '<{', '+[', '%u', '*f', '@\$~',
    ];
    const quotes = ['"', "'", r'\"'];
    final leaks = <String>[];
    var n = 0;
    void check(String surface, String v, String x, String? out) {
      if (out != null && out.contains(v)) leaks.add('$surface ${q(x)} -> $out');
    }

    for (final name in names) {
      for (final sep in seps) {
        for (final pre in pres) {
          for (final qt in quotes) {
            final v = 'Qz${n++}leakv';
            final closers = pre.replaceAll(RegExp('[^([{]'), '').length;
            final x = '$name$sep$pre$qt$v$qt${')]}'.substring(0, closers)} ok';
            final once = EaPrivacy.scrubText(x);
            check('prop', v, x, once);
            check('sentence', v, x, EaPrivacy.scrubText('note $x end'));
            check('label', v, x, EaPrivacy.safeLabel('Pay $x'));
            check('sent', v, x, sentProp(x, device));
            check('sent app', v, x, sentProp(x, appDevice));
            check('label sent', v, x, EaNormalize.label('Pay $x', device));
            if (EaPrivacy.scrubText(once) != once) {
              leaks.add('not a fixed point: ${q(x)}');
            }
            // App keys: the same shapes with an app-only name.
            final a = 'favcolor$sep$pre${qt}bluesky$qt ok';
            final ao = sentProp(a, appDevice);
            if (ao == null || ao.contains('bluesky') || appDevice(ao) != ao) {
              leaks.add('app ${q(a)} -> $ao');
            }
          }
        }
      }
    }
    expect(n, names.length * seps.length * pres.length * quotes.length);
    expect(leaks, isEmpty);
  });

  test('D62 f: the 1,024 cap (vectors and bounds)', () {
    expect(EaPrivacy.scrubText('1-' * 512), isNot('[REDACTED]'));
    expect(EaPrivacy.scrubText('${'1-' * 512}x'), '[REDACTED]');
    expect(EaPrivacy.scrubText('ok ' * 342), '[REDACTED]');
    expect(sentProp('x' * 1025, device), '[REDACTED]');
    expect(EaNormalize.label('Pay ${'x' * 1021}', device), '[REDACTED]');
  });
}

final _wordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);
