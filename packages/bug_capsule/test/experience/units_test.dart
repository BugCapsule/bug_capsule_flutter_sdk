import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bug_capsule/src/experience/gestures.dart';
import 'package:bug_capsule/src/experience/jpeg.dart';
import 'package:bug_capsule/src/experience/model.dart';
import 'package:bug_capsule/src/experience/options.dart';
import 'package:bug_capsule/src/experience/recorder.dart';
import 'package:bug_capsule/src/experience/store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ea_test_kit.dart';

void main() {
  group('gesture classifier', () {
    test('tap vs drag vs long press vs double tap', () {
      final c = GestureClassifier();
      c.down(1, 100, 100, 0);
      c.move(1, 104, 103);
      expect(c.up(1, 104, 103, 80).single, isA<TapGesture>());

      c.down(2, 100, 100, 1000);
      c.move(2, 100, 160);
      c.move(2, 100, 300);
      final drag = c.up(2, 100, 300, 1200).single as DragGesture;
      expect(drag.vertical, isTrue);
      expect(drag.direction, 'down');

      c.down(3, 50, 50, 5000);
      expect(c.up(3, 51, 50, 5600).single, isA<LongPressGesture>());

      c.down(4, 10, 10, 9000);
      expect(c.up(4, 10, 10, 9050).single, isA<TapGesture>());
      c.down(5, 12, 11, 9200);
      final second = c.up(5, 12, 11, 9250);
      expect(second.map((g) => g.runtimeType), [TapGesture, DoubleTapGesture]);
    });

    test('a drag that returns to its start is not a tap', () {
      final c = GestureClassifier();
      c.down(1, 100, 100, 0);
      c.move(1, 100, 180);
      expect(c.up(1, 100, 101, 300), isEmpty);
    });

    test('two fingers (pinch) produce nothing', () {
      final c = GestureClassifier();
      c.down(1, 100, 100, 0);
      c.down(2, 200, 200, 10);
      expect(c.up(1, 100, 100, 50), isEmpty);
      expect(c.up(2, 200, 200, 60), isEmpty);
    });
  });

  group('normalization', () {
    test('screen keys drop ids, queries and secrets', () {
      expect(EaNormalize.screenKey('/product/42'), '/product/:id');
      expect(
        EaNormalize.screenKey('/u/3b241101-e2bb-4255-8caf-4136c566a962/edit'),
        '/u/:id/edit',
      );
      expect(EaNormalize.screenKey('/search?q=CANARY-SECRET-7f3a'), '/search');
      expect(EaNormalize.screenKey('checkout/payment'), 'checkout/payment');
      expect(EaNormalize.screenKey('/product/:id'), '/product/:id');
    });

    test('structural element keys are letters only, stable and not ids', () {
      final a = EaNormalize.letterHash('ElevatedButton/Column.0/Scaffold/');
      expect(a, matches(RegExp(r'^[a-z]{8}$')));
      expect(EaNormalize.letterHash('ElevatedButton/Column.0/Scaffold/'), a);
      expect(
        EaNormalize.letterHash('ElevatedButton/Column.1/Scaffold/'),
        isNot(a),
      );
      for (var i = 0; i < 500; i++) {
        final k = 'type:GestureDetector#${EaNormalize.letterHash('p$i')}';
        expect(EaNormalize.elementKey(k), k);
      }
    });

    test('remote block: the backend projection parses; garbage is off', () {
      final r = RemoteExperience.parse(backendConfig())!;
      expect(r.enabled, isTrue);
      expect(r.version, 7);
      expect(r.propertyAllowlist, contains('plan'));
      final killed = RemoteExperience.parse(backendConfig(killed: true))!;
      expect(killed.enabled, isFalse);
      expect(
        RemoteExperience.parse({'enabled': 'yes'})?.enabled ?? false,
        isFalse,
      );
      final eff = EffectiveExperience(r, const ExperienceOptions());
      expect(eff.maskAllText, isTrue);
      expect(
        eff.recordingAllowed,
        isFalse,
        reason: 'the app must opt in to recording',
      );
    });
  });

  group('jpeg', () {
    test('encodes a decodable image of the right size', () async {
      const w = 33, h = 17;
      final px = Uint8List(w * h * 4);
      for (var i = 0; i < w * h; i++) {
        px[i * 4] = (i * 7) & 0xff;
        px[i * 4 + 1] = 120;
        px[i * 4 + 2] = 255 - ((i * 3) & 0xff);
        px[i * 4 + 3] = 255;
      }
      final bytes = JpegEncoder(60).encode(px, w, h);
      expect(bytes.sublist(0, 2), [0xff, 0xd8]);
      expect(bytes.sublist(bytes.length - 2), [0xff, 0xd9]);
      final codec = await ui.instantiateImageCodec(bytes);
      final f = await codec.getNextFrame();
      expect(f.image.width, w);
      expect(f.image.height, h);
      f.image.dispose();
    });

    test('mask then encode: the masked area is flat gray', () {
      const w = 64, h = 64;
      final px = Uint8List(w * h * 4);
      for (var i = 0; i < px.length; i += 4) {
        px[i] = 255;
        px[i + 3] = 255;
      }
      paintMasks(px, w, h, Float64List.fromList([0, 0, 32, 32]));
      expect(px[0], eaMaskGray);
      expect(px[(10 * w + 10) * 4 + 1], eaMaskGray);
      expect(px[(40 * w + 40) * 4], 255);
    });

    test('chunk sha256 is over the exact data JSON', () {
      final f = maskAndEncode(
        Uint8List(16 * 16 * 4)..fillRange(0, 16 * 16 * 4, 200),
        16,
        16,
        Float64List(0),
        60,
        5,
      )!;
      final json =
          jsonDecode(FrameChunks.chunkJson('s', 0, 5, 5, null, [f]))
              as Map<String, Object?>;
      expect(
        json['sha256'],
        EaNormalize.sha256Hex(utf8.encode(jsonEncode(json['data']))),
      );
    });
  });

  group('store', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('bc-ea-store-'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('bounded: oldest records go first, with a loss count', () async {
      final s = await ExperienceStore.open(dir);
      for (var i = 0; i < 5; i++) {
        await s.enqueue(
          QueueKind.batch,
          '3b241101-e2bb-4255-8caf-4136c566a962',
          utf8.encode('{"n":$i}'),
          const QueueLimits(3, 1 << 20, 1 << 40),
          events: 3,
        );
      }
      final kept = s.list(QueueKind.batch);
      expect(kept, hasLength(3));
      expect(utf8.decode(await kept.first.read()), '{"n":2}');
    });

    test('clearCollected keeps the consent choice', () async {
      final s = await ExperienceStore.open(dir);
      await ExperienceStore.writeConsent(
        dir,
        analytics: true,
        recording: false,
      );
      await s.enqueue(
        QueueKind.batch,
        '3b241101-e2bb-4255-8caf-4136c566a962',
        utf8.encode('{}'),
        const QueueLimits(9, 1 << 20, 1 << 40),
        events: 1,
      );
      await ExperienceStore.clearCollected(dir);
      expect(
        Directory('${dir.path}/experience/batches').existsSync() &&
            Directory('${dir.path}/experience/batches').listSync().isNotEmpty,
        isFalse,
      );
      final c = await ExperienceStore.readConsent(dir);
      expect(c.analytics, isTrue);
      expect(c.recording, isFalse);
    });
  });
}
