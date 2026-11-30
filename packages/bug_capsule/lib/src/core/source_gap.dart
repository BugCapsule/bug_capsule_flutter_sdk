/// The `build.gitSha` eligibility reason, shared by session capsules
/// (runtime) and crash capsules rebuilt from journals, so both always say
/// the same thing. Internal: not exported from the core barrel.
library;

const sourceGapMissingSha = 'BUGCAPSULE_GIT_SHA was not set at build time';
const sourceGapDirty = 'built from a tree with uncommitted changes';

/// Why a build with [gitSha] / [dirty] is not pinned to a clean source
/// commit, or null when it is. A missing SHA wins over a dirty tree.
String? sourceGapReason(String? gitSha, {bool? dirty}) {
  if (gitSha == null || gitSha.isEmpty) return sourceGapMissingSha;
  if (dirty == true) return sourceGapDirty;
  return null;
}

/// The one-line startup warning for a build with gap [reason]
/// ([sourceGapMissingSha] or [sourceGapDirty]).
String sourceGapWarning(String reason) => reason == sourceGapMissingSha
    ? '$reason: capsules from this build are partial (build.gitSha) and '
          'replay cannot check out the commit that failed. Build every '
          'build that captures, release builds included, with '
          r'--dart-define=BUGCAPSULE_GIT_SHA=$(git rev-parse HEAD)'
    : '$reason (BUGCAPSULE_GIT_DIRTY=true): capsules from this build are '
          'partial (build.gitSha); build from a clean commit';
