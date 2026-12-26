// EA-22f: differential check against the backend normalizer. Skipped unless
// `EA22_BACKEND_DIFF` names a JSON corpus written by the backend
// (`[{input, screen, screenN, screenNative, element, elementN, prop,
// propN, label?, labelN?}]`, generated with `normalizeScreenKey`,
// `normalizeElementKey`, `scrubText` and `safeLabel` from
// `src/experience/privacy.ts`).
import 'dart:convert';
import 'dart:io';

import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final path = Platform.environment['EA22_BACKEND_DIFF'] ?? '';
  test('the port gives the backend output and count for every input', () {
    if (path.isEmpty) {
      markTestSkipped('EA22_BACKEND_DIFF not set');
      return;
    }
    final rows = (jsonDecode(File(path).readAsStringSync()) as List)
        .cast<Map<String, Object?>>();
    final bad = <String>[];
    var checks = 0;
    void same(String what, String input, Object? got, Object? want) {
      checks++;
      if (got != want && bad.length < 40) {
        bad.add(
          '$what ${jsonEncode(input)} -> ${jsonEncode(got)} '
          'want ${jsonEncode(want)}',
        );
      } else if (got != want) {
        bad.add('…');
      }
    }

    for (final r in rows) {
      final input = r['input']! as String;
      same('screen', input, EaPrivacy.normalizeScreenKey(input), r['screen']);
      same(
        'screenNative',
        input,
        EaPrivacy.normalizeScreenKey(input, 'native'),
        r['screenNative'],
      );
      same(
        'element',
        input,
        EaPrivacy.normalizeElementKey(input),
        r['element'],
      );
      same('prop', input, EaPrivacy.scrubText(input), r['prop']);
      same(
        'screenN',
        input,
        EaPrivacy.countRedactions('screenKey', input),
        r['screenN'],
      );
      same(
        'elementN',
        input,
        EaPrivacy.countRedactions('elementKey', input),
        r['elementN'],
      );
      same(
        'propN',
        input,
        EaPrivacy.countRedactions('propertyValue', input),
        r['propN'],
      );
      if (r.containsKey('label')) {
        same('label', input, EaPrivacy.safeLabel(input), r['label']);
        same(
          'labelN',
          input,
          EaPrivacy.countRedactions('label', input),
          r['labelN'],
        );
      }
    }
    // ignore: avoid_print
    print('rows ${rows.length}, checks $checks, mismatches ${bad.length}');
    expect(bad, isEmpty, reason: bad.take(40).join('\n'));
  });
}
