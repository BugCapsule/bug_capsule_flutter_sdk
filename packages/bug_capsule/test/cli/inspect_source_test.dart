import 'dart:convert';
import 'dart:io';

import 'package:bug_capsule/src/cli/inspect.dart';
import 'package:bug_capsule/src/core/core.dart';
import 'package:test/test.dart';

/// `bugcapsule inspect` explains what a capsule without a git SHA loses and
/// how the next builds avoid it.
void main() {
  Map<String, Object?> fixture() =>
      (jsonDecode(
                File(
                  '../../spec/fixtures/capsule-v1/valid/full.json',
                ).readAsStringSync(),
              )
              as Map)['document']
          as Map<String, Object?>;

  String inspect(Capsule c) {
    final out = _Capture();
    IOOverrides.runZoned(() => printInspect(c), stdout: () => out);
    return out.text.toString();
  }

  test('a capsule without a git SHA gets the build hint', () {
    final doc = fixture();
    ((doc['manifest'] as Map)['source'] as Map).remove('gitSha');
    final text = inspect(CapsuleCodec.fromJson(doc));
    expect(text, contains('no git SHA'));
    expect(text, contains(sourceHint));
    expect(
      sourceHint,
      contains(r'--dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)'),
    );
  });

  test('a capsule with a git SHA has no hint', () {
    final text = inspect(CapsuleCodec.fromJson(fixture()));
    expect(text, contains('a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0'));
    expect(text, isNot(contains(sourceHint)));
  });
}

class _Capture implements Stdout {
  final text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
