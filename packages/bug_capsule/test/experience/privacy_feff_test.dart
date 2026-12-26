// EA-22n (D70 b, c; QA EA-35 B-1): no scrub regex backtracks on runs of a
// unit that is both whitespace and a format character (U+FEFF in Dart, where
// `\s` and `\p{Cf}` share it), nor on other whitespace and Cf runs. Every
// value of 16–1,024 such units, in the shapes that used to blow up, costs at
// most 10 ms on every surface (before EA-22n: 1.3 s at 22 units, 46 s at 32).
import 'dart:convert';

import 'package:bug_capsule/src/core/redaction.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

/// The best of up to 3 runs of [f], in ms. A run under 2 ms ends early, and
/// so does one over 100 ms (a regression, not noise: it is not run again).
double bestMs(void Function() f) {
  var best = double.infinity;
  for (var i = 0; i < 3; i++) {
    final sw = Stopwatch()..start();
    f();
    final ms = sw.elapsedMicroseconds / 1000;
    if (ms < best) best = ms;
    if (best < 2 || ms > 100) break;
  }
  return best;
}

void main() {
  final core = Redactor();
  final surfaces = <String, void Function(String)>{
    'prop': (v) => EaNormalize.cleanProps(
      {'plan': v},
      {'plan'},
      core.scrubTextAfterShared,
      core.isSensitiveKey,
    ),
    'label': (v) => EaNormalize.label(v, core.scrubTextAfterShared),
    'elementKey': (v) => EaNormalize.elementKey('id/$v'),
    'devKey': (v) => EaNormalize.elementKey(EaNormalize.devKey('key', v)),
    'screenKey': (v) => EaNormalize.screenKey(v, core.scrubTextAfterShared),
    'route': (v) => EaNormalize.screenKey('/a/$v/b', core.scrubTextAfterShared),
    'scrubText': (v) => EaPrivacy.scrubText(v, 1024),
    'device': core.scrubTextAfterShared,
  };

  // `#` is the run.
  const shapes = [
    'word=#',
    'password=#x',
    'password:#x',
    'password＝#x',
    'password=>#x',
    'password->#x',
    '"password":#x',
    'Authorization:#x',
    'pwd=#"',
    "pwd=#'",
    'word#x->1',
    'word#x=1',
    'a#->',
    'a:#x',
    '#',
    '#x',
    'x#!',
    'k=#:redacted',
    '"#[REDACTED]',
    'Bearer #abcdefgh12345',
    'id/#/x',
  ];

  test('U+FEFF is the only unit in both Dart \\s and \\p{Cf}', () {
    final ws = RegExp(r'^\s$');
    final cf = RegExp(r'^\p{Cf}$', unicode: true);
    expect(
      [
        for (var u = 0; u <= 0xFFFF; u++)
          if (ws.hasMatch(String.fromCharCode(u)) &&
              cf.hasMatch(String.fromCharCode(u)))
            u,
      ],
      [0xFEFF],
    );
  });

  test('runs of whitespace and format units cost ≤ 10 ms per value on every '
      'surface (D70 b)', () {
    for (var i = 0; i < 50; i++) {
      for (final f in surfaces.values) {
        f('warm password=x$i/token="q" Bearer abc$i a_b=c ${'\uFEFF' * 8}:x');
      }
    }
    final units = [
      0xFEFF, // in both classes
      0x00AD, 0x200B, 0x200D, 0x2060, 0x180E, // Cf
      0x0020, 0x00A0, 0x3000, 0x2028, 0x0009, // whitespace
    ];
    final slow = <String>[];
    // A shape and surface over budget is not run at larger n: an exponential
    // one would take minutes (46 s at 32 units before EA-22n).
    final over = <String>{};
    var worst = 0.0;
    var worstAt = '';
    var values = 0;
    for (final u in units) {
      for (final shape in shapes) {
        for (final n in [16, 22, 32, 64, 256, 1024]) {
          final k = n.clamp(1, 1024 - shape.length + 1);
          final v = shape.replaceFirst('#', String.fromCharCode(u) * k);
          for (final MapEntry(key: name, value: f) in surfaces.entries) {
            final at = 'U+${u.toRadixString(16)} $name ${jsonEncode(shape)}';
            if (over.contains(at)) continue;
            final ms = bestMs(() => f(v));
            values++;
            if (ms > worst) {
              worst = ms;
              worstAt =
                  'U+${u.toRadixString(16)} n$k $name ${jsonEncode(shape)}';
            }
            if (ms > 10) {
              over.add(at);
              slow.add('$at n$k ${ms.toStringAsFixed(1)} ms');
            }
          }
        }
      }
    }
    // ignore: avoid_print
    print(
      'FEFF gate: $values values, worst ${worst.toStringAsFixed(2)} ms '
      'at $worstAt',
    );
    expect(slow, isEmpty, reason: slow.take(20).join('\n'));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('marker runs cost ≤ 10 ms per value (D70 b: `[REDACTED]` had two '
      'parses)', () {
    final slow = <String>[];
    final over = <String>{};
    for (final unit in [
      '[REDACTED]',
      ':redacted',
      '[REDACTED] ',
      '\uFEFF[REDACTED]',
    ]) {
      for (final tail in ['', 'x', '!x', '1']) {
        for (final n in [4, 8, 16, 32, 64, 100]) {
          final v = '${unit * n}$tail';
          if (v.length > 1024) continue;
          for (final MapEntry(key: name, value: f) in surfaces.entries) {
            final at = '${jsonEncode(unit)}$tail $name';
            if (over.contains(at)) continue;
            final ms = bestMs(() => f(v));
            if (ms > 10) {
              over.add(at);
              slow.add('$at ×$n ${ms.toStringAsFixed(1)} ms');
            }
          }
        }
      }
    }
    expect(slow, isEmpty, reason: slow.take(20).join('\n'));
  });

  test('each rewritten pattern alone stays linear on U+FEFF runs (D70 b)', () {
    final patterns = [
      ...EaPrivacy.unitClassPatterns,
      ...RedactorPrechecks.unitClassPatterns,
    ];
    expect(patterns, hasLength(11));
    // Runs that make an ambiguous `(?:ws|Cf)*` try 2^n paths: the run, then
    // a unit no branch takes, after each lead the patterns start with.
    const leads = ['', 'a', 'word', 'password=', 'a:', '%', '"', 'x@', '['];
    const tails = ['', 'x', '!', '"', '\u0000', 'x->1', 'x=1', ':', '\n'];
    final slow = <String>[];
    for (final (re, searched) in patterns) {
      final over = <String>{};
      for (final unit in ['\uFEFF', ' \uFEFF', '[REDACTED]']) {
        for (final n in [16, 22, 32, 64, 256, 1000]) {
          for (final a in leads) {
            for (final z in tails) {
              final at =
                  '${jsonEncode(re.pattern)} ${jsonEncode([a, unit, z])}';
              if (over.contains(at)) continue;
              final v = '$a${unit * n}$z';
              final ms = bestMs(() {
                re.matchAsPrefix(v);
                if (searched) {
                  re.hasMatch(v);
                  re.firstMatch(v);
                  re.allMatches(v).length;
                }
              });
              if (ms > 10) {
                over.add(at);
                slow.add('$at n$n ${ms.toStringAsFixed(1)} ms');
              }
            }
          }
        }
      }
    }
    expect(slow, isEmpty, reason: slow.take(20).join('\n'));
  });
}
