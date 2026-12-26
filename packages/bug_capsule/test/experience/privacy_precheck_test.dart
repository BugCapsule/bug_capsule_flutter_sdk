// EA-22l (D68 a): the prechecks only skip work. Every known-key rule
// alternative holds one of the precheck parts (derived from the patterns, so
// a drifted list fails here), `github_pat_` tokens are redacted on every
// surface, and the output with every precheck forced on is byte-identical.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

/// The literal prefixes every match of [re] starts with, one per path
/// (group alternatives expanded); a path stops at the first class,
/// quantifier or escape that is not a literal.
List<String> literalPrefixes(String re) => [
  for (final alt in _splitTop(re)) ..._seq(alt).$1,
];

(List<String>, bool) _seq(String re) {
  var acc = <String>[''];
  var i = 0;
  while (i < re.length) {
    final c = re[i];
    if (c == '^' || c == r'$') {
      i++;
      continue;
    }
    if (c == '(') {
      final j = _close(re, i);
      final body = re.substring(re.startsWith('(?:', i) ? i + 3 : i + 1, j);
      final alts = [for (final a in _splitTop(body)) _seq(a)];
      final next = <String>[
        for (final a in acc)
          for (final (pre, _) in alts)
            for (final p in pre) '$a$p',
      ];
      final complete = alts.every((a) => a.$2);
      i = j + 1;
      if (i < re.length && '?*+{'.contains(re[i])) return (acc, false);
      acc = next;
      if (!complete) return (acc, false);
      continue;
    }
    String lit;
    if (c == r'\') {
      final n = re[i + 1];
      if (n == 'b') {
        i += 2;
        continue;
      }
      if (!'._-/'.contains(n)) return (acc, false);
      lit = n;
      i += 2;
    } else if (c == '[' || c == '.') {
      return (acc, false);
    } else {
      lit = c;
      i++;
    }
    if (i < re.length && '?*+{'.contains(re[i])) return (acc, false);
    acc = [for (final a in acc) '$a$lit'];
  }
  return (acc, true);
}

int _close(String re, int open) {
  var depth = 0;
  var inClass = false;
  for (var i = open; i < re.length; i++) {
    final c = re[i];
    if (c == r'\') {
      i++;
    } else if (inClass) {
      if (c == ']') inClass = false;
    } else if (c == '[') {
      inClass = true;
    } else if (c == '(') {
      depth++;
    } else if (c == ')' && --depth == 0) {
      return i;
    }
  }
  throw StateError('unbalanced: $re');
}

List<String> _splitTop(String re) {
  final out = <String>[];
  var depth = 0;
  var inClass = false;
  var from = 0;
  for (var i = 0; i < re.length; i++) {
    final c = re[i];
    if (c == r'\') {
      i++;
    } else if (inClass) {
      if (c == ']') inClass = false;
    } else if (c == '[') {
      inClass = true;
    } else if (c == '(') {
      depth++;
    } else if (c == ')') {
      depth--;
    } else if (c == '|' && depth == 0) {
      out.add(re.substring(from, i));
      from = i + 1;
    }
  }
  out.add(re.substring(from));
  return out;
}

/// The prefixes of [re] that hold none of [parts].
List<String> uncovered(String re, List<String> parts) => [
  for (final p in literalPrefixes(re))
    if (p.isEmpty || !parts.any(p.contains)) p,
];

void main() {
  final core = Redactor();

  group('known-key prechecks (D68 a)', () {
    test('every known-key alternative holds a precheck part', () {
      final shared = EaPrivacy.knownKeysPattern.pattern;
      final prefixes = literalPrefixes(shared);
      expect(prefixes, contains('github_pat_'));
      expect(prefixes, contains('sk_live_'));
      expect(prefixes.length, greaterThanOrEqualTo(12));
      expect(uncovered(shared, EaPrivacy.knownKeyParts), isEmpty);
      final device = RedactorPrechecks.knownKeysPattern.pattern;
      expect(literalPrefixes(device), contains('AKIA'));
      expect(uncovered(device, RedactorPrechecks.knownKeyParts), isEmpty);
    });

    test('the whole-token key prefixes are covered too', () {
      final rules = [
        for (final r in EaPrivacy.tokenPatterns)
          if (r.pattern.contains('AKIA')) r.pattern,
      ];
      expect(rules, hasLength(1));
      expect(literalPrefixes(rules.single), contains('github_pat'));
      expect(uncovered(rules.single, EaPrivacy.knownKeyParts), isEmpty);
    });

    test('a list without github_pat fails the check (B-2)', () {
      final drifted = [
        for (final p in EaPrivacy.knownKeyParts)
          if (p != 'github_pat') p,
      ];
      expect(uncovered(EaPrivacy.knownKeysPattern.pattern, drifted), [
        'github_pat_',
      ]);
    });
  });

  group('github_pat tokens are redacted on every surface (B-2)', () {
    const pat = 'github_pat_qypat_aaaaaaaaaaaaaaaaaaaaaaa';
    const real =
        'github_pat_11ABCDEFG0qaPatleak0123456789_abcdefghijklmnopqrstuvwxyz0123';

    test('props, screens, element keys and labels', () {
      final (props, _) = EaNormalize.cleanProps(
        {'plan': 'ref=$pat', 'note': 'my token is $real'},
        {'plan', 'note'},
        core.scrubTextAfterShared,
        core.isSensitiveKey,
      );
      expect(props['plan'], 'ref=[REDACTED]');
      expect(props['note'], isNot(contains('qaPatleak')));
      expect(props['note'], contains('[REDACTED]'));
      final screen = EaNormalize.screenKey(
        '/x/PAT $real',
        core.scrubTextAfterShared,
      )!;
      expect(screen, isNot(contains('qaPatleak')));
      final key = EaNormalize.elementKey('id/$real')!;
      expect(key, isNot(contains('qaPatleak')));
      final label = EaNormalize.label('PAT $real', core.scrubTextAfterShared);
      expect(label ?? '', isNot(contains('qaPatleak')));
      expect(EaPrivacy.scrubText('PAT $real.'), 'PAT [REDACTED].');
    });
  });

  group('precheck on and off give byte-identical output (D68 a)', () {
    List<String> surfaces(String v) {
      final (props, _) = EaNormalize.cleanProps(
        {'plan': v},
        {'plan'},
        core.scrubTextAfterShared,
        core.isSensitiveKey,
      );
      return [
        jsonEncode(props),
        '${EaNormalize.screenKey(v, core.scrubTextAfterShared)}',
        '${EaNormalize.elementKey('id/$v')}',
        '${EaNormalize.label(v, core.scrubTextAfterShared)}',
        core.scrubTextAfterShared(v),
        EaPrivacy.scrubText(v, 1024),
      ];
    }

    void same(Iterable<String> inputs) {
      var n = 0;
      for (final v in inputs) {
        EaPrivacy.debugNoPrechecks = false;
        final on = surfaces(v);
        EaPrivacy.debugNoPrechecks = true;
        try {
          expect(surfaces(v), on, reason: jsonEncode(v));
        } finally {
          EaPrivacy.debugNoPrechecks = false;
        }
        n++;
      }
      // ignore: avoid_print
      print('precheck differential: $n inputs');
    }

    test('vector inputs', () {
      final doc =
          jsonDecode(
                File(
                  'test/fixtures/experience/privacy-vectors.json',
                ).readAsStringSync(),
              )
              as Map<String, Object?>;
      final inputs = <String>{};
      void walk(Object? o) {
        if (o is String && o.length <= 2048) inputs.add(o);
        if (o is List) o.forEach(walk);
        if (o is Map) o.values.forEach(walk);
      }

      walk(doc);
      expect(inputs.length, greaterThan(500));
      same(inputs);
    });

    test('generated text around every precheck part', () {
      final atoms = [
        'github_pat_', 'ghp_', 'gho_', 'bct_', 'bcsdk.v1.', 'xoxb-', 'AKIA', //
        'sk-', 'sk_live_', 'rk_test_', 'pk_live_', 'whsec_', 'AIza', 'eyJ',
        'a' * 22,
        'A1' * 9,
        '0123456789',
        '4111 1111 1111 1111',
        '+44 20 7946 0958',
        'password', 'token', 'Bearer ', 'Authorization: ', 'otp ', 'pin=',
        'cvv: ', 'code is ', 'secret_', 'x@y.co', '://u:p@h', '%3D', '%25',
        '=', ':', '>', '->', '＝', '"', "'", ' ', '/', '\u00ad', '\u200b',
        'ſ', '\u212a', 'é', '😀', '[REDACTED]', ':redacted', 'ok',
      ];
      final r = Random(0x68a);
      same([
        for (var n = 0; n < 1500; n++)
          [
            for (var i = 0; i < 1 + r.nextInt(14); i++)
              atoms[r.nextInt(atoms.length)],
          ].join(),
      ]);
    });
  });

  // EA-22m (D68 a, QA EA-34b R-1): every word and threshold a precheck uses
  // is checked against the rule it guards, so a drifted list or a changed
  // number fails here (the model is Android's
  // `everyPrecheckWordReachesItsRule`).
  group('every precheck word and threshold reaches its rule (D68 a)', () {
    List<String> surfaces(String v) {
      final (props, _) = EaNormalize.cleanProps(
        {'plan': v},
        {'plan'},
        core.scrubTextAfterShared,
        core.isSensitiveKey,
      );
      return [
        jsonEncode(props),
        '${EaNormalize.screenKey(v, core.scrubTextAfterShared)}',
        '${EaNormalize.label(v, core.scrubTextAfterShared)}',
        core.scrubTextAfterShared(v),
        EaPrivacy.scrubText(v, 1024),
      ];
    }

    T off<T>(T Function() f) {
      EaPrivacy.debugNoPrechecks = true;
      try {
        return f();
      } finally {
        EaPrivacy.debugNoPrechecks = false;
      }
    }

    /// [v] is changed by the rules, and identically with every precheck on.
    void reaches(String v, {bool device = false}) {
      final want = off(() => surfaces(v));
      expect(surfaces(v), want, reason: 'precheck skipped ${jsonEncode(v)}');
      final changed = device ? want[3] : want[4];
      expect(changed, isNot(v), reason: 'no rule changes ${jsonEncode(v)}');
    }

    // The words of each rule: its first word alternation (the head every
    // match starts with), or for the auth context rule (whose alternation is
    // a lookahead) its header name.
    List<String> ruleWords(RegExp rule) {
      final m = RegExp(
        r'\((?:\?:)?((?:[a-z_]+\|)+[a-z_]+)\)',
      ).firstMatch(rule.pattern);
      if (m != null && m.start < 24) return m[1]!.split('|');
      expect(rule.pattern, contains('authorization'));
      return ['authorization'];
    }

    String sample(int rule, String w) => switch (rule) {
      0 => 'note $w abcdefgh12345 end',
      1 => 'note $w: abcdefgh12345 end',
      2 => 'my $w-abc123 ok',
      _ => 'my $w 1234 ok',
    };

    test('each rule word is in its precheck list', () {
      final checks = EaPrivacy.wordPrechecks;
      expect(checks, hasLength(4));
      final all = <String>[];
      for (final (rule, words) in checks) {
        final ws = ruleWords(rule);
        expect(ws, isNotEmpty);
        all.addAll(ws);
        for (final w in ws) {
          expect(
            words.where(w.contains),
            isNotEmpty,
            reason: '"$w" of ${rule.pattern} has no precheck word',
          );
        }
        // Each precheck word must be one a match holds; a word of no rule
        // would only cost scans.
        for (final w in words) {
          expect(ws.where((r) => r.contains(w)), isNotEmpty, reason: w);
        }
      }
      expect(
        all,
        containsAll(['apikey', 'digest', 'privatekey', 'cvc', 'api_key']),
      );
    });

    test('each rule word reaches its rule in every casing', () {
      var n = 0;
      final checks = EaPrivacy.wordPrechecks;
      for (var i = 0; i < checks.length; i++) {
        for (final w in ruleWords(checks[i].$1)) {
          final title = '${w[0].toUpperCase()}${w.substring(1)}';
          for (final c in [w, w.toUpperCase(), title]) {
            // ASCII text takes the word list; text with a non-ASCII unit
            // takes the regex.
            for (final v in [sample(i, c), 'é ${sample(i, c)}']) {
              reaches(v);
              n++;
            }
          }
        }
      }
      expect(n, greaterThanOrEqualTo(6 * 19));
    });

    test('QA EA-34b drift probes are redacted', () {
      expect(
        EaPrivacy.scrubText('note apikey abcdefgh12345 end', 1024),
        'note apikey [REDACTED] end',
      );
      expect(
        EaPrivacy.scrubText('Digest abcdefgh12345', 1024),
        'Digest [REDACTED]',
      );
      expect(
        EaPrivacy.scrubText('my privatekey-abc123 ok', 1024),
        'my [REDACTED] ok',
      );
      expect(EaPrivacy.scrubText('cvc 1234', 1024), 'cvc [REDACTED]');
    });

    // Every string of up to [max] units over [alphabet].
    Iterable<String> strings(List<String> alphabet, int max) sync* {
      var level = [''];
      for (var n = 1; n <= max; n++) {
        level = [
          for (final p in level)
            for (final c in alphabet) '$p$c',
        ];
        yield* level;
      }
    }

    test('the shortest secret token is minSecretUnits long', () {
      const min = EaPrivacy.minSecretUnits;
      // `a@b.c`: no rule takes fewer units.
      const shortest = 'a@b.c';
      expect(off(() => EaPrivacy.isSecretToken(shortest)), isTrue);
      expect(shortest.length, min);
      final shorter = [
        ...strings(['a', 'A', '1', '@', '.', '!', '_', '-', 'é'], min - 1),
        'gh_x',
        'sk-1',
        'eyJa',
        'P@s1',
        'Ab1!',
        'AKIA',
        'a@b.',
      ];
      final hits = off(
        () => [
          for (final t in shorter)
            if (t.length < min && EaPrivacy.isSecretToken(t)) t,
        ],
      );
      expect(hits, isEmpty);
      // The token step's own precheck uses the same number: a 5-unit token
      // alone in text is redacted with every precheck on.
      reaches('x $shortest y');
      reaches('$shortest/ok');
    });

    test('the shortest value a device rule changes is minTextUnits long', () {
      const min = RedactorPrechecks.minTextUnits;
      const shortest = 'pin:1';
      expect(shortest.length, min);
      expect(off(() => core.scrubTextAfterShared(shortest)), isNot(shortest));
      reaches(shortest, device: true);
      reaches('otp=1', device: true);
      final shorter = [
        ...strings(['p', 'w', 'x', '1', ':', '=', '>', '"'], min - 1),
        'pw:1',
        'pw=1',
        'pin:',
        'pw>1',
        '"p":',
        'eyJ1',
      ];
      final hits = off(
        () => [
          for (final t in shorter)
            if (t.length < min && core.scrubTextAfterShared(t) != t) t,
        ],
      );
      expect(hits, isEmpty);
    });

    test('each single-part gate reaches its rule', () {
      const jwt = 'eyJhbGciOi.eyJzdWIiOi.c2lnbmF0dXJl';
      // One value per precheck part; each is redacted, and identically
      // with every precheck on.
      for (final v in [
        'id%3D4111111111111111 ok', // %
        'card 4111 1111 1111 1111 ok', // digit (spaced card)
        'card ٤١١١١١١١١١١١١١١١ ok', // non-ASCII digit
        'call +44 20 7946 0958 now', // +
        'mail ada@example.com now', // @
        'go https://ada:hunter22@host/x', // ://
        'jwt $jwt end', // eyJ
        'pin: 1234', // :
        'pin=1234', // =
        'pin => 1234', // >
        'pwd=ab', // = (a pair only the pair rule takes)
        'ssn => 12', // >
        'pwd->ab', // >
        '-eyJabcde.fghij.klmno', // eyJ (the token step would take the -)
        // A value glued to a marker: only the pair rule takes it.
        'password=[REDACTED]x', // =
        'password->[REDACTED]x', // >
        'password: [REDACTED]x', // :
        'otp=1 a@b.c', // adjacent markers
      ]) {
        reaches(v);
      }
      for (final v in [
        'session $jwt', // eyJ
        '{"password": "hunter22"}', // "
        "{'password': 'hunter22'}", // '
        'password=hunter22', // =
        'password＝hunter22', // fullwidth =
        'password => hunter22', // >
        'password: hunter22', // :
        'card 4111111111111111 ok', // digit
        'otp=1 pin=2', // adjacent markers
      ]) {
        reaches(v, device: true);
      }
    });

    test('the digit prechecks accept every digit their rules take', () {
      final ascii = RegExp('[0-9]');
      final any = RegExp(r'[0-9]|\p{Nd}', unicode: true);
      var digits = 0;
      for (var u = 0; u <= 0xFFFF; u++) {
        final ch = String.fromCharCode(u);
        final t = 'x${ch}y';
        if (ascii.hasMatch(ch)) {
          expect(EaPrivacy.digitPrecheck(t), isTrue, reason: ch);
          expect(RedactorPrechecks.digitPrecheck(t), isTrue, reason: ch);
        }
        if (any.hasMatch(ch)) {
          digits++;
          expect(EaPrivacy.anyDigitPrecheck(t), isTrue, reason: '$u');
        }
      }
      expect(digits, greaterThan(300));
      expect(EaPrivacy.digitPrecheck('no digits'), isFalse);
      expect(RedactorPrechecks.digitPrecheck('no digits'), isFalse);
    });
  });

  // EA-22n (QA EA-35 R-A2, R-F1): the card bounds, the JWT lead and the
  // fold helper's ASCII limit are pinned to the rules they guard.
  group('card bounds, JWT lead and fold limit are pinned (D68 a)', () {
    /// A Luhn-valid number of [n] digits starting with 4.
    String luhnOf(int n, int seed) {
      final r = Random(seed);
      final d = [4, for (var i = 1; i < n - 1; i++) r.nextInt(10)];
      for (var check = 0; check < 10; check++) {
        final s = [...d, check].join();
        if (EaPrivacy.luhn(s)) return s;
      }
      throw StateError('no check digit');
    }

    test('cardSpans takes 13 to 19 digits, no fewer and no more', () {
      for (var n = 11; n <= 21; n++) {
        for (var seed = 0; seed < 20; seed++) {
          final card = luhnOf(n, seed);
          final spans = EaPrivacy.cardSpans('x $card y');
          final want = n >= 13 && n <= 19;
          expect(spans, want ? [(2, 2 + n)] : isEmpty, reason: '$n $card');
        }
      }
    });

    test('13- and 19-digit cards never reach a surface', () {
      for (final n in [13, 19]) {
        for (var seed = 0; seed < 10; seed++) {
          final card = luhnOf(n, seed);
          final spaced = [
            for (var i = 0; i < n; i += 4)
              card.substring(i, i + 4 > n ? n : i + 4),
          ];
          for (final v in [
            card,
            'x$card',
            'card $card ok',
            spaced.join(' '),
            spaced.join('%20'),
            spaced.join('-'),
          ]) {
            final (props, _) = EaNormalize.cleanProps(
              {'plan': v},
              {'plan'},
              core.scrubTextAfterShared,
              core.isSensitiveKey,
            );
            final out = [
              jsonEncode(props),
              '${EaNormalize.label(v, core.scrubTextAfterShared)}',
              EaPrivacy.scrubText(v, 1024),
              '${EaNormalize.screenKey('/pay/$v', core.scrubTextAfterShared)}',
              '${EaNormalize.elementKey('id/$v')}',
            ];
            for (final o in out) {
              expect(
                o.replaceAll(RegExp('[^0-9]'), ''),
                isNot(contains(card.substring(0, 12))),
                reason: '$n ${jsonEncode(v)} -> $o',
              );
            }
          }
        }
      }
    });

    test('literalLead stops before a quantified letter and any class', () {
      expect(EaPrivacy.literalLead(r'\beyJ[A-Za-z0-9_-]{5,}\.'), 'eyJ');
      expect(EaPrivacy.literalLead(r'^xyz?w'), 'xy');
      expect(EaPrivacy.literalLead(r'\bab+c'), 'a');
      expect(EaPrivacy.literalLead(r'ab{2}'), 'a');
      expect(EaPrivacy.literalLead(r'a*'), '');
      expect(EaPrivacy.literalLead(r'[a-z]x'), '');
    });

    test('the JWT precheck is the rule lead, and the lead is eyJ', () {
      for (final (rule, lead) in [
        (EaPrivacy.jwtPattern, EaPrivacy.jwtLead),
        (RedactorPrechecks.jwtPattern, RedactorPrechecks.jwtLead),
      ]) {
        expect(lead, 'eyJ');
        expect(literalPrefixes(rule.pattern), ['eyJ']);
      }
      const jwt = 'eyJhbGciOi.eyJzdWIiOi.c2lnbmF0dXJl';
      expect(EaPrivacy.scrubText('note $jwt end', 1024), 'note [REDACTED] end');
      expect(core.scrubTextAfterShared('s $jwt'), 's [REDACTED]');
      // `eyK…` is not a JWT (backend rule): kept with prechecks on and off.
      const notJwt = 'note eyKhbGciOi.eyKzdWIiOi.c2lnbmF0dXJl end';
      for (final nopre in [false, true]) {
        EaPrivacy.debugNoPrechecks = nopre;
        try {
          expect(core.scrubTextAfterShared(notJwt), notJwt);
          expect(
            EaPrivacy.scrubText(notJwt, 1024),
            isNot('note [REDACTED] end'),
          );
        } finally {
          EaPrivacy.debugNoPrechecks = false;
        }
      }
    });

    test('every non-ASCII unit that folds to a rule letter takes the '
        'regex path of the word precheck', () {
      // The units the case-insensitive rules fold onto an ASCII letter
      // (`ſ` → s, `K` → k): text holding one must not take the ASCII word
      // list, which would miss `baſic`.
      final folds = <int, String>{};
      for (var u = 0x80; u <= 0xFFFF; u++) {
        final ch = String.fromCharCode(u);
        for (var a = 0x61; a <= 0x7A; a++) {
          final l = String.fromCharCode(a);
          if (RegExp(l, caseSensitive: false, unicode: true).hasMatch(ch)) {
            folds[u] = l;
          }
        }
      }
      expect(folds.keys, containsAll([0x17F, 0x212A]));
      var n = 0;
      final checks = EaPrivacy.wordPrechecks;
      for (var i = 0; i < checks.length; i++) {
        final (rule, words) = checks[i];
        for (final w in words) {
          for (final MapEntry(key: u, value: l) in folds.entries) {
            final at = w.indexOf(l);
            if (at < 0) continue;
            final spelled =
                '${w.substring(0, at)}${String.fromCharCode(u)}'
                '${w.substring(at + 1)}';
            final v = switch (i) {
              0 => 'note $spelled abcdefgh12345 end',
              1 => 'note $spelled: abcdefgh12345 end',
              2 => 'my $spelled-abc123 ok',
              _ => 'my $spelled 1234 ok',
            };
            if (!rule.hasMatch(v)) continue;
            EaPrivacy.debugNoPrechecks = true;
            final off = EaPrivacy.scrubText(v, 1024);
            EaPrivacy.debugNoPrechecks = false;
            expect(EaPrivacy.scrubText(v, 1024), off, reason: v);
            expect(off, isNot(v), reason: v);
            n++;
          }
        }
      }
      // `baſic`, `digeſt`, `toKen`, `apiKey` (the scheme rule folds with
      // Unicode case; the named and code rules fold ASCII only).
      expect(n, greaterThanOrEqualTo(4));
    });
  });

  // EA-22n (D70 b, R-F3): the rewritten patterns and the trims take exactly
  // what the ones they replaced took.
  group('EA-22n rewrites match what they replaced', () {
    test(
      'one class per unit equals the old alternations, every code point',
      () {
        final pairs = [
          (r'^(?:[^\S\n]|\p{Cf})$', r'^(?:(?!\n)[\s\p{Cf}])$'),
          (r'^(?:\s|\p{Cf})$', r'^[\s\p{Cf}]$'),
          (r'''^(?:[\s\\"']|\p{Cf})$''', r'''^[\s\\"'\p{Cf}]$'''),
        ];
        final both = <int>[];
        final ws = RegExp(r'^\s$');
        final cf = RegExp(r'^\p{Cf}$', unicode: true);
        for (var u = 0; u <= 0x10FFFF; u++) {
          if (u >= 0xD800 && u <= 0xDFFF) continue;
          final ch = String.fromCharCode(u);
          for (final (a, b) in pairs) {
            final x = RegExp(a, unicode: true).hasMatch(ch);
            final y = RegExp(b, unicode: true).hasMatch(ch);
            if (x != y) fail('U+${u.toRadixString(16)}: $a $x, $b $y');
          }
          if (ws.hasMatch(ch) && cf.hasMatch(ch)) both.add(u);
          // The trims' predicate is Dart RegExp `\s`.
          if (u <= 0xFFFF && EaPrivacy.isRegExpSpace(u) != ws.hasMatch(ch)) {
            fail('isRegExpSpace U+${u.toRadixString(16)}');
          }
        }
        // U+FEFF is the one unit in both classes (the D70 trigger).
        expect(both, [0xFEFF]);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );

    test('a newline is not a lead unit (the class keeps `(?!\\n)`)', () {
      // `password:/x` takes the next segment (D58 b) only across spaces and
      // format units; across a newline it does not.
      expect(EaNormalize.elementKey('password:\n/x'), 'password:\n/x');
      expect(EaNormalize.elementKey('password: /x'), 'password: /:redacted');
      // A device pair head (an app extra key) does not span a newline.
      final app = Redactor(extraKeys: {'nickname'});
      expect(app.scrubTextAfterShared('nickname\n=bob'), 'nickname\n=bob');
      expect(app.scrubTextAfterShared('nickname\n->bob'), 'nickname\n->bob');
      expect(app.scrubTextAfterShared('nickname =bob'), 'nickname =[REDACTED]');
    });

    test('screen keys trim Dart `\\s` only; element keys also U+180E and '
        'U+200B', () {
      // A U+200B or U+180E before a URL is not trimmed from a screen key,
      // so the key is not URL-shaped (the backend's JS trim does the same).
      expect(
        EaPrivacy.normalizeScreenKey('\u200bhttps://h/', 'native'),
        'https:/h',
      );
      expect(
        EaPrivacy.normalizeScreenKey('\u180ehttps://h/:id#h', 'native'),
        'https:/h/:id#h',
      );
      expect(
        EaPrivacy.normalizeScreenKey(' \uFEFFhttps://h/x ', 'native'),
        '/x',
      );
      expect(
        EaPrivacy.normalizeElementKey('\u200b\u180e id/pay \u200b'),
        'id/pay',
      );
    });

    test('the marker-only rule and the trims equal the old regexes', () {
      final oldOnly = RegExp(
        r'^[^\p{L}\p{N}]*(?:(?::redacted|\[REDACTED\]|REDACTED)[^\p{L}\p{N}]*)*$',
        unicode: true,
      );
      final newOnly = RegExp(
        r'^[^\p{L}\p{N}]*(?:(?:REDACTED|(?<=:)redacted)[^\p{L}\p{N}]*)*$',
        unicode: true,
      );
      final jsTrim = RegExp(r'^\s+|\s+$');
      final edge = RegExp('^[\\s\u180e\u200b]+|[\\s\u180e\u200b]+\$');
      final trailing = RegExp('[\\s\u180e\u200b]+\$');
      final atoms = [
        '[REDACTED]',
        ':redacted',
        'REDACTED',
        'redacted',
        '[',
        ']',
        ':',
        ' ',
        '\uFEFF',
        '\u200b',
        '\u180e',
        '\n',
        '\u3000',
        'x',
        '1',
        'é',
        '/',
        '-',
        'R',
        'EDACTED',
        '\u00a0',
        '\t',
      ];
      final r = Random(0x22e);
      for (var k = 0; k < 20000; k++) {
        final v = [
          for (var i = 0; i < r.nextInt(7); i++) atoms[r.nextInt(atoms.length)],
        ].join();
        expect(newOnly.hasMatch(v), oldOnly.hasMatch(v), reason: jsonEncode(v));
        expect(EaPrivacy.trimScreenEdges(v), v.replaceAll(jsTrim, ''));
        expect(EaPrivacy.trimElementEdges(v), v.replaceAll(edge, ''));
        expect(EaPrivacy.trimElementEnd(v), v.replaceAll(trailing, ''));
      }
    });
  });
}
