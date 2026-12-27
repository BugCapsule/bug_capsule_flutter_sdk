import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('counts supplementary digits once and preserves UTF-16 bounds', () {
    for (final card in [
      '𝟒${'𝟏' * 15}',
      '𝟒𝟏𝟏𝟏 1111 1111 1111',
      '٤١١١ 𝟏𝟏𝟏𝟏 1111 1111',
    ]) {
      expect(EaPrivacy.cardSpans('🛍 $card ok'), [(3, 3 + card.length)]);
    }
    expect(EaPrivacy.cardSpans('𝟒${'𝟏' * 14}𝟐'), isEmpty);
  });
}
