import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/src/experience/engine.dart' show RecorderHost;
import 'package:bug_capsule/src/experience/experience.dart'
    show ExperienceTestOverrides;
import 'package:bug_capsule/src/experience/inspector.dart';
import 'package:bug_capsule/src/experience/recorder.dart';
import 'package:bug_capsule/src/experience/scrub_worker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'ea_test_kit.dart' as kit;
import 'runtime_test.dart' show ConfigTransport;

/// A recorder host that keeps the chunks the real FrameRecorder closes.
class CollectingHost implements RecorderHost {
  final List<List<int>> chunks = [];
  int _index = 0;
  @override
  bool get maskAllText => true;
  @override
  int get quality => 60;
  @override
  double get fps => 2;
  @override
  int get bufferMs => 30000;
  @override
  String get sessionId => '3b241101-e2bb-4255-8caf-4136c566a962';
  @override
  int t(int mono) => mono;
  @override
  String? screenVisitId() => '7d0b6a2e-58a3-4c1e-9e43-2a1f0b6c9d12';
  @override
  int nextChunkIndex() => _index++;
  @override
  Future<bool> store(List<int> gzipped) async {
    chunks.add(gzipped);
    return true;
  }

  @override
  bool active() => true;
  @override
  void log(String message) {}
}

const _red = Color(0xFFE53935);

Widget sensitiveScreen() => MaterialApp(
  debugShowCheckedModeBanner: false,
  home: Scaffold(
    backgroundColor: Colors.white,
    body: Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 40),
          const Text(
            'CANARY-SECRET-7f3a',
            key: ValueKey('secret-text'),
            style: TextStyle(color: _red, fontSize: 30),
          ),
          SizedBox(
            width: 300,
            child: TextField(
              key: const ValueKey('password'),
              obscureText: true,
              controller: TextEditingController(text: 'hunter2-Pa55word!'),
            ),
          ),
          const BugCapsuleMask(
            child: SizedBox(
              key: ValueKey('masked-box'),
              width: 200,
              height: 60,
              child: ColoredBox(color: _red),
            ),
          ),
          const SizedBox(
            key: ValueKey('visible-box'),
            width: 200,
            height: 60,
            child: ColoredBox(color: Color(0xFF1E88E5)),
          ),
        ],
      ),
    ),
  ),
);

void main() {
  late Directory dir;
  late ConfigTransport capture;
  late kit.FakeTransport ea;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('bugcapsule-ea-w-');
    capture = ConfigTransport(kit.backendConfig());
    ea = kit.FakeTransport();
    BugCapsule.debugOverrides = BugCapsuleTestOverrides(
      storageDirectory: dir,
      transport: capture,
    );
  });

  tearDown(() {
    BugCapsule.debugOverrides = null;
  });

  Future<void> boot(WidgetTester tester) async {
    await tester.runAsync(() async {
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
      BugCapsuleExperience.debugOverrides = ExperienceTestOverrides(
        transport: ea,
        timers: kit.ManualTimers(),
        // D68 c, as on the web: capture on the UI isolate, scrub in slices
        // (here between microtasks, which pumps run), 250 ms per event.
        scrubber: () =>
            EaSlicedScrubber(Redactor.new, between: () => Future<void>.value()),
      );
      await BugCapsuleExperience.setConsent(analytics: true);
      final s = await BugCapsuleExperience.start();
      expect(s.state, ExperienceState.active);
    });
  }

  /// Runs [op] until done, alternating real time (file IO) and pumps (the
  /// fake-zone microtasks that IO started from pointer handlers resolves).
  Future<void> drive(WidgetTester tester, Future<void> Function() op) async {
    var done = false;
    Object? error;
    unawaited(
      op().then(
        (_) => done = true,
        onError: (Object e) {
          error = e;
          done = true;
        },
      ),
    );
    // R-5: bounded by wall time, not a count of slices, so a loaded host
    // (file IO) still finishes.
    final sw = Stopwatch()..start();
    while (!done && sw.elapsed < const Duration(seconds: 60)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    if (error != null) throw error!;
    expect(done, isTrue, reason: 'operation did not finish');
  }

  Future<void> shutdown(WidgetTester tester) async {
    await drive(tester, BugCapsuleExperience.resetForTest);
    await tester.runAsync(() async {
      await BugCapsule.resetForTest();
      for (var i = 0; i < 20 && dir.existsSync(); i++) {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
    });
  }

  Future<List<Map<String, Object?>>> flushed(WidgetTester tester) async {
    await drive(tester, BugCapsuleExperience.flush);
    await drive(tester, BugCapsuleExperience.flush);
    return ea.events;
  }

  testWidgets('taps, drags, long press and navigation become analytics '
      'events with stable keys and no text', (tester) async {
    await boot(tester);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        navigatorObservers: [BugCapsuleNavigatorObserver()],
        onGenerateRoute: (s) => MaterialPageRoute<void>(
          settings: s,
          builder: (context) => s.name == '/'
              ? Scaffold(
                  body: Column(
                    children: [
                      ElevatedButton(
                        key: const ValueKey('checkout'),
                        onPressed: () => Navigator.of(
                          context,
                        ).pushNamed('/orders/9f8e7d6c5b4a39281706f5e4d3c2b1a0'),
                        child: const Text('Pay CANARY-SECRET-7f3a'),
                      ),
                      ListTile(
                        title: const Text('4111 1111 1111 1111'),
                        onLongPress: () {},
                      ),
                    ],
                  ),
                )
              : Scaffold(
                  body: ListView(
                    key: const ValueKey('orders'),
                    children: [
                      for (var i = 0; i < 60; i++)
                        SizedBox(height: 60, child: Text('row $i 482913')),
                    ],
                  ),
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // A long press with real timestamps (tester.longPress sends none).
    final tile = tester.getCenter(find.byType(ListTile));
    final g = await tester.createGesture();
    await g.down(tile, timeStamp: const Duration(seconds: 10));
    await tester.pump(const Duration(milliseconds: 700));
    await g.up(timeStamp: const Duration(seconds: 10, milliseconds: 700));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('checkout')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('orders')), findsOneWidget);

    // A drag on a list is a scroll, never a tap.
    await tester.drag(
      find.byKey(const ValueKey('orders')),
      const Offset(0, -900),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 700));

    nav.currentState!.pop();
    await tester.pumpAndSettle();

    final events = await flushed(tester);
    final types = [for (final e in events) e['type']];
    expect(types.where((t) => t == 'ui.tap'), hasLength(1));
    expect(types, contains('ui.long_press'));
    expect(types, contains('ui.scroll'));
    expect(types, isNot(contains('ui.swipe')));

    final tap = events.singleWhere((e) => e['type'] == 'ui.tap');
    final el = tap['element']! as Map;
    expect(el['key'], 'key:checkout');
    expect(el['role'], 'button');
    expect(el.containsKey('label'), isFalse, reason: 'elementText is off');
    expect(tap['screenKey'], '/');
    final pos = tap['pos']! as Map;
    expect(pos['x'], inInclusiveRange(0, 1));
    expect(pos['relX'], inInclusiveRange(0, 1));

    final lp = events.singleWhere((e) => e['type'] == 'ui.long_press');
    expect((lp['element']! as Map)['role'], 'listitem');
    expect((lp['props']! as Map)['durationMs'], 700);

    final views = [
      for (final e in events)
        if (e['type'] == 'screen.view') e['screenKey'],
    ];
    expect(views, ['/', '/orders/:id', '/']);
    final navs = [
      for (final e in events)
        if (e['type'] == 'nav.change') (e['props']! as Map)['kind'],
    ];
    expect(navs, ['push', 'pop']);
    final scroll = events.firstWhere((e) => e['type'] == 'ui.scroll');
    expect(scroll['screenKey'], '/orders/:id');
    expect((scroll['props']! as Map)['maxDepth'], greaterThan(0.2));
    expect(
      events.any((e) => e['type'] == 'ui.response'),
      isTrue,
      reason: 'the checkout tap navigated',
    );
    for (final b in ea.batches) {
      kit.expectNoCanary(b);
    }
    kit.exportFixture('batch-06-widgets.json', ea.batches.last);
    await shutdown(tester);
  });

  testWidgets('GoRouter: route patterns and back navigation', (tester) async {
    await boot(tester);
    final integration = BugCapsuleGoRouter();
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const Text('home')),
        GoRoute(path: '/product/:id', builder: (_, _) => const Text('product')),
      ],
    );
    integration.attach(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    router.go('/product/42?token=CANARY-SECRET-7f3a');
    await tester.pumpAndSettle();
    router.go('/');
    await tester.pumpAndSettle();
    final events = await flushed(tester);
    final views = [
      for (final e in events)
        if (e['type'] == 'screen.view') e['screenKey'],
    ];
    expect(views, ['/', '/product/:id', '/']);
    final navs = [
      for (final e in events)
        if (e['type'] == 'nav.change') (e['props']! as Map)['kind'],
    ];
    expect(navs, ['push', 'back']);
    for (final b in ea.batches) {
      kit.expectNoCanary(b);
    }
    await shutdown(tester);
  });

  testWidgets('mask rects cover text, inputs and BugCapsuleMask; not other '
      'boxes', (tester) async {
    await tester.pumpWidget(sensitiveScreen());
    final view = RendererBinding.instance.renderViews.first;
    final rects = EaInspector.maskRects(view)!;
    Rect boxOf(Key k) => tester.getRect(find.byKey(k));
    bool covered(Rect r) => rects.any(
      (m) =>
          m.inflate(0.5).contains(r.topLeft) &&
          m.inflate(0.5).contains(r.bottomRight),
    );
    expect(covered(boxOf(const ValueKey('secret-text'))), isTrue);
    expect(covered(boxOf(const ValueKey('masked-box'))), isTrue);
    final input = tester.getRect(find.byType(EditableText));
    expect(covered(input), isTrue);
    final visible = boxOf(const ValueKey('visible-box'));
    expect(rects.any((m) => m.overlaps(visible.deflate(1))), isFalse);
  });

  testWidgets('recorded frames are masked before encoding (real recorder)', (
    tester,
  ) async {
    await tester.pumpWidget(sensitiveScreen());
    final host = CollectingHost();
    var mono = 1000;
    await tester.runAsync(() async {
      // Built in the real zone: its futures must not wait on fake time.
      final recorder = FrameRecorder(
        host,
        mono: () => mono,
        foreground: () => true,
        compute: <R>(R Function() work) async => work(),
      );
      recorder.start(true);
      expect(await recorder.captureNow(force: true), isTrue);
      mono += 600;
      recorder.stop();
      await recorder.settle();
    });
    expect(host.chunks, hasLength(1));
    final raw = gzip.decode(host.chunks.single);
    kit.expectNoCanary(raw);
    final chunk = jsonDecode(utf8.decode(raw)) as Map<String, Object?>;
    final frame = ((chunk['data']! as Map)['frames']! as List).single as Map;
    expect(frame['masked'], isTrue);
    final jpeg = base64Decode(frame['base64']! as String);
    expect(jpeg.sublist(0, 2), [0xff, 0xd8]);

    // Decode the JPEG and look at the pixels.
    late Uint8List px;
    late int w;
    late int h;
    await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(jpeg);
      final fi = await codec.getNextFrame();
      w = fi.image.width;
      h = fi.image.height;
      final bd = await fi.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      px = bd!.buffer.asUint8List();
      fi.image.dispose();
    });
    expect(w, frame['w']);
    final logical = RendererBinding.instance.renderViews.first.size;
    final scale = w / logical.width;
    (int, int, int) at(Offset o) {
      final x = (o.dx * scale).round().clamp(0, w - 1);
      final y = (o.dy * scale).round().clamp(0, h - 1);
      final i = (y * w + x) * 4;
      return (px[i], px[i + 1], px[i + 2]);
    }

    bool isGray((int, int, int) c) =>
        (c.$1 - eaMaskGray).abs() < 14 &&
        (c.$2 - eaMaskGray).abs() < 14 &&
        (c.$3 - eaMaskGray).abs() < 14;
    // Masked areas are flat gray: no red text, no red box.
    for (final k in ['secret-text', 'masked-box']) {
      final r = tester.getRect(find.byKey(ValueKey(k))).deflate(4);
      for (final p in [r.center, r.topLeft, r.bottomRight, r.centerLeft]) {
        expect(isGray(at(p)), isTrue, reason: '$k at $p: ${at(p)}');
      }
    }
    // Unmasked content stays visible (the recording is not blank).
    final blue = at(
      tester.getRect(find.byKey(const ValueKey('visible-box'))).center,
    );
    expect(blue.$3, greaterThan(150));
    expect(blue.$1, lessThan(100));
    kit.exportFixture('chunk-02-real-recorder.json', raw);
  });
}
