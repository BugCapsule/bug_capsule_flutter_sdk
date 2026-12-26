// EA-22c: regression tests for QA EA-18 (N1–N7) and decision D44.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/src/experience/engine.dart';
import 'package:bug_capsule/src/experience/experience.dart'
    show ExperienceTestOverrides;
import 'package:bug_capsule/src/experience/inspector.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/privacy.dart';
import 'package:bug_capsule/src/experience/recorder.dart';
import 'package:bug_capsule/src/experience/transport.dart';
import 'package:bug_capsule/src/runtime/experience_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';
import 'engine_test.dart' show FakeRecorder;
import 'runtime_test.dart' show ConfigTransport;
import 'widgets_test.dart' show CollectingHost;

const _blue = Color(0xFF1E88E5);
const _red = Color(0xFFE53935);

/// Card canaries with every separator D44 lists.
const cardVariants = [
  '4111 1111 1111 1111',
  '4111-1111-1111-1111',
  '4111  1111  1111  1111',
  '4111\t1111\t1111\t1111',
  '4111\u00a01111\u00a01111\u00a01111',
  '4111\u20091111\u20091111\u20091111',
  '4111.1111.1111.1111',
  '4111+1111+1111+1111',
  '4111\u20131111\u20131111\u20131111',
  '4111\u20141111\u20141111\u20141111',
  '4111%C2%A01111%C2%A01111%C2%A01111',
  '4111%201111%201111%201111',
  '4111111111111111',
];

/// UUIDs (event, session, visit ids) are random and their digit groups can
/// pass Luhn by chance (QA EA-23 F4): never part of the check.
final _uuidText = RegExp(
  r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
);

/// The text fields a card could reach: screen keys, names, props, element
/// keys and labels of every event (not ids, times or positions).
List<String> fieldsUnderTest(List<int> batch) {
  final j = jsonDecode(utf8.decode(batch)) as Map;
  final out = <String>[];
  void add(Object? v) {
    if (v is String) out.add(v);
    if (v is num) out.add('$v');
    if (v is Map) v.values.forEach(add);
    if (v is List) v.forEach(add);
  }

  for (final e in j['events'] as List) {
    final m = e as Map;
    for (final k in ['screenKey', 'props', 'element', 'nav', 'name']) {
      add(m[k]);
    }
  }
  return out;
}

/// No card number in [batch], whatever the separators or digit script.
void expectNoCard(List<int> batch) {
  for (final f in fieldsUnderTest(batch)) {
    expect(EaNormalize.containsCard(f), isFalse, reason: f);
  }
  final text = utf8
      .decode(batch, allowMalformed: true)
      .replaceAll(_uuidText, '');
  expect(EaNormalize.containsCard(text), isFalse);
  expect(
    EaPrivacy.asciiDigits(text).replaceAll(RegExp(r'[^0-9]'), ''),
    isNot(contains('4111111111111111')),
  );
}

Future<ui.Image> _solid(Color c, int w, int h) async {
  final r = ui.PictureRecorder();
  Canvas(r).drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = c,
  );
  return r.endRecording().toImage(w, h);
}

/// One masked frame of the current screen through the real recorder,
/// decoded back to RGBA.
Future<(Uint8List, int, int)> _frame(WidgetTester tester) async {
  late Uint8List px;
  late int w;
  late int h;
  await tester.runAsync(() async {
    final host = CollectingHost();
    final rec = FrameRecorder(
      host,
      mono: () => 1000,
      foreground: () => true,
      compute: <R>(R Function() work) async => work(),
    );
    rec.start(true);
    expect(await rec.captureNow(force: true), isTrue);
    rec.stop();
    await rec.settle();
    final chunk =
        jsonDecode(utf8.decode(gzip.decode(host.chunks.single))) as Map;
    final f = ((chunk['data'] as Map)['frames'] as List).single as Map;
    final codec = await ui.instantiateImageCodec(
      base64Decode(f['base64'] as String),
    );
    final fi = await codec.getNextFrame();
    w = fi.image.width;
    h = fi.image.height;
    px = (await fi.image.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    ))!.buffer.asUint8List();
    fi.image.dispose();
  });
  return (px, w, h);
}

int _count(Uint8List px, bool Function(int r, int g, int b) f) {
  var n = 0;
  for (var i = 0; i < px.length; i += 4) {
    if (f(px[i], px[i + 1], px[i + 2])) n++;
  }
  return n;
}

bool _isBlue(int r, int g, int b) => b > 180 && r < 90 && g > 90 && g < 170;
bool _isRed(int r, int g, int b) => r > 180 && g < 90 && b < 90;

double _largestMask(List<Rect> rects, Size view) {
  var m = 0.0;
  for (final r in rects) {
    m = m < r.width * r.height ? r.width * r.height : m;
  }
  return m / (view.width * view.height);
}

void main() {
  group('N1: page transitions keep the layout visible', () {
    for (final platform in [
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.android,
    ]) {
      testWidgets('${platform.name}: home and pushed page', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          final nav = GlobalKey<NavigatorState>();
          Widget page() => const Scaffold(
            backgroundColor: Colors.white,
            body: Column(
              children: [
                SizedBox(
                  width: 200,
                  height: 80,
                  child: ColoredBox(color: _blue),
                ),
                Text('CANARY-SECRET-7f3a'),
              ],
            ),
          );
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: nav,
              home: page(),
            ),
          );
          await tester.pumpAndSettle();
          final view = RendererBinding.instance.renderViews.first;
          for (final step in ['home', 'pushed']) {
            if (step == 'pushed') {
              unawaited(
                nav.currentState!.push(
                  MaterialPageRoute<void>(builder: (_) => page()),
                ),
              );
              await tester.pumpAndSettle();
            }
            final rects = EaInspector.maskRects(view)!;
            expect(_largestMask(rects, view.size), lessThan(0.2), reason: step);
            final (px, _, _) = await _frame(tester);
            expect(_count(px, _isBlue), greaterThan(500), reason: step);
          }
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets('iOS: image decorations stay masked; unknown decorations '
        'are masked over their own area only', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        late MemoryImage provider;
        await tester.runAsync(() async {
          final img = await _solid(_red, 40, 40);
          provider = MemoryImage(
            (await img.toByteData(
              format: ui.ImageByteFormat.png,
            ))!.buffer.asUint8List(),
          );
        });
        DecorationImage di() =>
            DecorationImage(image: provider, fit: BoxFit.fill);
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            home: Scaffold(
              backgroundColor: Colors.white,
              body: SizedBox(
                height: 600,
                child: CustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Row(
                        children: [
                          SizedBox(
                            key: const ValueKey('box'),
                            width: 80,
                            height: 80,
                            child: DecoratedBox(
                              decoration: BoxDecoration(image: di()),
                            ),
                          ),
                          SizedBox(
                            key: const ValueKey('shape'),
                            width: 80,
                            height: 80,
                            child: DecoratedBox(
                              decoration: ShapeDecoration(
                                image: di(),
                                shape: const StadiumBorder(),
                              ),
                            ),
                          ),
                          const SizedBox(
                            key: ValueKey('custom'),
                            width: 80,
                            height: 80,
                            child: DecoratedBox(decoration: _OddDecoration()),
                          ),
                          const SizedBox(
                            width: 80,
                            height: 80,
                            child: ColoredBox(color: _blue),
                          ),
                        ],
                      ),
                    ),
                    DecoratedSliver(
                      key: const ValueKey('sliver'),
                      decoration: BoxDecoration(image: di()),
                      sliver: const SliverToBoxAdapter(
                        child: SizedBox(height: 80),
                      ),
                    ),
                    const DecoratedSliver(
                      decoration: BoxDecoration(color: _blue),
                      sliver: SliverToBoxAdapter(child: SizedBox(height: 80)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.runAsync(
          () => precacheImage(provider, tester.element(find.byType(Scaffold))),
        );
        await tester.pumpAndSettle();
        final view = RendererBinding.instance.renderViews.first;
        final rects = EaInspector.maskRects(view)!;
        bool covered(Rect r) => rects.any(
          (m) =>
              m.inflate(0.5).contains(r.topLeft) &&
              m.inflate(0.5).contains(r.bottomRight),
        );
        for (final k in ['box', 'shape', 'custom']) {
          expect(
            covered(tester.getRect(find.byKey(ValueKey(k)))),
            isTrue,
            reason: k,
          );
        }
        final custom = tester.getRect(find.byKey(const ValueKey('custom')));
        expect(
          rects.any((m) => m == custom),
          isTrue,
          reason: 'own area, not the page',
        );
        expect(_largestMask(rects, view.size), lessThan(0.2));
        final (px, _, _) = await _frame(tester);
        expect(_count(px, _isRed), 0, reason: 'no image pixel recorded');
        expect(_count(px, _isBlue), greaterThan(200));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  testWidgets('Ink.image and Ink(decoration: image) are masked', (
    tester,
  ) async {
    late MemoryImage provider;
    await tester.runAsync(() async {
      final img = await _solid(_red, 40, 40);
      provider = MemoryImage(
        (await img.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List(),
      );
    });
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          backgroundColor: Colors.white,
          body: Column(
            children: [
              SizedBox(
                key: const ValueKey('ink-image'),
                width: 120,
                height: 80,
                child: Ink.image(image: provider, fit: BoxFit.fill),
              ),
              SizedBox(
                key: const ValueKey('ink-deco'),
                width: 120,
                height: 80,
                child: Ink(
                  decoration: BoxDecoration(
                    image: DecorationImage(image: provider, fit: BoxFit.fill),
                  ),
                ),
              ),
              const SizedBox(
                width: 120,
                height: 80,
                child: ColoredBox(color: _blue),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => precacheImage(provider, tester.element(find.byType(Scaffold))),
    );
    await tester.pumpAndSettle();
    final (px, _, _) = await _frame(tester);
    expect(_count(px, _isRed), 0);
    expect(_count(px, _isBlue), greaterThan(200));
  });

  group('N3: routes that never painted', () {
    testWidgets('initialRoute deep link: frames are recorded and masked', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          initialRoute: '/catalog',
          onGenerateRoute: (s) => MaterialPageRoute<void>(
            settings: s,
            builder: (_) => Scaffold(
              backgroundColor: Colors.white,
              body: Column(
                children: [
                  Text(
                    'route ${s.name} CANARY-SECRET-7f3a',
                    style: const TextStyle(color: _red, fontSize: 30),
                  ),
                  const SizedBox(
                    width: 200,
                    height: 80,
                    child: ColoredBox(color: _blue),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final view = RendererBinding.instance.renderViews.first;
      expect(EaInspector.maskRects(view), isNotNull);
      final (px, _, _) = await _frame(tester);
      expect(_count(px, _isRed), 0);
      expect(_count(px, _isBlue), greaterThan(500));
    });

    test('frames dropped persistently are reported, not `recording`', () async {
      FakeRecorder? recorder;
      final rig = await Rig.create(
        options: const ExperienceOptions(recordingEnabled: true),
        recorderFactory: (h) => recorder = FakeRecorder(h),
      );
      addTearDown(rig.close);
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      String state() =>
          (((rig.transport.decoded.last['session']! as Map)['sampling']!
                      as Map)['recording']
                  as Map)['state']!
              as String;
      expect(state(), 'recording');
      final health = recorder!.h as RecorderHealth;
      for (var i = 0; i < ExperienceEngine.framesFailingLimit; i++) {
        health.frameDropped();
      }
      rig.engine.track('x', null, rig.m, rig.w);
      await rig.flush();
      expect(state(), 'unsupported_platform', reason: 'no frame stored yet');
      exportFixture('batch-10-frames-missing.json', rig.transport.batches.last);
      health.frameCaptured();
      rig.engine.track('y', null, rig.m, rig.w);
      await rig.flush();
      expect(state(), 'recording');
      await recorder!.emit(1);
      for (var i = 0; i < ExperienceEngine.framesFailingLimit; i++) {
        health.frameDropped();
      }
      rig.engine.track('z', null, rig.m, rig.w);
      await rig.flush();
      expect(state(), 'partial', reason: 'some frames were stored');
    });
  });

  group('D44: cards with any separator', () {
    test('route segments, element keys, names and values', () {
      for (final c in cardVariants) {
        expect(EaNormalize.screenKey('/pay/$c'), '/pay/:redacted', reason: c);
        expect(EaNormalize.containsCard(c), isTrue, reason: c);
        final key = EaNormalize.elementKey('key:pay.$c')!;
        expect(EaNormalize.containsCard(key), isFalse, reason: key);
        expect(EaNormalize.devKey('key', 'pay.$c'), startsWith('key#'));
        expect(EaPrivacy.scrubText('ref $c ok'), isNot(contains('1111')));
        expect(EaNormalize.looksSensitive('paid $c'), isTrue, reason: c);
      }
      expect(
        EaNormalize.elementKey('key:pay.4111.1111.1111.1111'),
        'key:pay.:redacted',
      );
      // Not cards: short numbers, non-Luhn runs, dates.
      expect(EaNormalize.containsCard('order 12345'), isFalse);
      expect(EaNormalize.containsCard('1234 5678 9012 3456'), isFalse);
      expect(EaNormalize.containsCard('2026-12-19'), isFalse);
      expect(EaNormalize.screenKey('/product/shoes'), '/product/shoes');
    });

    test('nothing leaves the engine', () async {
      final rig = await Rig.create();
      addTearDown(rig.close);
      rig.engine.start();
      rig.engine.newVisit('/home', 'initial', null, rig.m, rig.w);
      for (final c in cardVariants) {
        rig.engine.newVisit('/pay/$c', 'navigation', 'push', rig.m, rig.w);
        rig.engine.track('paid $c', {'plan': 'card $c'}, rig.m, rig.w);
        rig.engine.outcome(
          'checkout.$c',
          OutcomeStatus.success,
          {'plan': c},
          rig.m,
          rig.w,
        );
      }
      await rig.flush();
      expect(rig.transport.batches, isNotEmpty);
      var customs = 0;
      for (final b in rig.transport.batches) {
        expectNoCard(b);
        expectNoCanary(b);
        final j = jsonDecode(utf8.decode(b)) as Map;
        customs += (j['events'] as List)
            .where((e) => (e as Map)['type'] == 'custom')
            .length;
        expect(j['routeMode'], 'native');
      }
      // Names carrying a card are refused, as the backend does.
      expect(customs, 0);
      exportFixture('batch-11-card-variants.json', rig.transport.batches.last);
    });
  });

  group('transport', () {
    test('any 2xx is success; 409 session_unknown waits 30 s by default', () {
      for (final s in [200, 201, 202, 204]) {
        expect(EaSendResult.classify(s, null, null), isA<EaOk>(), reason: '$s');
      }
      final r =
          EaSendResult.classify(409, {'reason': 'session_unknown'}, null)
              as EaRetry;
      expect(r.retryAfter, const Duration(seconds: 30));
      final ra =
          EaSendResult.classify(409, {
                'reason': 'session_unknown',
              }, const Duration(seconds: 5))
              as EaRetry;
      expect(ra.retryAfter, const Duration(seconds: 5));
    });

    test('a 202 without body still acknowledges the recording', () async {
      FakeRecorder? recorder;
      final rig = await Rig.create(
        options: const ExperienceOptions(recordingEnabled: true),
        recorderFactory: (h) => recorder = FakeRecorder(h),
      );
      addTearDown(rig.close);
      rig.transport.script.add((_) => EaSendResult.classify(202, null, null));
      rig.engine.start();
      rig.engine.newVisit('/a', 'initial', null, rig.m, rig.w);
      await rig.flush();
      await recorder!.emit(1);
      await rig.flush();
      expect(rig.transport.chunks, hasLength(1));
      expect(rig.engine.stats.rejected, 0);
    });
  });

  group('consent getter before start', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('bugcapsule-ea-c-');
      BugCapsule.debugOverrides = BugCapsuleTestOverrides(
        storageDirectory: dir,
        transport: ConfigTransport(backendConfig()),
      );
    });

    tearDown(() async {
      await BugCapsuleExperience.resetForTest();
      await BugCapsule.resetForTest();
      BugCapsule.debugOverrides = null;
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    Future<void> init() async {
      await BugCapsule.init(
        config: const BugCapsuleConfig(
          appVersion: '2.4.0',
          appBuild: '42',
          mode: CaptureMode.qa,
          autoCaptureOnFailure: false,
          backend: BugCapsuleBackendConfig(
            url: 'https://bugcapsule.test',
            ingestKey: 'bci_test',
          ),
        ),
        appRunner: () {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }

    test('reflects consent.json in a new process', () async {
      await init();
      BugCapsuleExperience.debugOverrides = ExperienceTestOverrides(
        transport: FakeTransport(),
        timers: ManualTimers(),
      );
      await BugCapsuleExperience.start();
      await BugCapsuleExperience.setConsent(analytics: true, recording: true);
      // New process, start() not called yet.
      await BugCapsuleExperience.resetForTest();
      await BugCapsule.resetForTest();
      expect(ExperienceLink.savedConsent, isNull);
      await init();
      final c = BugCapsuleExperience.consent;
      expect(c.analytics, isTrue);
      expect(c.recording, isTrue);
      await BugCapsuleExperience.setConsent(recording: false);
      expect(BugCapsuleExperience.consent.recording, isFalse);
      expect(BugCapsuleExperience.consent.analytics, isTrue);
    });
  });
}

/// A decoration type the SDK does not know (it could paint anything).
class _OddDecoration extends Decoration {
  const _OddDecoration();
  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _OddPainter();
}

class _OddPainter extends BoxPainter {
  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    canvas.drawRect(offset & configuration.size!, Paint()..color = _red);
  }
}
