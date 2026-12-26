// EA-22j (D62 c): the linear pair searches return exactly what a plain regex
// search returns, on random text built from the characters that matter.
import 'dart:math';

import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final atoms = [
    'a', 'Z', '7', '_', '.', '-', '\u00ad', '٤', 'é', '😀', '\u{E0001}', //
    '\u200f', ' ', '\t', '\n', '=', ':', '：', '＝', '>', '/', '[', ']', '"',
    "'", r'\', '&', ';', ',', '%3D', '&#61;', '[REDACTED]', ':redacted',
    'token',
    'password',
    'x' * 70,
    '1-' * 40,
    '\uD800',
    '=\u200f' * 30,
    ' => ' * 8,
    ':-',
    '١' * 70, //
    '\uDC00',
  ];

  String? key(Match? m) =>
      m == null ? null : '${m.start}:${m.end}|${m[1]}|${m[2]}|${m[3]}';

  test('nextPairHead and nextPair equal the regex search', () {
    final r = Random(0x62c);
    var checks = 0;
    for (var n = 0; n < 800; n++) {
      final sb = StringBuffer();
      final len = r.nextInt(60);
      for (var i = 0; i < len; i++) {
        sb.write(atoms[r.nextInt(atoms.length)]);
      }
      final s = sb.toString();
      for (var from = 0; from <= s.length; from += 1 + r.nextInt(9)) {
        final head = EaPrivacy.pairHeadPattern.allMatches(s, from).firstOrNull;
        expect(key(EaPrivacy.nextPairHead(s, from)), key(head), reason: s);
        final pair = EaPrivacy.pairPattern.allMatches(s, from).firstOrNull;
        expect(key(EaPrivacy.nextPair(s, from)), key(pair), reason: s);
        checks += 2;
      }
    }
    // ignore: avoid_print
    print('pair search checks: $checks');
  });

  // EA-22l (D68 b): the hand matcher on runs of the name-class characters
  // that are not letters or numbers, index groups and separator units.
  test('pairHeadAt and nextPairHead equal the regex on name-class runs', () {
    final runs = [
      'a', 'Z', '9', '٤', '😀', '_', '.', '-', '\u00ad', '\u200b', //
      '\u{E0020}', ' ', '\n', '/', '>', '=', ':', '＝', '：', '->', '=>',
      '&#61;', '&#x3D;', r'\u003a', '&colon;', ':id', ':idx', ':redacted',
      '[', ']', '[x]', '[a_b]', '[ ]', '[REDACTED]', '[pw]', '[=]',
      '\u00ad' * 70, '_' * 70, '.' * 66, '-' * 64, 'b' * 63, '\u200b' * 20,
      '[k]' * 5, 'pass', 'word', 'token', '\uD800', '\uDC00',
    ];
    final r = Random(0x68b);
    var checks = 0;
    for (var n = 0; n < 700; n++) {
      final sb = StringBuffer();
      final len = r.nextInt(24);
      for (var i = 0; i < len; i++) {
        sb.write(runs[r.nextInt(runs.length)]);
      }
      final s = sb.toString();
      for (var i = 0; i <= s.length; i++) {
        if (i > 0 &&
            i < s.length &&
            (s.codeUnitAt(i) & 0xFC00) == 0xDC00 &&
            (s.codeUnitAt(i - 1) & 0xFC00) == 0xD800) {
          continue;
        }
        final want = EaPrivacy.pairHeadPattern.matchAsPrefix(s, i);
        expect(key(EaPrivacy.pairHeadAt(s, i)), key(want), reason: '$s @$i');
        checks++;
      }
      for (var from = 0; from <= s.length; from += 1 + r.nextInt(5)) {
        final head = EaPrivacy.pairHeadPattern.allMatches(s, from).firstOrNull;
        expect(key(EaPrivacy.nextPairHead(s, from)), key(head), reason: s);
        checks++;
      }
    }
    // ignore: avoid_print
    print('pair head checks: $checks');
  });
}
