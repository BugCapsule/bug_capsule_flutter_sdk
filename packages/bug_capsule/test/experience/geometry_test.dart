// EA-58 (r2-contract v0.13, D133): mobile heatmap geometry on Flutter.
// A tap, double tap or long press inside the nearest vertical scrollable
// carries `view.{w,h,scrollY,docH}` (window frame) and `pos.docY`; one on
// fixed chrome carries neither. `ui.scroll` reports the scrollable's own
// height, an offset from its minimum extent, and a document height only
// for a vertical scroll. A tap's layout direction is its control's own
// `Directionality`, read when it is touched. Numbers only, never text.
import 'dart:async';
import 'dart:io';

import 'package:bug_capsule/bug_capsule.dart';
import 'package:bug_capsule/src/experience/experience.dart'
    show ExperienceTestOverrides;
import 'package:bug_capsule/src/experience/scrub_worker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'ea_test_kit.dart' as kit;
import 'runtime_test.dart' show ConfigTransport;

const _row = 50.0;

/// [n] full-width tappable rows (a Column, so rows sit at known offsets).
Widget _rows(String prefix, int n, {double height = _row}) => Column(
  mainAxisSize: MainAxisSize.min,
  children: [
    for (var i = 0; i < n; i++)
      GestureDetector(
        key: ValueKey('$prefix-$i'),
        onTap: () {},
        onDoubleTap: () {},
        onLongPress: () {},
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: const ColoredBox(color: Color(0xFF90A4AE)),
        ),
      ),
  ],
);

void main() {
  late Directory dir;
  late kit.FakeTransport ea;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('bugcapsule-ea-geo-');
    ea = kit.FakeTransport();
    BugCapsule.debugOverrides = BugCapsuleTestOverrides(
      storageDirectory: dir,
      transport: ConfigTransport(kit.backendConfig()),
    );
  });

  tearDown(() {
    BugCapsule.debugOverrides = null;
  });

  Future<void> boot(WidgetTester tester, {bool isolate = false}) async {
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
        scrubber: () =>
            EaSlicedScrubber(Redactor.new, between: () => Future<void>.value()),
      );
      await BugCapsuleExperience.setConsent(analytics: true);
      final s = await BugCapsuleExperience.start();
      expect(s.state, ExperienceState.active);
    });
  }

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

  Future<void> show(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        navigatorObservers: [BugCapsuleNavigatorObserver()],
        home: home,
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The events of [type] on element [key], in order.
  List<Map<String, Object?>> on(
    List<Map<String, Object?>> events,
    String type,
    String key,
  ) => [
    for (final e in events)
      if (e['type'] == type && (e['element'] as Map?)?['key'] == 'key:$key') e,
  ];

  Future<void> doubleTap(WidgetTester tester, Offset at, int ms) async {
    // Two pointers, as two fingers-down would be: one pointer id cannot
    // re-enter the gesture arena its first tap still holds.
    final a = await tester.createGesture();
    await a.down(at, timeStamp: Duration(milliseconds: ms));
    await a.up(timeStamp: Duration(milliseconds: ms + 40));
    await tester.pump(const Duration(milliseconds: 80));
    final b = await tester.createGesture();
    await b.down(at, timeStamp: Duration(milliseconds: ms + 120));
    await b.up(timeStamp: Duration(milliseconds: ms + 160));
    await tester.pumpAndSettle();
  }

  Future<void> longPress(WidgetTester tester, Offset at, int ms) async {
    final g = await tester.createGesture();
    await g.down(at, timeStamp: Duration(milliseconds: ms));
    await tester.pump(const Duration(milliseconds: 700));
    await g.up(timeStamp: Duration(milliseconds: ms + 700));
    await tester.pumpAndSettle();
  }

  /// Drags [finder] by [by], then stops the scrollable at [to] (a jump ends
  /// any fling or page snap) before its `ui.scroll` is reported, 600 ms
  /// after the drag: the report then reads a known offset.
  Future<void> dragTo(
    WidgetTester tester,
    Finder finder,
    Offset by,
    ScrollController c,
    double to,
  ) async {
    await tester.drag(finder, by);
    await tester.pump(const Duration(milliseconds: 50));
    c.jumpTo(to);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
  }

  /// Boots, runs [body] and always shuts down, so one failure does not
  /// leave the SDK running for the next test.
  void geo(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      await boot(tester);
      try {
        await body(tester);
      } finally {
        await shutdown(tester);
      }
    });
  }

  geo('ListView under an AppBar: taps, double taps and long presses '
      'carry the window document frame; the AppBar carries none', (
    tester,
  ) async {
    final list = ScrollController();
    await show(
      tester,
      Scaffold(
        appBar: AppBar(
          actions: [
            IconButton(
              key: const ValueKey('cart'),
              onPressed: () {},
              icon: const Icon(Icons.shopping_cart),
            ),
          ],
        ),
        body: ListView(controller: list, children: [_rows('row', 100)]),
      ),
    );
    final window = tester.view.physicalSize / tester.view.devicePixelRatio;
    final listBox = tester.getRect(find.byType(ListView));
    final chrome = window.height - listBox.height;
    expect(chrome, greaterThan(0), reason: 'the AppBar is fixed chrome');
    const content = 100 * _row;
    final docH = content + chrome;

    list.jumpTo(1000);
    await tester.pumpAndSettle();
    final at = tester.getCenter(find.byKey(const ValueKey('row-25')));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 400));
    await doubleTap(
      tester,
      tester.getCenter(find.byKey(const ValueKey('row-26'))),
      20000,
    );
    await longPress(
      tester,
      tester.getCenter(find.byKey(const ValueKey('row-27'))),
      30000,
    );
    await tester.tap(find.byKey(const ValueKey('cart')));
    await tester.pump(const Duration(milliseconds: 400));

    // At the end of the content, reach is exactly 1.
    list.jumpTo(list.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final last = tester.getCenter(find.byKey(const ValueKey('row-99')));
    await tester.tapAt(last);
    await tester.pump(const Duration(milliseconds: 400));

    final events = await flushed(tester);
    final tap = on(events, 'ui.tap', 'row-25').single;
    expect(tap['view'], {
      'w': window.width.round(),
      'h': window.height.round(),
      'scrollY': 1000,
      'docH': docH.round(),
    });
    final pos = tap['pos']! as Map;
    expect(pos['docY'], closeTo((1000 + at.dy) / docH, 1e-4));
    // The document y lands on the row: row 25 spans 1250..1300 below the
    // chrome.
    final docPx = (pos['docY']! as num) * docH;
    expect(docPx - chrome, inInclusiveRange(25 * _row, 26 * _row));

    for (final (type, key) in [
      ('ui.double_tap', 'row-26'),
      ('ui.long_press', 'row-27'),
    ]) {
      final e = on(events, type, key).single;
      final v = e['view']! as Map;
      expect(v['scrollY'], 1000, reason: type);
      expect(v['docH'], docH.round(), reason: type);
      final y = (e['pos']! as Map)['docY']! as num;
      final row = int.parse(key.split('-').last);
      expect(
        y * docH - chrome,
        inInclusiveRange(row * _row, (row + 1) * _row),
        reason: type,
      );
    }

    final cart = on(events, 'ui.tap', 'cart').single;
    expect(cart.containsKey('view'), isFalse);
    expect((cart['pos']! as Map).containsKey('docY'), isFalse);

    final end = on(events, 'ui.tap', 'row-99').single;
    final ev = end['view']! as Map;
    final reach =
        ((ev['scrollY']! as num) + (ev['h']! as num)) / (ev['docH']! as num);
    expect(reach, closeTo(1, 1 / (ev['h']! as num)));
    // Numbers only: no text in the frame.
    for (final e in events.where((e) => e['view'] != null)) {
      for (final v in (e['view']! as Map).values) {
        expect(v is String && v != 'portrait' && v != 'landscape', isFalse);
      }
    }
  });

  geo('ui.scroll: the list\'s own height, offset from its minimum '
      'extent, docH only when vertical (horizontal PageView)', (tester) async {
    final pages = PageController();
    final list = ScrollController();
    await show(
      tester,
      Scaffold(
        appBar: AppBar(),
        body: Column(
          children: [
            SizedBox(
              height: 160,
              child: PageView(
                key: const ValueKey('pages'),
                controller: pages,
                children: [
                  for (var i = 0; i < 5; i++)
                    GestureDetector(
                      key: ValueKey('page-$i'),
                      onTap: () {},
                      child: const ColoredBox(color: Color(0xFFB0BEC5)),
                    ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                key: const ValueKey('list'),
                controller: list,
                children: [_rows('row', 80)],
              ),
            ),
          ],
        ),
      ),
    );
    final listH = tester.getRect(find.byKey(const ValueKey('list'))).height;

    await dragTo(
      tester,
      find.byKey(const ValueKey('pages')),
      const Offset(-500, 0),
      pages,
      1200,
    );
    // A tap in the carousel is not in a vertical document.
    await tester.tapAt(tester.getCenter(find.byKey(const ValueKey('pages'))));
    await tester.pump(const Duration(milliseconds: 400));
    await dragTo(
      tester,
      find.byKey(const ValueKey('list')),
      const Offset(0, -700),
      list,
      650,
    );

    final events = await flushed(tester);
    final scrolls = [
      for (final e in events)
        if (e['type'] == 'ui.scroll') e['view']! as Map,
    ];
    expect(scrolls, hasLength(2));
    final h = scrolls.firstWhere((v) => v.containsKey('scrollX'));
    expect(h.containsKey('docH'), isFalse, reason: 'horizontal: no docH');
    expect(h.containsKey('scrollY'), isFalse);
    expect(h['h'], 160);
    expect(h['scrollX'], 1200);

    final v = scrolls.firstWhere((v) => v.containsKey('scrollY'));
    expect(v['h'], listH.round());
    expect(v['scrollY'], 650);
    expect(v['docH'], (80 * _row).round());
    final reach =
        ((v['scrollY']! as num) + (v['h']! as num)) / (v['docH']! as num);
    expect(reach, lessThanOrEqualTo(1 + 1 / listH));

    final pageTap = events.singleWhere((e) => e['type'] == 'ui.tap');
    expect(pageTap.containsKey('view'), isFalse);
    expect((pageTap['pos']! as Map).containsKey('docY'), isFalse);
  });

  geo('nested: a carousel inside a list uses the list; an inner '
      'scrolling list uses itself; a non-scrolling inner list uses the outer', (
    tester,
  ) async {
    final outer = ScrollController();
    final inner = ScrollController();
    await show(
      tester,
      Scaffold(
        body: ListView(
          key: const ValueKey('outer'),
          controller: outer,
          children: [
            _rows('top', 4),
            SizedBox(
              height: 120,
              child: PageView(
                children: [
                  for (var i = 0; i < 3; i++)
                    GestureDetector(
                      key: ValueKey('card-$i'),
                      onTap: () {},
                      child: const ColoredBox(color: Color(0xFFCFD8DC)),
                    ),
                ],
              ),
            ),
            SizedBox(
              height: 200,
              child: ListView(
                key: const ValueKey('inner'),
                controller: inner,
                children: [_rows('in', 20)],
              ),
            ),
            ListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              children: [_rows('flat', 6)],
            ),
            _rows('tail', 20),
          ],
        ),
      ),
    );
    final window = tester.view.physicalSize / tester.view.devicePixelRatio;
    outer.jumpTo(100);
    inner.jumpTo(300);
    await tester.pumpAndSettle();
    final outerContent =
        outer.position.maxScrollExtent + outer.position.viewportDimension;

    await tester.tap(find.byKey(const ValueKey('card-0')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('in-8')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('flat-1')));
    await tester.pump(const Duration(milliseconds: 400));

    final events = await flushed(tester);
    final card = on(events, 'ui.tap', 'card-0').single['view']! as Map;
    expect(card['scrollY'], 100);
    expect(card['docH'], outerContent.round(), reason: 'outer list, no chrome');

    final inTap = on(events, 'ui.tap', 'in-8').single;
    final innerV = inTap['view']! as Map;
    expect(innerV['scrollY'], 300);
    // The inner list's content plus everything around it in the window.
    expect(innerV['docH'], (20 * _row + window.height - 200).round());

    final flat = on(events, 'ui.tap', 'flat-1').single['view']! as Map;
    expect(
      flat['scrollY'],
      100,
      reason: 'a list that cannot scroll is skipped',
    );
    expect(flat['docH'], outerContent.round());
  });

  geo('a reversed list measures from its visual top', (tester) async {
    final list = ScrollController();
    await show(
      tester,
      Scaffold(
        body: ListView(
          reverse: true,
          controller: list,
          children: [_rows('msg', 60)],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final max = list.position.maxScrollExtent;
    final vp = list.position.viewportDimension;
    // At its start (pixels 0) a reversed list shows the bottom of its
    // content: the visual offset from the top is the whole extent.
    final at = tester.getCenter(find.byKey(const ValueKey('msg-50')));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 400));
    await dragTo(
      tester,
      find.byType(ListView),
      const Offset(0, 600),
      list,
      200,
    );

    final events = await flushed(tester);
    final tap = on(events, 'ui.tap', 'msg-50').single;
    final v = tap['view']! as Map;
    expect(v['scrollY'], max.round());
    expect(v['docH'], (max + vp).round());
    final y = ((tap['pos']! as Map)['docY']! as num) * (max + vp);
    expect(y, inInclusiveRange(50 * _row, 51 * _row));
    final scroll =
        events.singleWhere((e) => e['type'] == 'ui.scroll')['view']! as Map;
    expect(scroll['scrollY'], (max - 200).round());
  });

  // EA-58b (D136): a reversed list's reach is in the same visual-top frame
  // as its tap positions: the deepest visible position is the bottom of the
  // viewport, measured from the top of the content. A list that is not
  // reversed keeps the reach it had.
  for (final reverse in [true, false]) {
    geo('reach of a ${reverse ? 'reversed' : 'normal'} list scrolled partway '
        'is the deepest visible visual-bottom position', (tester) async {
      final list = ScrollController();
      await show(
        tester,
        Scaffold(
          body: ListView(
            key: const ValueKey('list'),
            reverse: reverse,
            controller: list,
            children: [_rows('msg', 60)],
          ),
        ),
      );
      final p = list.position;
      final total = p.maxScrollExtent - p.minScrollExtent + p.viewportDimension;
      await dragTo(
        tester,
        find.byKey(const ValueKey('list')),
        Offset(0, reverse ? 300 : -300),
        list,
        900,
      );
      // The row under the viewport's bottom edge, and how far into it the
      // edge is: the document y of the deepest visible position.
      final box = tester.getRect(find.byKey(const ValueKey('list')));
      final bottom = box.bottom - 0.5;
      var row = -1;
      for (var i = 0; i < 60 && row < 0; i++) {
        final f = find.byKey(ValueKey('msg-$i'));
        if (f.evaluate().isEmpty) continue;
        final r = tester.getRect(f);
        if (r.top <= bottom && bottom < r.bottom) row = i;
      }
      expect(row, isNonNegative);
      final r = tester.getRect(find.byKey(ValueKey('msg-$row')));
      // The rows are one Column child, so they run top-down in both lists:
      // row i's visual top is i rows below the content top.
      final rowTop = row * _row;
      final deepest = rowTop + (box.bottom - r.top);

      final events = await flushed(tester);
      final scroll = events.singleWhere((e) => e['type'] == 'ui.scroll');
      final depth = (scroll['props']! as Map)['maxDepth']! as num;
      expect(depth, closeTo(deepest / total, 2e-4));
      expect(
        depth,
        closeTo(
          ((reverse ? p.maxScrollExtent - 900 : 900 - p.minScrollExtent) +
                  p.viewportDimension) /
              total,
          2e-4,
        ),
      );
      // The backend's own reach from the event's frame agrees.
      final v = scroll['view']! as Map;
      final reach =
          ((v['scrollY']! as num) + (v['h']! as num)) / (v['docH']! as num);
      expect(reach, closeTo(depth, 1 / (v['h']! as num)));
      if (reverse) expect(depth, lessThan(0.9), reason: 'not the list start');
    });
  }

  geo('slivers: a pinned SliverAppBar and a negative minimum extent', (
    tester,
  ) async {
    final list = ScrollController();
    const center = ValueKey<String>('center');
    await show(
      tester,
      Scaffold(
        body: CustomScrollView(
          controller: list,
          center: center,
          slivers: [
            // Before the center: scrolls into negative offsets.
            SliverToBoxAdapter(child: _rows('above', 6)),
            const SliverAppBar(key: center, pinned: true, expandedHeight: 120),
            SliverList(delegate: SliverChildListDelegate([_rows('item', 60)])),
          ],
        ),
      ),
    );
    final p = list.position;
    expect(p.minScrollExtent, lessThan(0));
    await tester.tap(find.byKey(const ValueKey('item-3')));
    await tester.pump(const Duration(milliseconds: 400));
    await dragTo(
      tester,
      find.byType(CustomScrollView),
      const Offset(0, 200),
      list,
      -120,
    );

    final events = await flushed(tester);
    final tap = on(events, 'ui.tap', 'item-3').single;
    final v = tap['view']! as Map;
    // At pixels 0 the document has already moved by -minScrollExtent.
    expect(v['scrollY'], (0 - p.minScrollExtent).round());
    final scroll =
        events.singleWhere((e) => e['type'] == 'ui.scroll')['view']! as Map;
    expect(scroll['scrollY'], (-120 - p.minScrollExtent).round());
    expect(scroll['scrollY'], greaterThanOrEqualTo(0));
    expect(
      scroll['docH'],
      (p.maxScrollExtent - p.minScrollExtent + p.viewportDimension).round(),
    );
  });

  geo('overscroll (pull to refresh) is clamped: docY stays a 0..1 fraction '
      'of docH', (tester) async {
    final list = ScrollController();
    await show(
      tester,
      Scaffold(
        body: ListView(
          controller: list,
          physics: const BouncingScrollPhysics(),
          children: [_rows('row', 40)],
        ),
      ),
    );
    final window = tester.view.physicalSize / tester.view.devicePixelRatio;
    list.jumpTo(-80);
    await tester.pump();
    expect(list.position.pixels, -80);
    final at = tester.getCenter(find.byKey(const ValueKey('row-2')));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    final events = await flushed(tester);
    final tap = on(events, 'ui.tap', 'row-2').single;
    final v = tap['view']! as Map;
    expect(v['scrollY'], 0);
    expect(v['docH'], (40 * _row).round());
    final docY = (tap['pos']! as Map)['docY']! as num;
    expect(docY, inInclusiveRange(0, 1));
    expect(docY, closeTo(at.dy / (40 * _row), 1e-4));
    expect(v['h'], window.height.round());
  });

  String dirOf(Map<String, Object?> e) =>
      (e['layoutRev']! as String).split(':')[1];

  // EA-58c (r2-contract v0.15, D140, QA EA-60a F-1): the direction in a
  // layoutRev is the screen's, never the touched control's.
  for (final pageLevel in [true, false]) {
    geo('an RTL screen (${pageLevel ? 'page' : 'app'}-level) with a forced-LTR '
        'field: every tap, scroll and view is rtl', (tester) async {
      final list = ScrollController();
      final page = Scaffold(
        body: ListView(
          key: const ValueKey('list'),
          controller: list,
          children: [
            ElevatedButton(
              key: const ValueKey('pay'),
              onPressed: () {},
              child: const SizedBox(width: 10, height: 10),
            ),
            // The usual phone / IBAN / OTP pattern in an Arabic app.
            Directionality(
              textDirection: TextDirection.ltr,
              child: Column(
                children: [
                  GestureDetector(
                    key: const ValueKey('phone'),
                    onTap: () {},
                    child: const SizedBox(
                      height: 60,
                      width: double.infinity,
                      child: ColoredBox(color: Color(0xFFB0BEC5)),
                    ),
                  ),
                  const SizedBox(
                    width: 300,
                    child: TextField(key: ValueKey('iban')),
                  ),
                ],
              ),
            ),
            _rows('row', 40),
          ],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          navigatorObservers: [BugCapsuleNavigatorObserver()],
          builder: pageLevel
              ? null
              : (context, child) => Directionality(
                  textDirection: TextDirection.rtl,
                  child: child!,
                ),
          home: pageLevel
              ? Directionality(textDirection: TextDirection.rtl, child: page)
              : page,
        ),
      );
      await tester.pumpAndSettle();
      for (final k in ['pay', 'phone', 'iban']) {
        await tester.tap(find.byKey(ValueKey(k)));
        await tester.pump(const Duration(milliseconds: 400));
      }
      await dragTo(
        tester,
        find.byKey(const ValueKey('list')),
        const Offset(0, -300),
        list,
        120,
      );
      final events = await flushed(tester);
      final taps = [
        for (final e in events)
          if (e['type'] == 'ui.tap') e,
      ];
      expect(taps, hasLength(3));
      expect(taps.map(dirOf), ['rtl', 'rtl', 'rtl']);
      expect(dirOf(events.singleWhere((e) => e['type'] == 'ui.scroll')), 'rtl');
      expect(
        dirOf(events.firstWhere((e) => e['type'] == 'screen.view')),
        'rtl',
      );
      // One layout group for the screen.
      final revs = {
        for (final e in events)
          if ((e['type']! as String).startsWith('ui.') ||
              e['type'] == 'screen.view')
            e['layoutRev'],
      };
      expect(revs, hasLength(1));
    });
  }

  geo('an LTR screen with an RTL island stays ltr (taps and scrolls)', (
    tester,
  ) async {
    final inner = ScrollController();
    await show(
      tester,
      Scaffold(
        body: ListView(
          children: [
            Directionality(
              textDirection: TextDirection.rtl,
              child: Column(
                children: [
                  ElevatedButton(
                    key: const ValueKey('rtl-btn'),
                    onPressed: () {},
                    child: const SizedBox(width: 10, height: 10),
                  ),
                  SizedBox(
                    height: 120,
                    child: ListView(
                      key: const ValueKey('rtl-list'),
                      controller: inner,
                      children: [_rows('rtl-row', 10)],
                    ),
                  ),
                ],
              ),
            ),
            _rows('row', 20),
          ],
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('rtl-btn')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('row-1')));
    await tester.pump(const Duration(milliseconds: 400));
    await dragTo(
      tester,
      find.byKey(const ValueKey('rtl-list')),
      const Offset(0, -60),
      inner,
      40,
    );
    final events = await flushed(tester);
    expect(dirOf(on(events, 'ui.tap', 'rtl-btn').single), 'ltr');
    expect(dirOf(on(events, 'ui.tap', 'row-1').single), 'ltr');
    final scroll = events.singleWhere((e) => e['type'] == 'ui.scroll');
    expect((scroll['view']! as Map)['h'], 120);
    expect(dirOf(scroll), 'ltr');
  });

  geo('a locale flip changes the next tap, scroll and screen view (no '
      'cache)', (tester) async {
    final rtl = ValueNotifier(false);
    final list = ScrollController();
    final nav = GlobalKey<NavigatorState>();
    Widget page() => Scaffold(
      body: ListView(
        key: const ValueKey('list'),
        controller: list,
        children: [
          ElevatedButton(
            key: const ValueKey('btn'),
            onPressed: () {},
            child: const SizedBox(width: 10, height: 10),
          ),
          _rows('row', 40),
        ],
      ),
    );
    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: rtl,
        // What a locale change does: the app's Directionality flips.
        builder: (_, r, _) => MaterialApp(
          debugShowCheckedModeBanner: false,
          navigatorKey: nav,
          navigatorObservers: [BugCapsuleNavigatorObserver()],
          builder: (context, child) => Directionality(
            textDirection: r ? TextDirection.rtl : TextDirection.ltr,
            child: child!,
          ),
          onGenerateRoute: (s) => MaterialPageRoute<void>(
            settings: s,
            builder: (_) => s.name == '/' ? page() : const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('btn')));
    await tester.pump(const Duration(milliseconds: 400));
    // Well within the old 5 s cache.
    rtl.value = true;
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('btn')));
    await tester.pump(const Duration(milliseconds: 400));
    await dragTo(
      tester,
      find.byKey(const ValueKey('list')),
      const Offset(0, -300),
      list,
      120,
    );
    unawaited(nav.currentState!.pushNamed('/next'));
    await tester.pumpAndSettle();

    final events = await flushed(tester);
    expect(on(events, 'ui.tap', 'btn').map(dirOf), ['ltr', 'rtl']);
    expect(dirOf(events.singleWhere((e) => e['type'] == 'ui.scroll')), 'rtl');
    final views = [
      for (final e in events)
        if (e['type'] == 'screen.view') dirOf(e),
    ];
    expect(views, ['ltr', 'rtl']);
  });

  // EA-58d (D143, QA EA-60c O-1, O-2, IndexedStack note): every event takes
  // the direction of the screen being recorded, the top page route of the
  // innermost visible navigator; popups take the page under them; hidden
  // IndexedStack tabs never own the screen.
  Future<void> tapKey(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(ValueKey(key)));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
  }

  Widget btn(String key, [VoidCallback? onPressed]) => ElevatedButton(
    key: ValueKey(key),
    onPressed: onPressed ?? () {},
    child: const SizedBox(width: 10, height: 10),
  );

  Widget field(String key) => Directionality(
    textDirection: TextDirection.ltr,
    child: SizedBox(width: 300, child: TextField(key: ValueKey(key))),
  );

  /// (what, screenKey, direction) of the taps and screen views.
  List<(Object?, Object?, String)> trail(List<Map<String, Object?>> events) {
    Object? what(Map<String, Object?> e) {
      if (e['type'] != 'ui.tap') return 'view';
      final el = e['element'] as Map?;
      return el?['key'];
    }

    return [
      for (final e in events)
        if (e['type'] == 'ui.tap' || e['type'] == 'screen.view')
          (what(e), e['screenKey'], dirOf(e)),
    ];
  }

  geo('nested tab navigators in an IndexedStack: the visible tab is the '
      'screen; taps, views and pushes in an RTL tab are rtl (O-2)', (
    tester,
  ) async {
    final tab = ValueNotifier(0);
    final navs = [GlobalKey<NavigatorState>(), GlobalKey<NavigatorState>()];
    Widget tabNav(int i) => Navigator(
      key: navs[i],
      observers: [BugCapsuleNavigatorObserver()],
      onGenerateInitialRoutes: (_, _) => [
        MaterialPageRoute<void>(
          settings: RouteSettings(name: '/qa/tab$i'),
          builder: (_) => Directionality(
            textDirection: i == 1 ? TextDirection.rtl : TextDirection.ltr,
            child: Scaffold(
              body: ListView(
                children: [
                  btn('t$i-btn'),
                  field('t$i-phone'),
                  _rows('t$i-row', 20),
                ],
              ),
            ),
          ),
        ),
      ],
    );
    await show(
      tester,
      ValueListenableBuilder<int>(
        valueListenable: tab,
        builder: (_, t, _) => Scaffold(
          body: IndexedStack(index: t, children: [tabNav(0), tabNav(1)]),
          bottomNavigationBar: BottomNavigationBar(
            currentIndex: t,
            onTap: (i) => tab.value = i,
            items: const [
              BottomNavigationBarItem(
                icon: Icon(Icons.home, key: ValueKey('tab0')),
                label: 'a',
              ),
              BottomNavigationBarItem(
                icon: Icon(Icons.person, key: ValueKey('tab1')),
                label: 'b',
              ),
            ],
          ),
        ),
      ),
    );
    await tapKey(tester, 't0-btn');
    await tapKey(tester, 'tab1');
    await tapKey(tester, 't1-btn');
    await tapKey(tester, 't1-phone');
    unawaited(
      navs[1].currentState!.push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/qa/tab1/detail'),
          builder: (_) => Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(body: Center(child: btn('detail-btn'))),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tapKey(tester, 'detail-btn');

    final events = await flushed(tester);
    final t = trail(events)..removeWhere((e) => e.$2 == '/');
    // The tab-bar tap belongs to the screen it was made on.
    final bar = t.indexWhere(
      (e) => e.$1 != 'view' && !'${e.$1}'.startsWith('key:t'),
    );
    expect(bar, 2);
    expect(t[bar].$2, '/qa/tab0');
    expect(t[bar].$3, 'ltr');
    expect([...t]..removeAt(bar), [
      ('view', '/qa/tab0', 'ltr'),
      ('key:t0-btn', '/qa/tab0', 'ltr'),
      ('view', '/qa/tab1', 'rtl'),
      ('key:t1-btn', '/qa/tab1', 'rtl'),
      ('key:t1-phone', '/qa/tab1', 'rtl'),
      ('view', '/qa/tab1/detail', 'rtl'),
      ('key:detail-btn', '/qa/tab1/detail', 'rtl'),
    ]);
    // Each screen is one layout.
    for (final key in ['/qa/tab0', '/qa/tab1', '/qa/tab1/detail']) {
      final revs = {
        for (final e in events)
          if (e['screenKey'] == key &&
              ((e['type']! as String).startsWith('ui.') ||
                  e['type'] == 'screen.view'))
            e['layoutRev'],
      };
      expect(revs, hasLength(1), reason: key);
    }
    final navKinds = [
      for (final e in events)
        if (e['type'] == 'nav.change')
          '${(e['props']! as Map)['to']} ${(e['props']! as Map)['kind']}',
    ];
    expect(
      navKinds,
      containsAllInOrder(['/qa/tab1 replace', '/qa/tab1/detail push']),
    );
  });

  geo('IndexedStack tab switching: each tab owns its own taps, the hidden '
      'tab never owns the screen', (tester) async {
    final tab = ValueNotifier(0);
    Widget tabNav(int i) => Navigator(
      observers: [BugCapsuleNavigatorObserver()],
      onGenerateInitialRoutes: (_, _) => [
        MaterialPageRoute<void>(
          settings: RouteSettings(name: '/tab$i'),
          builder: (_) => Scaffold(body: Center(child: btn('b$i'))),
        ),
      ],
    );
    await show(
      tester,
      ValueListenableBuilder<int>(
        valueListenable: tab,
        builder: (_, t, _) => Column(
          children: [
            Expanded(
              child: IndexedStack(
                index: t,
                children: [tabNav(0), tabNav(1), tabNav(2)],
              ),
            ),
            Row(
              children: [
                for (var i = 0; i < 3; i++) btn('go$i', () => tab.value = i),
              ],
            ),
          ],
        ),
      ),
    );
    await tapKey(tester, 'b0');
    await tapKey(tester, 'go2');
    await tapKey(tester, 'b2');
    await tapKey(tester, 'go1');
    await tapKey(tester, 'b1');
    await tapKey(tester, 'go0');
    await tapKey(tester, 'b0');

    final events = await flushed(tester);
    final taps = [
      for (final e in events)
        if (e['type'] == 'ui.tap')
          '${(e['element']! as Map)['key']}@${e['screenKey']}',
    ];
    expect(taps, [
      'key:b0@/tab0',
      'key:go2@/tab0',
      'key:b2@/tab2',
      'key:go1@/tab2',
      'key:b1@/tab1',
      'key:go0@/tab1',
      'key:b0@/tab0',
    ]);
    final views = [
      for (final e in events)
        if (e['type'] == 'screen.view') e['screenKey'],
    ];
    expect(views.where((v) => v != '/'), ['/tab0', '/tab2', '/tab1', '/tab0']);
  });

  for (final appRtl in [false, true]) {
    geo(
      'a dialog and a bottom sheet over an RTL page (${appRtl ? 'RTL' : 'LTR'} '
      'app) stay in the page\'s rtl layout (O-1)',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            navigatorObservers: [BugCapsuleNavigatorObserver()],
            builder: (context, child) => Directionality(
              textDirection: appRtl ? TextDirection.rtl : TextDirection.ltr,
              child: child!,
            ),
            onGenerateRoute: (s) => MaterialPageRoute<void>(
              settings: const RouteSettings(name: '/sheet-page'),
              builder: (context) => Directionality(
                textDirection: TextDirection.rtl,
                child: Scaffold(
                  body: Column(
                    children: [
                      btn('pay'),
                      btn(
                        'open-dlg',
                        () => showDialog<void>(
                          context: context,
                          builder: (c) => Center(
                            child: btn('dlg-ok', () => Navigator.pop(c)),
                          ),
                        ),
                      ),
                      btn(
                        'open-sheet',
                        () => showModalBottomSheet<void>(
                          context: context,
                          builder: (c) => SizedBox(
                            height: 200,
                            child: Center(
                              child: btn('sheet-ok', () => Navigator.pop(c)),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (final k in [
          'pay',
          'open-dlg',
          'dlg-ok',
          'open-sheet',
          'sheet-ok',
        ]) {
          await tapKey(tester, k);
        }
        final events = await flushed(tester);
        final taps = [
          for (final e in events)
            if (e['type'] == 'ui.tap') e,
        ];
        expect(taps, hasLength(5));
        for (final e in taps) {
          expect(dirOf(e), 'rtl', reason: '${(e['element'] as Map?)?['key']}');
          expect(e['screenKey'], '/sheet-page');
        }
        final revs = {
          for (final e in events)
            if (e['screenKey'] == '/sheet-page' &&
                ((e['type']! as String).startsWith('ui.') ||
                    e['type'] == 'screen.view'))
              e['layoutRev'],
        };
        expect(revs, hasLength(1));
      },
    );
  }

  geo('a full-screen page pushed over the tabs is the screen: the tabs '
      'under it are out of view', (tester) async {
    final root = GlobalKey<NavigatorState>();
    Widget tabNav(int i) => Navigator(
      observers: [BugCapsuleNavigatorObserver()],
      onGenerateInitialRoutes: (_, _) => [
        MaterialPageRoute<void>(
          settings: RouteSettings(name: '/tab$i'),
          builder: (_) => Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(body: Center(child: btn('b$i'))),
          ),
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        navigatorKey: root,
        navigatorObservers: [BugCapsuleNavigatorObserver()],
        onGenerateRoute: (s) => MaterialPageRoute<void>(
          settings: s,
          builder: (_) => s.name == '/settings'
              ? Scaffold(body: Center(child: btn('save')))
              : IndexedStack(children: [tabNav(0), tabNav(1)]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tapKey(tester, 'b0');
    unawaited(root.currentState!.pushNamed('/settings'));
    await tester.pumpAndSettle();
    await tapKey(tester, 'save');
    await tapKey(tester, 'save');

    final events = await flushed(tester);
    final taps = [
      for (final e in events)
        if (e['type'] == 'ui.tap')
          '${(e['element']! as Map)['key']}@${e['screenKey']}:${dirOf(e)}',
    ];
    expect(taps, [
      'key:b0@/tab0:rtl',
      'key:save@/settings:ltr',
      'key:save@/settings:ltr',
    ]);
  });

  // EA-58e (QA EA-60d G-1, D145 b): with the GoRouter integration attached,
  // screens come only from GoRouter's full matched location template;
  // navigator observers on its shells keep route stacks, visibility and
  // direction, but never name a screen.
  Future<List<String>> shellRun(
    WidgetTester tester, {
    required bool branchObservers,
  }) async {
    List<NavigatorObserver> obs() =>
        branchObservers ? [BugCapsuleNavigatorObserver()] : const [];
    Widget rtlPage(List<Widget> children) => Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(body: Column(children: children)),
    );
    final router = GoRouter(
      initialLocation: '/home',
      observers: [BugCapsuleNavigatorObserver()],
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (c, s, shell) => Scaffold(
            body: shell,
            bottomNavigationBar: BottomNavigationBar(
              currentIndex: shell.currentIndex,
              onTap: shell.goBranch,
              items: const [
                BottomNavigationBarItem(
                  icon: Icon(Icons.home, key: ValueKey('g0')),
                  label: 'a',
                ),
                BottomNavigationBarItem(
                  icon: Icon(Icons.person, key: ValueKey('g1')),
                  label: 'b',
                ),
              ],
            ),
          ),
          branches: [
            StatefulShellBranch(
              observers: obs(),
              routes: [
                GoRoute(
                  path: '/home',
                  builder: (_, _) =>
                      Scaffold(body: Center(child: btn('h-btn'))),
                ),
              ],
            ),
            StatefulShellBranch(
              observers: obs(),
              routes: [
                GoRoute(
                  path: '/profile',
                  builder: (_, _) => rtlPage([btn('p-btn')]),
                  routes: [
                    GoRoute(
                      path: 'detail',
                      builder: (_, _) =>
                          rtlPage([btn('pd-btn'), field('pd-iban')]),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );
    BugCapsuleGoRouter().attach(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await tapKey(tester, 'h-btn');
    await tapKey(tester, 'g1');
    await tapKey(tester, 'p-btn');
    router.go('/profile/detail?token=synthQueryToken058');
    await tester.pumpAndSettle();
    await tapKey(tester, 'pd-btn');
    await tapKey(tester, 'pd-iban');
    await tapKey(tester, 'g0');
    final events = await flushed(tester);
    final screens = {
      for (final e in events)
        if (e['screenKey'] != null && e['screenKey'] != '/') e['screenKey'],
    };
    expect(screens, {'/home', '/profile', '/profile/detail'});
    for (final e in events) {
      expect('${e['props']}', isNot(contains('synthQueryToken058')));
    }
    return [
      for (final e in events)
        if (e['screenKey'] != '/' &&
            (e['type'] == 'ui.tap' || e['type'] == 'screen.view'))
          '${e['type'] == 'ui.tap' ? (e['element']! as Map)['key'] : 'view'}'
              '@${e['screenKey']}:${dirOf(e)}',
    ];
  }

  geo('GoRouter StatefulShellRoute with observers on every branch: one '
      'screen per full path, rtl where the page is', (tester) async {
    final trail = await shellRun(tester, branchObservers: true);
    expect(trail, [
      'view@/home:ltr',
      'key:h-btn@/home:ltr',
      trail[2],
      'view@/profile:rtl',
      'key:p-btn@/profile:rtl',
      'view@/profile/detail:rtl',
      'key:pd-btn@/profile/detail:rtl',
      'key:pd-iban@/profile/detail:rtl',
      trail[8],
      'view@/home:ltr',
    ]);
    expect(trail[2], startsWith('type:'));
    expect(trail[8], endsWith('@/profile/detail:rtl'));
  });

  geo('GoRouter StatefulShellRoute without branch observers: screens are '
      'still the full paths; direction falls back (recorded)', (tester) async {
    final trail = await shellRun(tester, branchObservers: false);
    // Recorded result: only the root navigator is observed (its top page
    // is the shell). Screens are still one per full path, and the visible
    // page's Directionality is found by the fallback search, but the view
    // of `/home` after switching back reads `rtl`: without branch
    // observers the hidden profile branch is not excluded at that moment.
    // Observers on the branches (previous test) give `/home:ltr`.
    expect(trail.map((t) => t.split('@').last).toList(), [
      '/home:ltr',
      '/home:ltr',
      '/home:ltr',
      '/profile:rtl',
      '/profile:rtl',
      '/profile/detail:rtl',
      '/profile/detail:rtl',
      '/profile/detail:rtl',
      '/profile/detail:rtl',
      '/home:rtl',
    ]);
  });

  geo('GoRouter ShellRoute with an observer: full paths, rtl on the RTL '
      'page including its forced-LTR field', (tester) async {
    final router = GoRouter(
      initialLocation: '/a',
      observers: [BugCapsuleNavigatorObserver()],
      routes: [
        ShellRoute(
          observers: [BugCapsuleNavigatorObserver()],
          builder: (c, s, child) => Scaffold(body: child),
          routes: [
            GoRoute(
              path: '/a',
              builder: (_, _) => Center(child: btn('a-btn')),
            ),
            GoRoute(
              path: '/b',
              builder: (_, _) => Directionality(
                textDirection: TextDirection.rtl,
                child: Column(children: [btn('b-btn'), field('b-iban')]),
              ),
            ),
          ],
        ),
      ],
    );
    BugCapsuleGoRouter().attach(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await tapKey(tester, 'a-btn');
    router.go('/b');
    await tester.pumpAndSettle();
    await tapKey(tester, 'b-btn');
    await tapKey(tester, 'b-iban');
    final events = await flushed(tester);
    final trail = [
      for (final e in events)
        if (e['screenKey'] != '/' &&
            (e['type'] == 'ui.tap' || e['type'] == 'screen.view'))
          '${e['type'] == 'ui.tap' ? (e['element']! as Map)['key'] : 'view'}'
              '@${e['screenKey']}:${dirOf(e)}',
    ];
    expect(trail, [
      'view@/a:ltr',
      'key:a-btn@/a:ltr',
      'view@/b:rtl',
      'key:b-btn@/b:rtl',
      'key:b-iban@/b:rtl',
    ]);
  });

  geo('GoRouter: started after the router shows a branch sub-route, the '
      'initial screen is the full path, not the branch page', (tester) async {
    await drive(tester, BugCapsuleExperience.stop);
    final router = GoRouter(
      initialLocation: '/profile/detail',
      observers: [BugCapsuleNavigatorObserver()],
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (c, s, shell) => Scaffold(body: shell),
          branches: [
            StatefulShellBranch(
              observers: [BugCapsuleNavigatorObserver()],
              routes: [GoRoute(path: '/home', builder: (_, _) => btn('h-btn'))],
            ),
            StatefulShellBranch(
              observers: [BugCapsuleNavigatorObserver()],
              routes: [
                GoRoute(
                  path: '/profile',
                  builder: (_, _) => btn('p-btn'),
                  routes: [
                    GoRoute(
                      path: 'detail',
                      builder: (_, _) => Center(child: btn('pd-btn')),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );
    BugCapsuleGoRouter().attach(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await drive(tester, BugCapsuleExperience.start);
    await tester.pumpAndSettle();
    await tapKey(tester, 'pd-btn');
    final events = await flushed(tester);
    final keys = {
      for (final e in events)
        if (e['screenKey'] != null && e['screenKey'] != '/') e['screenKey'],
    };
    expect(keys, isNot(contains('detail')));
    expect(
      on(events, 'ui.tap', 'pd-btn').single['screenKey'],
      '/profile/detail',
    );
  });

  // EA-58f (QA EA-60e H-1, D148 b): with GoRouter attached, only the pages
  // GoRouter builds are named by it; an imperative `Navigator.push` of a
  // pageless route (from the branch or the root navigator) is a screen, as
  // in a plain Navigator, and popping it returns to GoRouter's screen.
  for (final root in [false, true]) {
    geo('GoRouter + imperative Navigator.push from the '
        '${root ? 'root' : 'branch'} navigator: its own screen, then back '
        'to the full path', (tester) async {
      final router = GoRouter(
        initialLocation: '/home',
        observers: [BugCapsuleNavigatorObserver()],
        routes: [
          StatefulShellRoute.indexedStack(
            builder: (c, s, shell) => Scaffold(body: shell),
            branches: [
              StatefulShellBranch(
                observers: [BugCapsuleNavigatorObserver()],
                routes: [
                  GoRoute(
                    path: '/home',
                    builder: (c, _) => Scaffold(
                      body: Column(
                        children: [
                          btn('h-btn'),
                          ElevatedButton(
                            key: const ValueKey('h-imp'),
                            onPressed: () =>
                                Navigator.of(c, rootNavigator: root).push(
                                  MaterialPageRoute<void>(
                                    settings: const RouteSettings(
                                      name: '/qa/imperative',
                                    ),
                                    builder: (c2) => Directionality(
                                      textDirection: TextDirection.rtl,
                                      child: Scaffold(
                                        body: Column(
                                          children: [
                                            btn('imp-btn'),
                                            ElevatedButton(
                                              key: const ValueKey('imp-back'),
                                              onPressed: () =>
                                                  Navigator.of(c2).pop(),
                                              child: const Text('back'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            child: const Text('imp'),
                          ),
                        ],
                      ),
                    ),
                    routes: [
                      GoRoute(
                        path: 'sub',
                        builder: (_, _) => Center(child: btn('sub-btn')),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      BugCapsuleGoRouter().attach(router);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pumpAndSettle();
      await tapKey(tester, 'h-btn');
      await tapKey(tester, 'h-imp');
      await tapKey(tester, 'imp-btn');
      await tapKey(tester, 'imp-back');
      await tapKey(tester, 'h-btn');
      router.go('/home/sub');
      await tester.pumpAndSettle();
      await tapKey(tester, 'sub-btn');
      final events = await flushed(tester);
      final trail = [
        for (final e in events)
          if (e['screenKey'] != '/' &&
              (e['type'] == 'ui.tap' ||
                  e['type'] == 'screen.view' ||
                  e['type'] == 'nav.change'))
            '${switch (e['type']) {
                  'ui.tap' => (e['element']! as Map)['key'],
                  'nav.change' => 'nav:${(e['props']! as Map)['kind']}',
                  _ => 'view',
                }}@${e['screenKey']}'
                '${e['type'] == 'nav.change' ? '' : ':${dirOf(e)}'}',
      ];
      expect(trail, [
        'view@/home:ltr',
        'key:h-btn@/home:ltr',
        'key:h-imp@/home:ltr',
        'nav:push@/home',
        'view@/qa/imperative:rtl',
        'key:imp-btn@/qa/imperative:rtl',
        'key:imp-back@/qa/imperative:rtl',
        'nav:pop@/qa/imperative',
        'view@/home:ltr',
        'key:h-btn@/home:ltr',
        'nav:push@/home',
        'view@/home/sub:ltr',
        'key:sub-btn@/home/sub:ltr',
      ]);
      final responses = [
        for (final e in events)
          if (e['type'] == 'ui.response') e['screenKey'],
      ];
      expect(responses, containsAll(['/home', '/qa/imperative']));
      expect({
        for (final e in events) e['screenKey'],
      }, isNot(anyOf(contains('sub'), contains('home'), contains('detail'))));
    });
  }

  geo('GoRouter + imperative push popped while Experience is stopped: '
      'started again, the screen is the full path', (tester) async {
    final router = GoRouter(
      initialLocation: '/home',
      observers: [BugCapsuleNavigatorObserver()],
      routes: [
        GoRoute(
          path: '/home',
          builder: (c, _) => Column(
            children: [
              btn('h-btn'),
              ElevatedButton(
                key: const ValueKey('h-imp'),
                onPressed: () => Navigator.of(c).push(
                  MaterialPageRoute<void>(
                    settings: const RouteSettings(name: '/qa/imperative'),
                    builder: (c2) => ElevatedButton(
                      key: const ValueKey('imp-back'),
                      onPressed: () => Navigator.of(c2).pop(),
                      child: const Text('back'),
                    ),
                  ),
                ),
                child: const Text('imp'),
              ),
            ],
          ),
        ),
      ],
    );
    BugCapsuleGoRouter().attach(router);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    await drive(tester, BugCapsuleExperience.stop);
    await tapKey(tester, 'h-imp');
    await tapKey(tester, 'imp-back');
    await drive(tester, BugCapsuleExperience.start);
    await tester.pumpAndSettle();
    await tapKey(tester, 'h-btn');
    final events = await flushed(tester);
    expect(on(events, 'ui.tap', 'h-btn').single['screenKey'], '/home');
  });

  // EA-58g (r2-contract v0.16, D152): a lazy list or grid row is the
  // element (`repeated: true`), keyed by a template path with `*` for the
  // row: no index, no ValueKey value and no text; a control inside a row
  // keeps its own path below the `*`.
  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
  }

  Map<String, Object?> elementOf(Map<String, Object?> e) =>
      (e['element']! as Map).cast<String, Object?>();

  List<Map<String, Object?>> taps(List<Map<String, Object?>> events) => [
    for (final e in events)
      if (e['type'] == 'ui.tap') elementOf(e),
  ];

  void expectTemplate(Map<String, Object?> el) {
    expect(el['repeated'], isTrue, reason: '$el');
    final key = el['key']! as String;
    expect(key, startsWith('type:'));
    expect(key.split('#').last, matches(RegExp(r'^[a-z]+$')), reason: key);
    expect(key, isNot(contains('synth')));
    expect(key, isNot(contains('row')));
  }

  Widget row(int i, {bool valueKey = false, bool button = false}) => InkWell(
    key: valueKey ? ValueKey('row-$i') : null,
    onTap: () {},
    child: SizedBox(
      height: 60,
      width: double.infinity,
      child: Row(
        children: [
          Text('synthItem $i'),
          if (button)
            IconButton(
              key: ValueKey('fav-$i'),
              onPressed: () {},
              icon: const Icon(Icons.star),
            ),
        ],
      ),
    ),
  );

  for (final valueKey in [false, true]) {
    geo('ListView.builder rows${valueKey ? ' with per-item ValueKeys' : ''}: '
        'one template key across rows and scroll offsets', (tester) async {
      final c = ScrollController();
      await show(
        tester,
        Scaffold(
          body: ListView.builder(
            controller: c,
            itemCount: 200,
            itemBuilder: (_, i) => row(i, valueKey: valueKey, button: true),
          ),
        ),
      );
      await tapText(tester, 'synthItem 2');
      await tapText(tester, 'synthItem 5');
      c.jumpTo(3000);
      await tester.pumpAndSettle();
      await tapText(tester, 'synthItem 52');
      c.jumpTo(9000);
      await tester.pumpAndSettle();
      await tapText(tester, 'synthItem 151');
      await tester.tap(find.byKey(const ValueKey('fav-152')));
      await tester.pump(const Duration(milliseconds: 400));
      c.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('fav-3')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      final events = await flushed(tester);
      final t = taps(events);
      expect(t, hasLength(6));
      for (final el in t) {
        expectTemplate(el);
      }
      final rowKeys = {for (final el in t.take(4)) el['key']};
      expect(rowKeys, hasLength(1));
      // An InkWell resolves to its own detector (as before EA-58g).
      expect(t[0]['tag'], 'GestureDetector');
      // The star button inside a row: its own template, the same in every
      // row, never the row's.
      final favKeys = {for (final el in t.skip(4)) el['key']};
      expect(favKeys, hasLength(1));
      expect(favKeys.single, isNot(rowKeys.single));
      expect(favKeys.single, isNot(contains('fav')));
      // Document positions differ: these are different rows.
      final docYs = [
        for (final e in events)
          if (e['type'] == 'ui.tap')
            e['pos'] is Map ? (e['pos']! as Map)['docY'] : null,
      ];
      expect(docYs.toSet(), hasLength(6));
    });
  }

  geo('ListView.separated, GridView.builder and a SliverList: rows are '
      'repeated, a header sliver and an AppBar button are not', (tester) async {
    final c = ScrollController();
    await show(
      tester,
      Scaffold(
        appBar: AppBar(actions: [btn('pay')]),
        body: CustomScrollView(
          controller: c,
          slivers: [
            SliverToBoxAdapter(child: btn('header')),
            SliverList.builder(itemCount: 30, itemBuilder: (_, i) => row(i)),
            SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisExtent: 60,
              ),
              itemCount: 40,
              itemBuilder: (_, i) => row(1000 + i),
            ),
          ],
        ),
      ),
    );
    await tapKey(tester, 'pay');
    await tapKey(tester, 'header');
    await tapText(tester, 'synthItem 1');
    await tapText(tester, 'synthItem 3');
    c.jumpTo(30 * 60.0);
    await tester.pumpAndSettle();
    await tapText(tester, 'synthItem 1000');
    await tapText(tester, 'synthItem 1003');
    final t = taps(await flushed(tester));
    expect(t[0]['key'], 'key:pay');
    expect(t[0].containsKey('repeated'), isFalse);
    expect(t[1]['key'], 'key:header');
    expect(t[1].containsKey('repeated'), isFalse);
    for (final el in t.skip(2)) {
      expectTemplate(el);
    }
    expect(t[2]['key'], t[3]['key']);
    expect(t[4]['key'], t[5]['key']);
    expect(t[2]['key'], isNot(t[4]['key']), reason: 'list vs grid');
  });

  geo('item-click: a detector around the list, rows without one: the tap '
      'names the row, not the list; ListView.separated', (tester) async {
    await show(
      tester,
      Scaffold(
        body: GestureDetector(
          onTap: () {},
          child: ListView.separated(
            itemCount: 50,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (_, i) =>
                SizedBox(height: 50, child: Text('synthItem $i')),
          ),
        ),
      ),
    );
    await tapText(tester, 'synthItem 1');
    await tapText(tester, 'synthItem 4');
    final t = taps(await flushed(tester));
    expect(t, hasLength(2));
    for (final el in t) {
      expectTemplate(el);
      expect(el['tag'], 'SizedBox');
      expect(el['interactive'], isTrue);
    }
    expect(t[0]['key'], t[1]['key']);
  });

  geo('ListView(children:) children are not repeated: app keys stay, and '
      'an unkeyed row keeps one key across scrolling; PageView pages and '
      'Column children are unchanged', (tester) async {
    final c = ScrollController();
    await show(
      tester,
      Scaffold(
        body: Column(
          children: [
            btn('top'),
            SizedBox(
              height: 300,
              child: ListView(
                controller: c,
                children: [
                  btn('form-pay'),
                  for (var i = 0; i < 60; i++) row(i),
                ],
              ),
            ),
            SizedBox(
              height: 100,
              child: PageView.builder(
                itemCount: 3,
                itemBuilder: (_, i) => Center(child: btn('page-btn')),
              ),
            ),
          ],
        ),
      ),
    );
    await tapKey(tester, 'top');
    await tapKey(tester, 'form-pay');
    await tapText(tester, 'synthItem 3');
    await tapText(tester, 'synthItem 2');
    c.jumpTo(40 * 60.0);
    await tester.pumpAndSettle();
    c.jumpTo(60.0);
    await tester.pumpAndSettle();
    await tapText(tester, 'synthItem 3');
    // Row 40 at the top, then lower in the viewport: a different set of
    // children is built (cache extent), so its position among them differs.
    c.jumpTo(40 * 60.0 + 36);
    await tester.pumpAndSettle();
    await tapText(tester, 'synthItem 40');
    c.jumpTo(37 * 60.0 + 36);
    await tester.pumpAndSettle();
    await tapText(tester, 'synthItem 40');
    final t = taps(await flushed(tester));
    expect(t, hasLength(7));
    expect(t[5]['key'], t[6]['key'], reason: 'row 40 at two offsets');
    expect(t[5]['key'], isNot(t[2]['key']), reason: 'row 40 is not row 3');
    expect([for (final el in t) el['key']].take(2), [
      'key:top',
      'key:form-pay',
    ]);
    for (final el in t) {
      expect(el.containsKey('repeated'), isFalse, reason: '$el');
    }
    expect(t[2]['key'], startsWith('type:GestureDetector#'));
    expect(t[4]['key'], t[2]['key'], reason: 'same row after scrolling');
    expect(t[3]['key'], isNot(t[2]['key']), reason: 'another row');
    await tapKey(tester, 'page-btn');
    final again = taps(await flushed(tester));
    expect(again.last['key'], 'key:page-btn');
    expect(again.last.containsKey('repeated'), isFalse);
  });
}
