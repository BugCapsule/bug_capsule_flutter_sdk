import 'dart:io';

import 'package:bug_capsule/src/cli/baseline.dart';
import 'package:bug_capsule/src/cli/replay.dart';
import 'package:bug_capsule/src/core/core.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('bc_baseline'));
  tearDown(() => dir.delete(recursive: true));

  group('baseline cache', () {
    const result = BaselineResult(revision: 'abc', attempts: 3, reproduced: 3);
    final key = baselineKey(
      capsuleBytes: [1, 2, 3],
      revision: 'abc',
      harness: 'flutter|auto',
    );

    test('a stored result comes back marked cached', () {
      final cache = BaselineCache(dir.path)..write(key, result);
      final hit = cache.read(key)!;
      expect(
        [hit.revision, hit.attempts, hit.reproduced, hit.cached],
        ['abc', 3, 3, true],
      );
    });

    test('expires after seven days', () {
      final cache = BaselineCache(dir.path)..write(key, result);
      expect(
        cache.read(key, now: DateTime.now().add(const Duration(days: 8))),
        isNull,
      );
    });

    test('an unreadable entry is never trusted', () {
      BaselineCache(dir.path).write(key, result);
      File(
        '${dir.path}/bugcapsule/.cache/baselines/$key.json',
      ).writeAsStringSync('{nope');
      expect(BaselineCache(dir.path).read(key), isNull);
    });

    test('the key changes with the capsule, the revision and the harness', () {
      final other = {
        baselineKey(
          capsuleBytes: [1, 2, 4],
          revision: 'abc',
          harness: 'flutter|auto',
        ),
        baselineKey(
          capsuleBytes: [1, 2, 3],
          revision: 'abd',
          harness: 'flutter|auto',
        ),
        baselineKey(
          capsuleBytes: [1, 2, 3],
          revision: 'abc',
          harness: 'flutter|pointer',
        ),
      };
      expect(other, hasLength(3));
      expect(other, isNot(contains(key)));
    });
  });

  group('baseline from a run', () {
    ReplayReport r(ReplayOutcome o, [String? message]) => ReplayReport(
      outcome: o,
      attempt: 1,
      durationMs: 1,
      strategy: ReplayStrategy.auto,
      expectedSignature: 'assertion:x:',
      message: message,
    );
    const refused =
        'could not load capsule: SocketException: Connection refused '
        '(OS Error: Connection refused, errno = 111), address = 127.0.0.1';

    test('a complete reachable baseline is kept and cached', () {
      final e = evaluateRun(RunKind.replay, 3, [
        r(ReplayOutcome.reproduced),
        r(ReplayOutcome.reproduced),
        r(ReplayOutcome.reproduced),
      ]);
      final b = baselineFromRun(e, revision: 'abc', runs: 3);
      expect(b.result?.reproduced, 3);
      expect(b.result?.attempts, 3);
      expect(b.cache, isTrue);
    });

    test('an incomplete baseline is kept but not cached', () {
      final e = evaluateRun(RunKind.replay, 3, [r(ReplayOutcome.reproduced)]);
      final b = baselineFromRun(e, revision: 'abc', runs: 3);
      expect(b.result?.reproduced, 1);
      expect(b.cache, isFalse);
    });

    test('a complete baseline whose attempts could not reach the server is '
        'unavailable and never cached (not "0/3 reproduced")', () {
      final e = evaluateRun(RunKind.replay, 3, [
        r(ReplayOutcome.error, refused),
        r(ReplayOutcome.error, refused),
        r(ReplayOutcome.error, refused),
      ]);
      final b = baselineFromRun(e, revision: 'abc', runs: 3);
      expect(b.result, isNull);
      expect(b.cache, isFalse);
    });

    test('a failed preflight baseline is unavailable', () {
      final s = preflightFailedSummary(
        ReplayKind.replay,
        1,
        'adb reverse failed',
      );
      final b = baselineFromRun(s.evaluation, revision: 'abc', runs: 1);
      expect(b.result, isNull);
      expect(b.cache, isFalse);
    });

    test('the verdict says why there is no baseline', () {
      final e = evaluateVerifyV2(
        requestedAttempts: 5,
        candidate: List.generate(5, (_) => r(ReplayOutcome.notReproduced)),
        baseline: null,
        eligibility: EligibilityStatus.eligible,
        baselineUnreachable: true,
      );
      expect(e.verdict, Verdict.inconclusive);
      expect(e.reasonCodes, ['baseline.unavailable', 'transport.unreachable']);
      expect(e.reasons.last, contains('could not reach the replay server'));
      expect(e.reasonCodes, isNot(contains('baseline.not_reproduced')));
      // Without the flag a missing baseline keeps its old wording and codes.
      final plain = evaluateVerifyV2(
        requestedAttempts: 5,
        candidate: List.generate(5, (_) => r(ReplayOutcome.notReproduced)),
        baseline: null,
        eligibility: EligibilityStatus.eligible,
      );
      expect(plain.reasonCodes, ['baseline.unavailable']);
    });
  });

  group('v2 run payload', () {
    ReplayReport clean() => const ReplayReport(
      outcome: ReplayOutcome.notReproduced,
      attempt: 1,
      durationMs: 1,
      strategy: ReplayStrategy.auto,
      expectedSignature: 'assertion:x:',
      eventsDispatched: 0,
      eventsExpected: 0,
      evidence: ReplayEvidence(failurePointPassed: true),
    );

    test(
      'FIXED (QUALIFIED) reaches the backend as inconclusive, with the baseline',
      () {
        const baseline = BaselineResult(
          revision: 'abc',
          attempts: 3,
          reproduced: 3,
        );
        final reports = List.generate(8, (_) => clean());
        final s =
            ReplaySummary(
              ReplayKind.verify,
              reports,
              'def',
              requestedAttempts: 8,
            ).withEvaluation(
              evaluateVerifyV2(
                requestedAttempts: 8,
                candidate: reports,
                baseline: baseline,
                eligibility: EligibilityStatus.eligible,
              ),
              baseline: baseline,
            );
        expect(s.verdict, Verdict.fixedQualified);
        final p = s.runPayload();
        expect(p['outcome'], 'inconclusive');
        final details = p['details']! as Map;
        expect(details['verdictVersion'], 2);
        expect((details['baseline'] as Map)['revision'], 'abc');
        expect(details['verdict'], 'fixedQualified');
      },
    );

    test('a v1 summary carries no v2 fields', () {
      final p = ReplaySummary(
        ReplayKind.verify,
        [clean()],
        'def',
        requestedAttempts: 1,
      ).runPayload();
      final details = p['details']! as Map;
      expect(details.containsKey('verdictVersion'), isFalse);
      expect(details.containsKey('baseline'), isFalse);
    });
  });
}
