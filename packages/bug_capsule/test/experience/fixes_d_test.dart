// EA-22d: regression tests for QA EA-23 (F1 per D48, F2, F5).
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bug_capsule/src/experience/engine.dart';
import 'package:bug_capsule/src/experience/inspector.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/options.dart';
import 'package:bug_capsule/src/experience/transport.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';
import 'engine_test.dart' show FakeRecorder;

/// The backend's recording rules, statefully: a batch's
/// `session.sampling.recording.state` becomes the session state, and a
/// chunk is refused with 403 `recording_not_active` unless the state is one
/// the backend accepts chunks in (`recording.ts` ACCEPTING).
class BackendLike extends FakeTransport {
  static const accepting = {
    'recording',
    'recorded',
    'partial',
    'upload_failed',
  };
  final Map<String, String> state = {};
  final List<String> order = [];
  final List<(String, List<int>)> sent = [];

  @override
  Future<EaSendResult> sendBatch(List<int> json) async {
    final b = jsonDecode(utf8.decode(json)) as Map<String, Object?>;
    final s = b['session']! as Map;
    final rec =
        ((s['sampling']! as Map)['recording']! as Map)['state']! as String;
    state[s['id']! as String] = rec;
    order.add('batch($rec)');
    sent.add(('batch', json));
    return super.sendBatch(json);
  }

  @override
  Future<EaSendResult> sendChunk(List<int> gzipped) async {
    final c = jsonDecode(utf8.decode(gzip.decode(gzipped))) as Map;
    final st = state[c['sessionId']] ?? 'unknown';
    sent.add(('chunk', gzipped));
    if (!accepting.contains(st)) {
      order.add('chunk->403');
      chunks.add(gzipped);
      return EaSendResult.classify(403, {
        'code': 'capture_disabled',
        'reason': 'recording_not_active',
        'state': st,
      }, null);
    }
    order.add('chunk->ok');
    return super.sendChunk(gzipped);
  }
}

String _recState(Map<String, Object?> b) =>
    (((b['session']! as Map)['sampling']! as Map)['recording']!
            as Map)['state']!
        as String;

/// The SDK's sends, in order, for the backend replay
/// (`mm-backend` script; env `EA22D_MM`).
void _exportSends(BackendLike t) {
  final dir = Platform.environment['EA22D_MM'];
  if (dir == null || dir.isEmpty) return;
  Directory(dir).createSync(recursive: true);
  final names = <String>[];
  var bi = 0;
  var ci = 0;
  for (final (kind, bytes) in t.sent) {
    final name = kind == 'batch' ? 'batch-${bi++}' : 'chunk-${ci++}';
    File(
      '$dir/mm1-$name${kind == 'batch' ? '.json' : '.json.gz'}',
    ).writeAsBytesSync(bytes);
    names.add(name);
  }
  File('$dir/order.json').writeAsStringSync(jsonEncode(names));
}

void main() {
  group('F1 / D48: a transient run of dropped frames', () {
    test('QA23-MM1 replay: recovered chunks wait for a `recording` batch, '
        'never a 403', () async {
      FakeRecorder? recorder;
      final t = BackendLike();
      final rig = await Rig.create(
        options: const ExperienceOptions(recordingEnabled: true),
        recorderFactory: (h) => recorder = FakeRecorder(h),
        transport: t,
      );
      addTearDown(rig.close);
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      final health = recorder!.h as RecorderHealth;
      for (var i = 0; i < ExperienceEngine.framesFailingLimit; i++) {
        health.frameDropped();
      }
      rig.clock.advance(1000);
      rig.engine.track('heavy_screen', null, rig.m, rig.w);
      await rig.flush();
      expect(t.order.last, 'batch(unsupported_platform)');

      // Recovery: a frame comes out and a chunk is stored. It must not go
      // while the server still says unsupported_platform.
      health.frameCaptured();
      await recorder!.emit(1);
      await rig.flush();
      expect(t.order.where((o) => o.startsWith('chunk')), isEmpty);
      expect(rig.files('chunks'), hasLength(1), reason: 'held, not lost');

      // The next batch re-reports `recording`; then the chunk goes.
      rig.clock.advance(1000);
      rig.engine.track('after', null, rig.m, rig.w);
      await rig.flush();
      await rig.flush();
      final iRec = t.order.lastIndexOf('batch(recording)');
      final iChunk = t.order.indexOf('chunk->ok');
      expect(iRec, greaterThan(t.order.indexOf('batch(unsupported_platform)')));
      expect(iChunk, greaterThan(iRec), reason: '${t.order}');
      expect(t.order, isNot(contains('chunk->403')));
      expect(rig.engine.session!.recState, RecordingState.recording);
      expect(recorder!.running, isTrue);
      expect(rig.files('chunks'), isEmpty);
      expect(rig.engine.store.get(ExperienceEngine.heldKey), isEmpty);
      _exportSends(t);
    });

    test(
      'frames resuming with buffered events send the status batch at once',
      () async {
        FakeRecorder? recorder;
        final t = BackendLike();
        final rig = await Rig.create(
          options: const ExperienceOptions(recordingEnabled: true),
          recorderFactory: (h) => recorder = FakeRecorder(h),
          transport: t,
        );
        addTearDown(rig.close);
        rig.engine.start();
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        await rig.flush();
        final health = recorder!.h as RecorderHealth;
        for (var i = 0; i < ExperienceEngine.framesFailingLimit; i++) {
          health.frameDropped();
        }
        rig.engine.track('x', null, rig.m, rig.w);
        await rig.flush();
        rig.engine.track('y', null, rig.m, rig.w); // buffered
        health.frameCaptured(); // flushes the buffer: `recording` again
        await recorder!.emit(1);
        await rig.flush();
        expect(t.order, isNot(contains('chunk->403')));
        expect(t.order.last, 'chunk->ok', reason: '${t.order}');
      },
    );

    test('QA23-MM2: the streak never carries into a new session', () async {
      FakeRecorder? recorder;
      final rig = await Rig.create(
        options: const ExperienceOptions(recordingEnabled: true),
        recorderFactory: (h) => recorder = FakeRecorder(h),
      );
      addTearDown(rig.close);
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      final a = rig.engine.session!.id;
      final health = recorder!.h as RecorderHealth;
      for (var i = 0; i < ExperienceEngine.framesFailingLimit; i++) {
        health.frameDropped();
      }
      rig.engine.identify('user-A', rig.m, rig.w);
      rig.engine.identify('user-B', rig.m, rig.w); // account switch
      rig.engine.track('in_b', null, rig.m, rig.w);
      await rig.flush();
      final b = rig.engine.session!.id;
      expect(b, isNot(a));
      final inB = [
        for (final x in rig.transport.decoded)
          if ((x['session']! as Map)['id'] == b) _recState(x),
      ];
      expect(inB, isNotEmpty);
      expect(inB, everyElement('recording'));
    });

    test(
      'QA23-MM3: drops below the limit never report missing media',
      () async {
        FakeRecorder? recorder;
        final rig = await Rig.create(
          options: const ExperienceOptions(recordingEnabled: true),
          recorderFactory: (h) => recorder = FakeRecorder(h),
        );
        addTearDown(rig.close);
        rig.engine.start();
        rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
        await rig.flush();
        final health = recorder!.h as RecorderHealth;
        for (var i = 0; i < 9; i++) {
          health.frameDropped();
        }
        health.frameCaptured();
        for (var i = 0; i < 9; i++) {
          health.frameDropped();
        }
        rig.engine.track('x', null, rig.m, rig.w);
        await rig.flush();
        expect(_recState(rig.transport.decoded.last), 'recording');
      },
    );
  });

  group('masking', () {
    testWidgets('F5: hidden IndexedStack children are not masked over the '
        'visible one', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            body: IndexedStack(
              index: 1,
              children: [
                Text('hidden tab text CANARY-SECRET-7f3a'),
                SizedBox(
                  width: 200,
                  height: 80,
                  child: ColoredBox(color: Color(0xFF1E88E5)),
                ),
              ],
            ),
          ),
        ),
      );
      final view = RendererBinding.instance.renderViews.first;
      expect(EaInspector.maskRects(view), isEmpty);
    });

    testWidgets('F2: a large screen keeps its frames and Ink changes are '
        'seen between unchanged frames', (tester) async {
      late MemoryImage provider;
      await tester.runAsync(() async {
        final r = ui.PictureRecorder();
        Canvas(r).drawRect(
          const Rect.fromLTWH(0, 0, 8, 8),
          Paint()..color = const Color(0xFFE53935),
        );
        final img = await r.endRecording().toImage(8, 8);
        provider = MemoryImage(
          (await img.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List(),
        );
      });
      final withImage = ValueNotifier(false);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  ValueListenableBuilder(
                    valueListenable: withImage,
                    builder: (_, on, _) => SizedBox(
                      key: const ValueKey('ink'),
                      width: 120,
                      height: 80,
                      child: Ink(
                        decoration: BoxDecoration(
                          color: const Color(0xFF43A047),
                          image: on ? DecorationImage(image: provider) : null,
                        ),
                      ),
                    ),
                  ),
                  // About 15k render objects: dropped every frame in EA-22c.
                  for (var i = 0; i < 450; i++)
                    ListTile(
                      leading: const Icon(Icons.person),
                      title: Text('Row $i'),
                      subtitle: const Text('detail'),
                      trailing: IconButton(
                        onPressed: () {},
                        icon: const Icon(Icons.more_vert),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      final view = RendererBinding.instance.renderViews.first;
      final ink = tester.getRect(find.byKey(const ValueKey('ink')));
      bool covered(List<Rect> rects) => rects.any(
        (r) =>
            r.inflate(0.5).contains(ink.topLeft) &&
            r.inflate(0.5).contains(ink.bottomRight),
      );
      final first = EaInspector.maskRects(view);
      expect(first, isNotNull, reason: 'not dropped');
      expect(covered(first!), isFalse);
      // Same structure (cached walk), decoration now has an image.
      withImage.value = true;
      await tester.pump();
      final second = EaInspector.maskRects(view)!;
      expect(covered(second), isTrue, reason: 'Ink image masked');
      withImage.value = false;
      await tester.pump();
      expect(covered(EaInspector.maskRects(view)!), isFalse);
    });

    testWidgets('Ink images that paint nothing (covered route, hidden tab) '
        'mask nothing; a visible one stays masked', (tester) async {
      late MemoryImage provider;
      await tester.runAsync(() async {
        final r = ui.PictureRecorder();
        Canvas(r).drawRect(
          const Rect.fromLTWH(0, 0, 8, 8),
          Paint()..color = const Color(0xFFE53935),
        );
        final img = await r.endRecording().toImage(8, 8);
        provider = MemoryImage(
          (await img.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List(),
        );
      });
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                height: 300,
                child: Ink.image(image: provider, fit: BoxFit.fill),
              ),
            ),
          ),
        ),
      );
      final view = RendererBinding.instance.renderViews.first;
      expect(EaInspector.maskRects(view), hasLength(1), reason: 'visible');
      nav.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: IndexedStack(
              index: 1,
              children: [
                Material(
                  child: SizedBox(
                    width: 300,
                    height: 300,
                    child: Ink.image(image: provider),
                  ),
                ),
                const SizedBox(width: 10, height: 10),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(EaInspector.maskRects(view), isEmpty);
      expect(EaInspector.maskRects(view), isEmpty, reason: 'cached path');
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(EaInspector.maskRects(view), hasLength(1), reason: 'shown again');
    });

    testWidgets('F2: an Ink image added after a cached frame is masked', (
      tester,
    ) async {
      late MemoryImage provider;
      await tester.runAsync(() async {
        final r = ui.PictureRecorder();
        Canvas(r).drawRect(
          const Rect.fromLTWH(0, 0, 8, 8),
          Paint()..color = const Color(0xFFE53935),
        );
        final img = await r.endRecording().toImage(8, 8);
        provider = MemoryImage(
          (await img.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List(),
        );
      });
      final show = ValueNotifier(false);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: show,
              builder: (_, on, _) => Column(
                children: [
                  const SizedBox(width: 50, height: 50),
                  if (on)
                    SizedBox(
                      key: const ValueKey('ink'),
                      width: 120,
                      height: 80,
                      child: Ink.image(image: provider),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      final view = RendererBinding.instance.renderViews.first;
      EaInspector.maskRects(view);
      EaInspector.maskRects(view); // cached
      show.value = true;
      await tester.pump();
      final ink = tester.getRect(find.byKey(const ValueKey('ink')));
      final rects = EaInspector.maskRects(view)!;
      expect(rects.any((r) => r.inflate(0.5).contains(ink.center)), isTrue);
    });
  });
}
