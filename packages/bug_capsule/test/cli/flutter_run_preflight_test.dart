@TestOn('!windows')
library;

import 'dart:io';

import 'package:bug_capsule/src/cli/launcher.dart';
import 'package:bug_capsule/src/cli/processes.dart';
import 'package:bug_capsule/src/cli/replay_server.dart';
import 'package:bug_capsule/src/core/core.dart';
import 'package:test/test.dart';

/// A fake adb: `mode` (a file next to it) picks how `reverse tcp:P tcp:P`
/// behaves; the rule it set is kept in `rule` and listed by
/// `reverse --list`; every call is appended to `calls`.
const _fakeAdb = r'''#!/bin/sh
dir=$(dirname "$0")
[ "$1" = "-s" ] && shift 2
echo "$*" >> "$dir/calls"
mode=$(cat "$dir/mode" 2>/dev/null)
case "$1 $2" in
  "reverse --list")
    case "$mode" in
      listfails) echo "error: unknown option --list" >&2; exit 1;;
      foreign) echo "R5CT00000 tcp:9000 $(cat "$dir/rule")"; exit 0;;
      twocolumns) echo "$(cat "$dir/rule") $(cat "$dir/rule")"; exit 0;;
    esac
    [ -f "$dir/rule" ] && echo "R5CT00000 $(cat "$dir/rule") $(cat "$dir/rule")"
    exit 0;;
  "reverse --remove")
    rm -f "$dir/rule"; exit 0;;
  reverse\ tcp:*)
    case "$mode" in
      fail) echo "adb: error: device 'R5CT00000' not found" >&2; exit 1;;
      hang) sleep 5; exit 0;;
      unlisted) echo "$2"; exit 0;;
      mismatch)
        echo "adb server version (41) doesn't match this client (40); killing..." >&2
        echo "* daemon started successfully" >&2;;
    esac
    echo "$2" > "$dir/rule"; echo "$2"; exit 0;;
esac
exit 0
''';

void main() {
  late Directory dir;
  late String adb;
  late ReplayServer server;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('bc-flutter-preflight-');
    adb = '${dir.path}/adb';
    File(adb).writeAsStringSync(_fakeAdb);
    await Process.run('chmod', ['+x', adb]);
    server = await ReplayServer.start();
  });

  tearDown(() async {
    await Processes.stopAll();
    await server.close();
    dir.deleteSync(recursive: true);
  });

  FlutterRunLauncher launcher({String? adbPath, Duration? timeout}) =>
      FlutterRunLauncher(
        LaunchOptions(
          projectDir: dir.path,
          device: const Device('R5CT00000', 'Pixel', 'android-arm64', false),
        ),
        adb: adbPath ?? adb,
        adbTimeout: timeout ?? const Duration(seconds: 30),
      );

  void mode(String m) => File('${dir.path}/mode').writeAsStringSync(m);
  List<String> calls() => File('${dir.path}/calls').readAsLinesSync();

  test('sets the reverse rule and checks it is listed', () async {
    final l = launcher();
    await l.prepare(server);
    final rule = 'tcp:${server.port}';
    expect(calls(), ['reverse $rule $rule', 'reverse --list']);
    expect(await l.hasReverseRule(server.port), isTrue);
    await Processes.stopAll();
    expect(calls().last, 'reverse --remove $rule', reason: 'removed on exit');
  });

  test(
    'a failing adb reverse is a transport.unreachable preflight error',
    () async {
      mode('fail');
      await expectLater(
        launcher().prepare(server),
        throwsA(
          isA<ReplayPreflightError>()
              .having((e) => e.code, 'code', 'transport.unreachable')
              .having((e) => e.message, 'message', contains('not found'))
              .having(
                (e) => e.message,
                'message',
                contains('127.0.0.1:${server.port}'),
              )
              .having((e) => e.message, 'message', contains('ANDROID_HOME')),
        ),
      );
    },
  );

  test('a rule missing from reverse --list fails the preflight', () async {
    mode('unlisted');
    await expectLater(
      launcher().prepare(server),
      throwsA(
        isA<ReplayPreflightError>().having(
          (e) => e.message,
          'message',
          contains('does not list tcp:${server.port}'),
        ),
      ),
    );
  });

  test('a missing adb executable fails the preflight', () async {
    await expectLater(
      launcher(adbPath: '${dir.path}/no-such-adb').prepare(server),
      throwsA(
        isA<ReplayPreflightError>().having(
          (e) => e.message,
          'message',
          contains('could not start'),
        ),
      ),
    );
  });

  test('an adb that does not answer is a timeout, not a missing adb', () async {
    mode('hang');
    await expectLater(
      launcher(timeout: const Duration(milliseconds: 300)).prepare(server),
      throwsA(
        isA<ReplayPreflightError>()
            .having((e) => e.message, 'message', contains('did not finish'))
            .having(
              (e) => e.message,
              'message',
              isNot(contains('could not start')),
            ),
      ),
    );
  });

  test('an unreadable reverse --list never fails the preflight', () async {
    mode('listfails');
    final l = launcher();
    await l.prepare(server);
    expect(await l.hasReverseRule(server.port), isNull);
  });

  test('only the device side of a listed rule counts', () async {
    mode('foreign');
    await expectLater(
      launcher().prepare(server),
      throwsA(isA<ReplayPreflightError>()),
      reason: 'tcp:9000 -> host tcp:P does not serve device tcp:P',
    );
    mode('twocolumns');
    final l = launcher();
    await l.prepare(server);
    expect(await l.hasReverseRule(server.port), isTrue);
  });

  test('an adb server restart (version mismatch) warns but proceeds', () async {
    mode('mismatch');
    final l = launcher();
    // The warning goes to stdout; the preflight itself passes.
    await l.prepare(server);
    expect(await l.hasReverseRule(server.port), isTrue);
    expect(
      FlutterRunLauncher.adbRestartedServer(
        "adb server version (41) doesn't match this client (40); killing...",
      ),
      isTrue,
    );
    expect(
      FlutterRunLauncher.adbRestartedServer(
        '* daemon not running; starting now at tcp:5037',
      ),
      isTrue,
    );
    expect(FlutterRunLauncher.adbRestartedServer('tcp:5555\n'), isFalse);
  });

  test('the app\'s unreachable hint ends the attempt with the code, and says '
      'when the reverse rule disappeared', () async {
    final l = launcher();
    await l.prepare(server);
    const hint =
        'could not load capsule: SocketException: Connection refused '
        '(OS Error: Connection refused, errno = 111), '
        'address = 127.0.0.1, port = 40112';
    final armed = server.arm([1], const ReplaySettings(attempt: 2));

    var r = await l.unreachableReport(server, armed, hint);
    expect(r.outcome, ReplayOutcome.error);
    expect(r.attemptId, armed.attemptId);
    expect(r.message, isNot(contains('disappeared')));
    expect(assessAttempt(r).reasonCodes, ['transport.unreachable']);

    // An adb server restart drops every reverse rule.
    File('${dir.path}/rule').deleteSync();
    r = await l.unreachableReport(server, armed, hint);
    expect(r.message, contains('reverse rule tcp:${server.port} disappeared'));
    expect(r.message, endsWith(hint));
    expect(assessAttempt(r).reasonCodes, ['transport.unreachable']);
  });

  test('non-Android devices have no preflight', () async {
    final l = FlutterRunLauncher(
      LaunchOptions(
        projectDir: dir.path,
        device: const Device('mac', 'macOS', 'darwin', false),
      ),
      adb: adb,
    );
    await l.prepare(server);
    expect(File('${dir.path}/calls').existsSync(), isFalse);
    expect(await l.hasReverseRule(server.port), isNull);
  });
}
