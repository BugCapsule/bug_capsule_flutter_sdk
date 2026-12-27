// EA-22o (D72, D73): no scrub rule tries every split of one run between two
// adjacent quantifiers. Each rewrite is compared with the rule it replaces on
// generated text (same matches, groups and results), and every surface costs
// at most 10 ms per value on the shapes that used to be slow at the
// 1,024-unit cap (before EA-22o: 0.9 s for `proxy-authorization` + 1,000
// U+FEFF + `=x`, 60 ms for `pin` + space runs, 35 ms for `a@b` + dots + `@`,
// 14 ms for `a:` + `\u00ad\ufeff` runs + `"`).
import 'dart:convert';
import 'dart:math';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

/// The best of up to [runs] runs of [f], in ms; a run under 2 ms ends early.
double bestMs(void Function() f, [int runs = 3]) {
  var best = double.infinity;
  for (var i = 0; i < runs; i++) {
    final sw = Stopwatch()..start();
    f();
    final ms = sw.elapsedMicroseconds / 1000;
    if (ms < best) best = ms;
    if (best < 2) break;
  }
  return best;
}

/// Every string of up to [max] parts from [parts], after each of [heads].
Iterable<String> words(List<String> heads, List<String> parts, int max) sync* {
  Iterable<String> grow(String s, int left) sync* {
    yield s;
    if (left == 0) return;
    for (final p in parts) {
      yield* grow('$s$p', left - 1);
    }
  }

  for (final h in heads) {
    yield* grow(h, max);
  }
}

/// [n] seeded strings of 4–12 parts after one of [heads].
Iterable<String> sampled(
  List<String> heads,
  List<String> parts,
  int n,
  int seed,
) sync* {
  final r = Random(seed);
  for (var i = 0; i < n; i++) {
    final sb = StringBuffer(heads[r.nextInt(heads.length)]);
    final len = 4 + r.nextInt(9);
    for (var k = 0; k < len; k++) {
      sb.write(parts[r.nextInt(parts.length)]);
      // Sometimes a second head, so matches follow each other.
      if (r.nextInt(16) == 0) sb.write(heads[r.nextInt(heads.length)]);
    }
    yield sb.toString();
  }
}

List<Object?> shape(Match m) => [
  m.start,
  m.end,
  for (var g = 0; g <= m.groupCount; g++) m[g],
];

void main() {
  group('Authorization heads match as the regexes (D72, D73 F-1/F-2)', () {
    const heads = [
      'authorization',
      'Authorization',
      'proxy-authorization',
      'xauthorization',
      'a authorization',
      'AUTHORIZATION',
      'x=Authorization',
    ];
    const parts = [
      ' ', '\n', '\t', '\uFEFF', '"', "'", r'\', ']', '[', ':', '=', ',', //
      '>', '-', '/', 'x', 'redacted', ':redacted', 'REDACTED]', 'Bearer',
      '=>', '->', '1', 'é', '\u{1F600}', 'token', '&', ';', '}', 'ſ',
      ':REDACTED', '[REDACTED]',
    ];
    for (final key in [true, false]) {
      final re = key
          ? EaPrivacy.keyAuthorizationPattern
          : EaPrivacy.authContextPattern;
      test(key ? 'key rule' : 'text rule', () {
        var n = 0;
        void check(String s) {
          n++;
          final want = [for (final m in re.allMatches(s)) shape(m)];
          final got = [
            for (final m in EaPrivacy.authHeadMatches(s, key: key)) shape(m),
          ];
          if (jsonEncode(got) != jsonEncode(want)) {
            fail(
              '${jsonEncode(s)}\n got  ${jsonEncode(got)}\n want '
              '${jsonEncode(want)}',
            );
          }
        }

        words(heads, parts, 3).forEach(check);
        sampled(heads, parts, 30000, key ? 1 : 2).forEach(check);
        expect(n, greaterThan(250000));
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('the text rule pattern is unchanged', () {
      expect(
        EaPrivacy.authContextPattern.pattern,
        startsWith(
          r'''\b((?:proxy-)?authorization["'\\\]]*\s*(?:[:=,]|=>|->)?\s*["'\\[]*)(?!REDACTED\])(?:([A-Za-z][A-Za-z0-9-]*)\s+)?(?!REDACTED\]|=|(?:bearer|basic|token|digest|apikey|(?:proxy-)?authorization)\b)([A-Za-z0-9._~+/=-]+[^\s"'&,;}]*)((?<==)''',
        ),
      );
    });
  });

  test(
    'pair runs and their marks are read in place as the regex (D73 F-3)',
    () {
      const parts = [
        'a', 'password', '\u00ad', '\uFEFF', '\u200b', ':', '=', '"', "'", //
        '->', '=>', '&#61;', ' ', '[x]', '/', '>', '\u{E0001}', 'é', '-',
        ':redacted', r'\u003d', '\n', '：', '&', ']', '[',
      ];
      var heads = 0;
      void check(String s) {
        for (var e = 0; e <= s.length; e++) {
          final m = EaPrivacy.pairRunPattern.matchAsPrefix(s, e);
          if (m != null) expect(EaPrivacy.pairRunEnd(s, e), m.end, reason: s);
        }
        for (var i = 0; i <= s.length; i++) {
          final h = EaPrivacy.nextPairHead(s, i);
          if (h == null) break;
          heads++;
          expect(EaPrivacy.headMarkEnd(h), EaPrivacy.markEnd(h[3]!), reason: s);
          i = h.start;
        }
      }

      words(['', 'a'], parts, 3).forEach(check);
      sampled(['', 'a', 'pin', 'x='], parts, 20000, 3).forEach(check);
      expect(heads, greaterThan(10000));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('a semantic key prefix is kept only before a lone colon (the run '
      'is read in place)', () {
    // `key:`, `id:` … stay in keys (a label, not a pair); any longer
    // separator run after a secret name still hides the value.
    const want = {
      'key:=abc': 'key:=:redacted',
      'id/key::abc': 'id/key:::redacted',
      'key: abc': 'key::redacted',
      'key:\u200babc': 'key::redacted',
      'key:\u200b=abc': 'key:\u200b=:redacted',
      'key:->abc': 'key:->:redacted',
      'key:"abc"': 'key::redacted',
      'secret:=abcdef': 'secret:=:redacted',
      'type:=x': 'type:=x',
    };
    for (final MapEntry(:key, :value) in want.entries) {
      expect(EaNormalize.elementKey(key), value, reason: key);
    }
    expect(
      EaPrivacy.normalizeScreenKey('/a/key:=abc/b'),
      '/a/key:=:redacted/b',
    );
    expect(EaPrivacy.normalizeScreenKey('/a/key: abc/b'), '/a/key::redacted/b');
  });

  test('text pairs match as the regex, every group (D72: a key times its '
      'run)', () {
    const parts = [
      'a', 'Z', '7', '_', '.', '-', 'token', 'password', ':', '=', '->', //
      '=>', '"', "'", r'\', r'\"', ' ', '\uFEFF', '\u2028', '\u00ad', '\n',
      '&', ',', ';', '}', '>', 'x', '[REDACTED]', 'r"', '(', 'é', '😀',
    ];
    final long = ['k' * 70, 'a-' * 40, '.' * 66, '_' * 130];
    var n = 0;
    void check(String s) {
      for (var from = 0; from <= s.length; from++) {
        n++;
        final want = EaPrivacy.pairPattern.allMatches(s, from).firstOrNull;
        final got = EaPrivacy.nextPair(s, from);
        expect(
          got == null ? null : shape(got),
          want == null ? null : shape(want),
          reason: jsonEncode(s),
        );
        if (want == null) break;
        from = want.start;
      }
    }

    words(['', 'k', 'password'], parts, 3).forEach(check);
    sampled(['', 'token', ...long], parts, 20000, 5).forEach(check);
    expect(n, greaterThan(50000));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('code-word and email rules match as before (D72, D73 F-4)', () {
    final legacyNamed = RegExp(
      r'\b(?:otp|pin|cvv|cvc|code|passcode)\s*[:=#]?\s*[0-9]{3,8}\b',
      caseSensitive: false,
    );
    final legacyPair = RegExp(
      r'\b(otp|pin|cvv|cvc|code|passcode)((?:\s+(?:is|was|are))?\s*[:=#]?\s*)[0-9]{3,8}\b',
      caseSensitive: false,
    );
    final legacyEmail = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
    final pair = EaPrivacy.wordPrechecks.last.$1;
    final email = EaPrivacy.tokenPatterns[1];
    expect(pair.pattern, contains('(?:[:=#]\\s*)?'));
    expect(email.pattern, isNot(legacyEmail.pattern));
    const heads = ['otp', 'PIN', 'code', 'passcode', 'xcode', 'a@', '@'];
    const parts = [
      ' ', '\n', '\uFEFF', '\u2028', ':', '=', '#', ' is', ' was', 'are', //
      '123', '1234', '123456789', 'x', '.', '@', 'b', '..', '_', '\u00ad',
    ];
    var n = 0;
    void check(String s) {
      n++;
      expect(
        [for (final m in pair.allMatches(s)) shape(m)],
        [for (final m in legacyPair.allMatches(s)) shape(m)],
        reason: s,
      );
      for (final v in [s, EaPrivacy.collapseSpaces(s)]) {
        expect(
          EaPrivacy.namedCodePattern.hasMatch(v),
          legacyNamed.hasMatch(v),
          reason: v,
        );
      }
      expect(email.hasMatch(s), legacyEmail.hasMatch(s), reason: s);
    }

    words(heads, parts, 4).forEach(check);
    sampled(heads, parts, 20000, 4).forEach(check);
    expect(n, greaterThan(200000));
  }, timeout: const Timeout(Duration(minutes: 3)));

  // EA-22p (R-36-F1): the auth scanner looks for the Authorization name with
  // its own finders before it runs either rule, and the text rule runs only
  // when its precheck words are present. All three must name the same thing:
  // a finder that finds more (or less) than its rule, or than the precheck
  // admits, changes output with prechecks on, off, or both.
  group('Authorization name finders, rules and precheck agree (R-36-F1)', () {
    final pairs = [
      ('key', EaPrivacy.keyAuthorizationPattern, EaPrivacy.keyAuthNamePattern),
      ('text', EaPrivacy.authContextPattern, EaPrivacy.contextAuthNamePattern),
    ];
    final precheck = EaPrivacy.wordPrechecks
        .firstWhere((p) => identical(p.$1, EaPrivacy.authContextPattern))
        .$2;
    final precheckRe = RegExp(
      precheck.map(RegExp.escape).join('|'),
      caseSensitive: false,
      unicode: true,
    );
    const names = [
      'authorization',
      'Authorization',
      'AUTHORIZATION',
      'aUtHoRiZaTiOn',
      'proxy-authorization',
      'Proxy-Authorization',
      'PROXY-AUTHORIZATION',
      'authentication',
      'Authentication',
      'proxy-authentication',
      'authorisation',
      'auth',
      'authz',
      'authorizatıon',
      'authorizationx',
      'xauthorization',
      'proxy_authorization',
      'proxyauthorization',
      'x-authorization',
      'www-authenticate',
      'authorization-token',
    ];
    const before = ['', 'x ', '{"', 'a.', '/', 'h['];
    // Values both rules take after any name they find.
    const taken = [
      ': abcdefgh12345',
      '=Bearer abcdefgh12345',
      '":"abcdefgh12345"',
    ];
    // Values one rule or both decline (no separator, a `/` segment end).
    const declined = [' abcdefgh12345', '=>abcdefgh12345', '/abcdefgh12345'];
    Iterable<(String, bool)> probes() sync* {
      for (final b in before) {
        for (final n in names) {
          for (final a in taken) {
            yield ('$b$n$a', true);
          }
          for (final a in declined) {
            yield ('$b$n$a', false);
          }
        }
      }
    }

    test('each finder is its rule\'s name, with its rule\'s flags', () {
      for (final (what, rule, finder) in pairs) {
        expect(finder.pattern, startsWith(r'\b'), reason: what);
        final name = finder.pattern.substring(2);
        expect(name, isNotEmpty, reason: what);
        // The rule opens its head group on exactly this name, then a quote
        // class: no other name can start a match.
        expect(rule.pattern, startsWith('\\b($name["\''), reason: what);
        expect(finder.isCaseSensitive, rule.isCaseSensitive, reason: what);
        expect(finder.isUnicode, rule.isUnicode, reason: what);
        expect(finder.isMultiLine, rule.isMultiLine, reason: what);
        expect(finder.isDotAll, rule.isDotAll, reason: what);
      }
      // Both rules are byte-identical to EA-22o.
      expect(
        EaPrivacy.keyAuthorizationPattern.pattern,
        r'''\b((?:proxy-)?authorization["'\\\]]*[^\S\n]*(?:[:=,](?!redacted)|=>|->)?[^\S\n]*["'\\[]*)(?![^A-Za-z0-9/>]*:redacted)([^/>]+)''',
      );
      expect(
        EaPrivacy.authContextPattern.pattern,
        startsWith(
          r'''\b((?:proxy-)?authorization["'\\\]]*\s*(?:[:=,]|=>|->)?\s*["'\\[]*)(?!REDACTED\])''',
        ),
      );
    });

    for (final off in [false, true]) {
      group(off ? 'prechecks off' : 'prechecks on', () {
        setUp(() => EaPrivacy.debugNoPrechecks = off);
        tearDown(() => EaPrivacy.debugNoPrechecks = false);

        test('a finder finds a name exactly where its rule matches', () {
          var n = 0;
          for (final (s, take) in probes()) {
            for (final (what, rule, finder) in pairs) {
              n++;
              final starts = {for (final m in rule.allMatches(s)) m.start};
              final found = {for (final m in finder.allMatches(s)) m.start};
              // Rule ⇒ finder always; finder ⇒ rule where the value is one
              // both rules take.
              expect(found.containsAll(starts), isTrue, reason: '$what $s');
              if (take) expect(found, starts, reason: '$what ${jsonEncode(s)}');
              expect(
                jsonEncode([
                  for (final m in EaPrivacy.authHeadMatches(
                    s,
                    key: what == 'key',
                  ))
                    shape(m),
                ]),
                jsonEncode([for (final m in rule.allMatches(s)) shape(m)]),
                reason: '$what ${jsonEncode(s)}',
              );
            }
          }
          expect(n, greaterThan(1500));
        });

        test('the precheck admits every name the text finder finds, and '
            'every precheck word is a name it finds', () {
          final finder = EaPrivacy.contextAuthNamePattern;
          // Finder ⇒ precheck: a precheck never hides a text-rule match.
          for (final (s, _) in probes()) {
            if (finder.hasMatch(s)) {
              expect(precheckRe.hasMatch(s), isTrue, reason: jsonEncode(s));
            }
          }
          // Precheck ⇒ finder: each word is a whole name the finder finds,
          // so the word list does not drift away from the rule either.
          expect(precheck, isNotEmpty);
          for (final w in precheck) {
            expect(finder.firstMatch(w)?[0], w, reason: w);
            expect(finder.firstMatch(w.toUpperCase())?[0], w.toUpperCase());
          }
          // Same output whether the precheck runs or every rule is forced.
          for (final (s, take) in probes()) {
            final here = EaPrivacy.scrubText(s, 1024);
            EaPrivacy.debugNoPrechecks = !off;
            final there = EaPrivacy.scrubText(s, 1024);
            EaPrivacy.debugNoPrechecks = off;
            expect(here, there, reason: jsonEncode(s));
            // A found name before a value both rules take is redacted.
            if (take && finder.hasMatch(s)) {
              expect(here, isNot(contains('abcdefgh12345')), reason: s);
            }
          }
        });
      });
    }
  });

  test('D72/D73 shapes cost ≤ 10 ms per value at the 1,024-unit cap on every '
      'surface', () {
    final core = Redactor();
    final app = Redactor(extraKeys: {'nickname'});
    final surfaces = <String, void Function(String)>{
      'prop': (v) => EaNormalize.cleanProps(
        {'plan': v},
        {'plan'},
        core.scrubTextAfterShared,
        core.isSensitiveKey,
      ),
      'label': (v) => EaNormalize.label(v, core.scrubTextAfterShared),
      'elementKey': (v) => EaNormalize.elementKey('id/$v'),
      'elementRaw': (v) => EaNormalize.elementKey(v),
      'devKey': (v) => EaNormalize.elementKey(EaNormalize.devKey('key', v)),
      'screenKey': (v) => EaNormalize.screenKey(v, core.scrubTextAfterShared),
      'route': (v) =>
          EaNormalize.screenKey('/a/$v/b', core.scrubTextAfterShared),
      'scrubText': (v) => EaPrivacy.scrubText(v, 1024),
      'device': core.scrubTextAfterShared,
      'appDevice': app.scrubTextAfterShared,
    };
    for (var i = 0; i < 50; i++) {
      for (final f in surfaces.values) {
        f('warm password=x$i otp 1234 a@b.co Authorization: Bearer abc$i');
      }
    }
    const heads = [
      'authorization', 'proxy-authorization', '"authorization"', //
      'Authorization:', 'x authorization', 'otp', 'cvv', 'code', 'pin',
      'passcode', 'otp is', 'a@b', 'a@', 'password=', 'token:', 'a:',
      'nickname',
    ];
    const runs = [
      '\uFEFF', ' ', '\n', '\u2028', '"', "'", r'\"', ' \uFEFF', //
      '\u00ad\uFEFF', '.', '.a', 'a.', ' is',
    ];
    const tails = ['', '=x', ':x', 'x 123', '123', '@', '\n', '=>x', '"x'];
    final over = <(String, void Function(String), String)>[];
    var worst = 0.0;
    var worstAt = '';
    var values = 0;
    for (final h in heads) {
      for (final u in runs) {
        for (final t in tails) {
          final v = '$h${u * ((1024 - h.length - t.length) ~/ u.length)}$t';
          for (final MapEntry(key: name, value: f) in surfaces.entries) {
            final ms = bestMs(() => f(v));
            values++;
            final at = '$name ${jsonEncode([h, u, t])}';
            if (ms > worst) {
              worst = ms;
              worstAt = at;
            }
            if (ms > 10) over.add((at, f, v));
          }
        }
      }
    }
    // A value over budget is measured again (best of 7) after the sweep, so
    // a pause of a loaded machine is not a failure; a slow rule stays slow.
    final slow = <String>[];
    for (final (at, f, v) in over) {
      final ms = bestMs(() => f(v), 7);
      if (ms > 10) slow.add('$at ${ms.toStringAsFixed(1)} ms');
    }
    // ignore: avoid_print
    print(
      'D72/D73 gate: $values values, worst ${worst.toStringAsFixed(2)} ms '
      'at $worstAt; ${over.length} measured again, ${slow.length} slow',
    );
    expect(slow, isEmpty, reason: slow.take(20).join('\n'));
  }, timeout: const Timeout(Duration(minutes: 10)));
}
