import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import 'engine.dart';
import 'inspector.dart';
import 'jpeg.dart';
import 'model.dart';

/// One masked, encoded frame of a `mobile.frames` chunk (contract §8.2).
class EncodedFrame {
  const EncodedFrame(this.t, this.w, this.h, this.quality, this.base64);
  final int t;
  final int w;
  final int h;
  final int quality;
  final String base64;
}

/// Gray used for masked areas (one flat color, no text shapes).
const int eaMaskGray = 0x9e;

/// Paints [rects] (`[l, t, r, b]` quadruples in image pixels) over [rgba]
/// with one flat color. Pure; used before every encode.
void paintMasks(Uint8List rgba, int w, int h, Float64List rects) {
  for (var i = 0; i + 3 < rects.length; i += 4) {
    final l = rects[i].floor().clamp(0, w);
    final t = rects[i + 1].floor().clamp(0, h);
    final r = rects[i + 2].ceil().clamp(0, w);
    final b = rects[i + 3].ceil().clamp(0, h);
    for (var y = t; y < b; y++) {
      var p = (y * w + l) * 4;
      for (var x = l; x < r; x++) {
        rgba[p] = eaMaskGray;
        rgba[p + 1] = eaMaskGray;
        rgba[p + 2] = eaMaskGray;
        rgba[p + 3] = 255;
        p += 4;
      }
    }
  }
}

/// Masks, then JPEG-encodes one frame, lowering quality until it fits
/// [maxBytes]. Null when it cannot fit (the frame is dropped). Runs in a
/// background isolate.
EncodedFrame? maskAndEncode(
  Uint8List rgba,
  int w,
  int h,
  Float64List rects,
  int quality,
  int t, {
  int maxBytes = Ea.maxFrameBytes,
}) {
  paintMasks(rgba, w, h, rects);
  var q = quality.clamp(30, 80);
  var bytes = JpegEncoder(q).encode(rgba, w, h);
  while (bytes.length > maxBytes && q > 30) {
    q = (q - 15).clamp(30, 80);
    bytes = JpegEncoder(q).encode(rgba, w, h);
  }
  if (bytes.length > maxBytes) return null;
  return EncodedFrame(t, w, h, q, base64Encode(bytes));
}

/// `mobile.frames` chunk encoding. `sha256` is the SHA-256 of the exact
/// `data` JSON text. The backend recomputes it as
/// `JSON.stringify(JSON.parse(data))`, which yields the same text because
/// the data holds only integers, ASCII strings (base64, "jpeg") and
/// booleans, in this key order.
abstract final class FrameChunks {
  static String dataJson(List<EncodedFrame> frames) => jsonEncode({
    'frames': [
      for (final f in frames)
        {
          't': f.t,
          'w': f.w,
          'h': f.h,
          'format': 'jpeg',
          'quality': f.quality,
          'base64': f.base64,
          'masked': true,
        },
    ],
  });

  static String chunkJson(
    String sessionId,
    int chunkIndex,
    int tStart,
    int tEnd,
    String? screenVisitId,
    List<EncodedFrame> frames,
  ) {
    final data = dataJson(frames);
    final head = jsonEncode({
      'schema': 1,
      'sessionId': sessionId,
      'chunkIndex': chunkIndex,
      'kind': 'mobile.frames',
      'tStart': tStart,
      'tEnd': tEnd < tStart ? tStart : tEnd,
      'screenVisitId': ?screenVisitId,
      'sha256': EaNormalize.sha256Hex(utf8.encode(data)),
    });
    return '${head.substring(0, head.length - 1)},"data":$data}';
  }

  /// Chunk JSON, gzip-compressed (isolate work).
  static List<int> gzipped(
    String sessionId,
    int chunkIndex,
    int tStart,
    int tEnd,
    String? screenVisitId,
    List<EncodedFrame> frames,
  ) => gzip.encode(
    utf8.encode(
      chunkJson(sessionId, chunkIndex, tStart, tEnd, screenVisitId, frames),
    ),
  );
}

/// Runs work off the UI isolate (tests may run it inline).
typedef EaCompute = Future<R> Function<R>(R Function() work);

Future<R> isolateCompute<R>(R Function() work) => Isolate.run(work);

/// Visual session recording for Flutter: masked JPEG frames of the app's
/// root repaint boundary (the view's layer) at most [RecorderHost.fps] per
/// second, and only when Flutter produced a new frame (identical frames are
/// skipped). The mask rectangles are computed on the UI isolate in the same
/// turn as the layer snapshot, painted over the raw pixels in a background
/// isolate, and only then is the frame JPEG-encoded: unmasked pixels are
/// never encoded or stored. If the masks can't be determined the frame is
/// dropped (fail closed). The keyboard, system dialogs and native platform
/// view content are not part of Flutter's layers; platform views are masked
/// boxes anyway.
class FrameRecorder implements Recorder {
  FrameRecorder(
    this.h, {
    required int Function() mono,
    required bool Function() foreground,
    EaCompute? compute,
    this.maxWidth = 480,
  }) : _mono = mono,
       _foreground = foreground,
       _compute = compute ?? isolateCompute;

  final RecorderHost h;
  final int Function() _mono;
  final bool Function() _foreground;
  final EaCompute _compute;
  final double maxWidth;

  /// Chunk cadence: close at 10 s, 20 frames or ~700 KB of base64.
  static const chunkMs = 10000;
  static const maxChunkChars = 700000;

  /// A key frame at least this often, so seeking never needs more.
  static const keyEveryMs = 60000;

  static bool _frameCallbackInstalled = false;
  static int _frames = 0;

  bool _running = false;
  bool _live = false;
  bool _forceKey = true;
  bool _busy = false;
  int _seenFrames = -1;
  int _lastHash = 0;
  int _lastKeyT = 0;
  Timer? _tick;
  int _generation = 0;

  final List<EncodedFrame> _chunk = [];
  int _chunkChars = 0;
  int _tStart = 0;
  String? _visitId;
  final List<EncodedFrame> _ring = [];
  Future<void> _closing = Future.value();

  /// Frames captured / skipped as unchanged / dropped (mask failure, too
  /// large).
  int captured = 0;
  int unchanged = 0;
  int droppedUnsafe = 0;

  Duration get _interval =>
      Duration(milliseconds: (1000 / h.fps.clamp(0.2, 2.0)).round());

  static void _installFrameCounter() {
    if (_frameCallbackInstalled) return;
    _frameCallbackInstalled = true;
    // Persistent callbacks can't be removed: one shared counter for all
    // recorders, a cheap increment per frame.
    SchedulerBinding.instance.addPersistentFrameCallback((_) => _frames++);
  }

  @override
  void start(bool live) {
    _live = live;
    _running = true;
    _forceKey = true;
    _generation++;
    _installFrameCounter();
    _tick?.cancel();
    _tick = Timer.periodic(_interval, (_) => unawaited(captureNow()));
  }

  @override
  void promote() {
    _live = true;
    _chunk.addAll(_ring);
    _ring.clear();
    if (_chunk.isNotEmpty) _tStart = _chunk.first.t;
    _close();
  }

  @override
  void newVisit() {
    _forceKey = true;
    _close();
  }

  @override
  void checkpoint() => _close();

  @override
  void stop() {
    _running = false;
    _generation++;
    _tick?.cancel();
    _tick = null;
    _close();
    _ring.clear();
  }

  /// Captures one frame when something changed (or a key frame is due).
  /// Returns true when a frame was taken.
  Future<bool> captureNow({bool force = false}) async {
    if (!_running || _busy) return false;
    if (!force && !_foreground()) return false;
    final key = force || _forceKey || h.t(_mono()) - _lastKeyT >= keyEveryMs;
    if (!key && _frames == _seenFrames) return false;
    final gen = _generation;
    _busy = true;
    try {
      final view = RendererBinding.instance.renderViews.firstOrNull;
      if (view == null || view.size.isEmpty) return false;
      // ignore: invalid_use_of_protected_member
      final layer = view.layer;
      if (layer is! OffsetLayer) return false;
      final rects = EaInspector.maskRects(view);
      final seen = _frames;
      if (rects == null) {
        _dropped();
        return false;
      }
      final logical = view.size;
      final dpr = view.flutterView.devicePixelRatio;
      final physical = logical * dpr;
      final targetW = physical.width < maxWidth ? physical.width : maxWidth;
      final ratio = targetW / physical.width;
      final t = h.t(_mono());
      // The snapshot of the layer tree is taken now, with the rects above.
      final image = await layer.toImage(
        Offset.zero & physical,
        pixelRatio: ratio,
      );
      final w = image.width;
      final hh = image.height;
      ByteData? data;
      try {
        data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      } finally {
        image.dispose();
      }
      if (data == null || gen != _generation || !_running) return false;
      final pixels = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      _seenFrames = seen;
      final hash = sample(pixels, w, hh);
      if (!key && hash == _lastHash) {
        unchanged++;
        return false;
      }
      _lastHash = hash;
      final scale = w / logical.width;
      final flat = Float64List(rects.length * 4);
      for (var i = 0; i < rects.length; i++) {
        final r = rects[i];
        flat[i * 4] = r.left * scale - 1;
        flat[i * 4 + 1] = r.top * scale - 1;
        flat[i * 4 + 2] = r.right * scale + 1;
        flat[i * 4 + 3] = r.bottom * scale + 1;
      }
      final frame = await _encodeJob(
        _compute,
        pixels,
        w,
        hh,
        flat,
        h.quality,
        t,
      );
      if (gen != _generation || !_running) return false;
      if (frame == null) {
        _dropped();
        return false;
      }
      if (key) _lastKeyT = t;
      _forceKey = false;
      captured++;
      final hh2 = h;
      if (hh2 is RecorderHealth) (hh2 as RecorderHealth).frameCaptured();
      _add(frame);
      return true;
    } catch (e) {
      _dropped();
      h.log('recording frame dropped: $e');
      return false;
    } finally {
      _busy = false;
    }
  }

  void _add(EncodedFrame frame) {
    if (!_live) {
      _ring.add(frame);
      while (_ring.isNotEmpty &&
          (frame.t - _ring.first.t > h.bufferMs ||
              _ring.length > 4 * Ea.maxFramesPerChunk)) {
        _ring.removeAt(0);
      }
      return;
    }
    if (_chunk.isEmpty) {
      _tStart = frame.t;
      _visitId = h.screenVisitId();
    }
    _chunk.add(frame);
    _chunkChars += frame.base64.length;
    if (_chunk.length >= Ea.maxFramesPerChunk ||
        _chunkChars >= maxChunkChars ||
        frame.t - _tStart >= chunkMs) {
      _close();
    }
  }

  void _close() {
    if (_chunk.isEmpty || !_live) return;
    final frames = List.of(_chunk);
    _chunk.clear();
    _chunkChars = 0;
    if (!h.active()) return;
    final index = h.nextChunkIndex();
    final sessionId = h.sessionId;
    final tStart = _tStart;
    final visit = _visitId ?? h.screenVisitId();
    _closing = _closing.then((_) async {
      try {
        final gz = await _chunkJob(
          _compute,
          sessionId,
          index,
          tStart,
          frames.last.t,
          visit,
          frames,
        );
        final ok = await h.store(gz);
        if (!ok) {
          _running = false;
          _tick?.cancel();
        }
      } catch (e) {
        h.log('recording chunk dropped: $e');
      }
    });
  }

  // Static so the closures sent to the isolate capture only their arguments.
  static Future<EncodedFrame?> _encodeJob(
    EaCompute compute,
    Uint8List pixels,
    int w,
    int h,
    Float64List rects,
    int quality,
    int t,
  ) {
    final transferable = TransferableTypedData.fromList([pixels]);
    return compute(
      () => maskAndEncode(
        transferable.materialize().asUint8List(),
        w,
        h,
        rects,
        quality,
        t,
      ),
    );
  }

  static Future<List<int>> _chunkJob(
    EaCompute compute,
    String sessionId,
    int index,
    int tStart,
    int tEnd,
    String? visit,
    List<EncodedFrame> frames,
  ) => compute(
    () => FrameChunks.gzipped(sessionId, index, tStart, tEnd, visit, frames),
  );

  void _dropped() {
    droppedUnsafe++;
    final host = h;
    if (host is RecorderHealth) (host as RecorderHealth).frameDropped();
  }

  /// Waits for chunks being encoded and stored.
  Future<void> settle() => _closing;

  /// A cheap fingerprint (24×24 samples) to skip identical frames.
  static int sample(Uint8List rgba, int w, int h) {
    var hash = 1125899906842597;
    final sx = w ~/ 24 < 1 ? 1 : w ~/ 24;
    final sy = h ~/ 24 < 1 ? 1 : h ~/ 24;
    for (var y = 0; y < h; y += sy) {
      for (var x = 0; x < w; x += sx) {
        final p = (y * w + x) * 4;
        final px = rgba[p] | (rgba[p + 1] << 8) | (rgba[p + 2] << 16);
        hash = (31 * hash + px) & 0x3FFFFFFFFFFFFFFF;
      }
    }
    return hash;
  }
}
