import 'package:bug_capsule/src/core/source_gap.dart';
import 'package:test/test.dart';

/// The shared `build.gitSha` reason and startup warning. The dirty variant
/// is only reachable at runtime through the compile-time
/// `BUGCAPSULE_GIT_DIRTY` define, so it is covered here.
void main() {
  test('reasons are byte-identical to the published eligibility strings', () {
    expect(sourceGapMissingSha, 'BUGCAPSULE_GIT_SHA was not set at build time');
    expect(sourceGapDirty, 'built from a tree with uncommitted changes');
  });

  test('a missing or empty SHA wins over a dirty tree', () {
    expect(sourceGapReason(null), sourceGapMissingSha);
    expect(sourceGapReason(''), sourceGapMissingSha);
    expect(sourceGapReason(null, dirty: true), sourceGapMissingSha);
    expect(sourceGapReason('abc', dirty: true), sourceGapDirty);
    expect(sourceGapReason('abc', dirty: false), isNull);
    expect(sourceGapReason('abc'), isNull);
  });

  test('the missing-SHA warning names the gap and the exact flag', () {
    final w = sourceGapWarning(sourceGapMissingSha);
    expect(w, startsWith('BUGCAPSULE_GIT_SHA was not set at build time: '));
    expect(w, contains('partial (build.gitSha)'));
    expect(w, contains(r'--dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)'));
  });

  test('the dirty-build warning asks for a clean commit', () {
    expect(
      sourceGapWarning(sourceGapDirty),
      'built from a tree with uncommitted changes (BUGCAPSULE_GIT_DIRTY=true): '
      'capsules from this build are partial (build.gitSha); build from a '
      'clean commit',
    );
  });
}
