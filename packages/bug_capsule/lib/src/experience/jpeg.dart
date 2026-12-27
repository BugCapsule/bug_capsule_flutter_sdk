import 'dart:typed_data';

/// A small baseline JPEG encoder (ITU-T T.81: sequential DCT, Huffman,
/// 8-bit, YCbCr 4:4:4, the standard Annex K tables), written for session
/// recording frames so the SDK needs no image dependency: Flutter's
/// `Image.toByteData` offers raw pixels and PNG, not JPEG. Pure Dart, so it
/// runs in a background isolate. Input is RGBA (alpha ignored).
class JpegEncoder {
  JpegEncoder(int quality) {
    final q = quality.clamp(1, 100);
    final scale = q < 50 ? 5000 ~/ q : 200 - q * 2;
    for (var i = 0; i < 64; i++) {
      _yq[i] = ((_stdLuma[i] * scale + 50) ~/ 100).clamp(1, 255);
      _cq[i] = ((_stdChroma[i] * scale + 50) ~/ 100).clamp(1, 255);
    }
    for (var row = 0; row < 8; row++) {
      for (var col = 0; col < 8; col++) {
        final i = row * 8 + col;
        final f = _aan[row] * _aan[col] * 8.0;
        _yf[i] = 1.0 / (_yq[i] * f);
        _cf[i] = 1.0 / (_cq[i] * f);
      }
    }
  }

  final _yq = Int32List(64);
  final _cq = Int32List(64);
  final _yf = Float64List(64);
  final _cf = Float64List(64);

  static final _dcY = _HuffTable(_dcLumaBits, _dcLumaVals);
  static final _acY = _HuffTable(_acLumaBits, _acLumaVals);
  static final _dcC = _HuffTable(_dcChromaBits, _dcChromaVals);
  static final _acC = _HuffTable(_acChromaBits, _acChromaVals);

  /// Encodes [width] × [height] RGBA pixels (row-major, 4 bytes each).
  Uint8List encode(Uint8List rgba, int width, int height) {
    if (width < 1 || height < 1 || width > 65535 || height > 65535) {
      throw ArgumentError('image size $width x $height');
    }
    if (rgba.length < width * height * 4) {
      throw ArgumentError('not enough pixel data');
    }
    final out = _ByteWriter(width * height ~/ 4 + 1024);
    _headers(out, width, height);
    final bits = _BitWriter(out);
    final yb = Float64List(64);
    final cbb = Float64List(64);
    final crb = Float64List(64);
    final coef = Int32List(64);
    var dcY = 0, dcCb = 0, dcCr = 0;
    for (var by = 0; by < height; by += 8) {
      for (var bx = 0; bx < width; bx += 8) {
        for (var r = 0; r < 8; r++) {
          final y = by + r < height ? by + r : height - 1;
          for (var c = 0; c < 8; c++) {
            final x = bx + c < width ? bx + c : width - 1;
            final p = (y * width + x) * 4;
            final red = rgba[p].toDouble();
            final green = rgba[p + 1].toDouble();
            final blue = rgba[p + 2].toDouble();
            final i = r * 8 + c;
            yb[i] = 0.299 * red + 0.587 * green + 0.114 * blue - 128;
            cbb[i] = -0.168736 * red - 0.331264 * green + 0.5 * blue;
            crb[i] = 0.5 * red - 0.418688 * green - 0.081312 * blue;
          }
        }
        dcY = _block(bits, yb, _yf, coef, dcY, _dcY, _acY);
        dcCb = _block(bits, cbb, _cf, coef, dcCb, _dcC, _acC);
        dcCr = _block(bits, crb, _cf, coef, dcCr, _dcC, _acC);
      }
    }
    bits.flush();
    out
      ..byte(0xFF)
      ..byte(0xD9);
    return out.bytes();
  }

  void _headers(_ByteWriter o, int w, int h) {
    o
      ..byte(0xFF)
      ..byte(0xD8)
      // APP0 JFIF 1.1, no thumbnail.
      ..byte(0xFF)
      ..byte(0xE0)
      ..u16(16)
      ..bytesOf(const [0x4A, 0x46, 0x49, 0x46, 0x00, 1, 1, 0])
      ..u16(1)
      ..u16(1)
      ..byte(0)
      ..byte(0)
      // DQT: two 8-bit tables in zigzag order.
      ..byte(0xFF)
      ..byte(0xDB)
      ..u16(2 + 2 * 65);
    for (final (id, table) in [(0, _yq), (1, _cq)]) {
      o.byte(id);
      for (var k = 0; k < 64; k++) {
        o.byte(table[_zigzag[k]]);
      }
    }
    // SOF0: 8-bit, 3 components, 1x1 sampling.
    o
      ..byte(0xFF)
      ..byte(0xC0)
      ..u16(17)
      ..byte(8)
      ..u16(h)
      ..u16(w)
      ..byte(3)
      ..bytesOf(const [1, 0x11, 0, 2, 0x11, 1, 3, 0x11, 1]);
    // DHT: the four standard tables.
    for (final (cls, bitsT, vals) in [
      (0x00, _dcLumaBits, _dcLumaVals),
      (0x10, _acLumaBits, _acLumaVals),
      (0x01, _dcChromaBits, _dcChromaVals),
      (0x11, _acChromaBits, _acChromaVals),
    ]) {
      o
        ..byte(0xFF)
        ..byte(0xC4)
        ..u16(2 + 1 + 16 + vals.length)
        ..byte(cls)
        ..bytesOf(bitsT)
        ..bytesOf(vals);
    }
    // SOS.
    o
      ..byte(0xFF)
      ..byte(0xDA)
      ..u16(12)
      ..byte(3)
      ..bytesOf(const [1, 0x00, 2, 0x11, 3, 0x11])
      ..byte(0)
      ..byte(63)
      ..byte(0);
  }

  int _block(
    _BitWriter bits,
    Float64List d,
    Float64List f,
    Int32List coef,
    int prevDc,
    _HuffTable dc,
    _HuffTable ac,
  ) {
    _fdct(d);
    for (var i = 0; i < 64; i++) {
      coef[i] = (d[i] * f[i]).round();
    }
    final dcVal = coef[0];
    final diff = dcVal - prevDc;
    final dcCat = _category(diff);
    bits.write(dc.code[dcCat], dc.size[dcCat]);
    if (dcCat > 0) bits.write(_amplitude(diff, dcCat), dcCat);
    var run = 0;
    for (var k = 1; k < 64; k++) {
      final v = coef[_zigzag[k]];
      if (v == 0) {
        run++;
        continue;
      }
      while (run > 15) {
        bits.write(ac.code[0xF0], ac.size[0xF0]);
        run -= 16;
      }
      final cat = _category(v);
      final sym = (run << 4) | cat;
      bits.write(ac.code[sym], ac.size[sym]);
      bits.write(_amplitude(v, cat), cat);
      run = 0;
    }
    if (run > 0) bits.write(ac.code[0x00], ac.size[0x00]);
    return dcVal;
  }

  static int _category(int v) {
    var a = v < 0 ? -v : v;
    var n = 0;
    while (a > 0) {
      n++;
      a >>= 1;
    }
    return n;
  }

  static int _amplitude(int v, int cat) => v >= 0 ? v : v + (1 << cat) - 1;

  /// In-place float forward DCT (Arai, Agui, Nakajima), output scaled by
  /// the AAN factors (folded into the quantization divisors).
  static void _fdct(Float64List d) {
    for (var pass = 0; pass < 2; pass++) {
      final step = pass == 0 ? 1 : 8;
      final stride = pass == 0 ? 8 : 1;
      for (var line = 0; line < 8; line++) {
        final o = line * stride;
        final d0 = d[o], d1 = d[o + step], d2 = d[o + 2 * step];
        final d3 = d[o + 3 * step], d4 = d[o + 4 * step];
        final d5 = d[o + 5 * step], d6 = d[o + 6 * step];
        final d7 = d[o + 7 * step];
        final t0 = d0 + d7, t7 = d0 - d7;
        final t1 = d1 + d6, t6 = d1 - d6;
        final t2 = d2 + d5, t5 = d2 - d5;
        final t3 = d3 + d4, t4 = d3 - d4;
        // Even part.
        var t10 = t0 + t3;
        final t13 = t0 - t3;
        var t11 = t1 + t2;
        var t12 = t1 - t2;
        d[o] = t10 + t11;
        d[o + 4 * step] = t10 - t11;
        final z1 = (t12 + t13) * 0.707106781;
        d[o + 2 * step] = t13 + z1;
        d[o + 6 * step] = t13 - z1;
        // Odd part.
        t10 = t4 + t5;
        t11 = t5 + t6;
        t12 = t6 + t7;
        final z5 = (t10 - t12) * 0.382683433;
        final z2 = 0.541196100 * t10 + z5;
        final z4 = 1.306562965 * t12 + z5;
        final z3 = t11 * 0.707106781;
        final z11 = t7 + z3;
        final z13 = t7 - z3;
        d[o + 5 * step] = z13 + z2;
        d[o + 3 * step] = z13 - z2;
        d[o + step] = z11 + z4;
        d[o + 7 * step] = z11 - z4;
      }
    }
  }

  static const _aan = [
    1.0,
    1.387039845,
    1.306562965,
    1.175875602,
    1.0,
    0.785694958,
    0.541196100,
    0.275899379,
  ];

  /// Zigzag position k → natural (row-major) index.
  static const _zigzag = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, //
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
  ];

  // Annex K.1 quantization tables, natural order.
  static const _stdLuma = [
    16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, //
    14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
    18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
  ];
  static const _stdChroma = [
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, //
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
  ];

  // Annex K.3 Huffman tables.
  static const _dcLumaBits = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0];
  static const _dcLumaVals = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
  static const _dcChromaBits = [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0];
  static const _dcChromaVals = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
  static const _acLumaBits = [
    0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d, //
  ];
  static const _acLumaVals = [
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, //
    0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08,
    0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72,
    0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45,
    0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
    0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75,
    0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
    0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6,
    0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9,
    0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4,
    0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
  ];
  static const _acChromaBits = [
    0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77, //
  ];
  static const _acChromaVals = [
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, //
    0x51, 0x07, 0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91,
    0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1,
    0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44,
    0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
    0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74,
    0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a,
    0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4,
    0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7,
    0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4,
    0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
  ];
}

/// Code and length per symbol, derived from BITS/HUFFVAL (Annex C).
class _HuffTable {
  _HuffTable(List<int> bits, List<int> vals) {
    var code = 0;
    var k = 0;
    for (var len = 1; len <= 16; len++) {
      for (var i = 0; i < bits[len - 1]; i++) {
        final sym = vals[k++];
        this.code[sym] = code;
        size[sym] = len;
        code++;
      }
      code <<= 1;
    }
  }

  final code = Int32List(256);
  final size = Int32List(256);
}

class _ByteWriter {
  _ByteWriter(int capacity)
    : _buf = Uint8List(capacity < 1024 ? 1024 : capacity);

  Uint8List _buf;
  int _len = 0;

  void byte(int b) {
    if (_len == _buf.length) {
      final next = Uint8List(_buf.length * 2);
      next.setRange(0, _len, _buf);
      _buf = next;
    }
    _buf[_len++] = b;
  }

  void u16(int v) {
    byte((v >> 8) & 0xFF);
    byte(v & 0xFF);
  }

  void bytesOf(List<int> bs) {
    for (final b in bs) {
      byte(b);
    }
  }

  Uint8List bytes() => Uint8List.sublistView(_buf, 0, _len);
}

/// Entropy-coded segment writer with 0xFF byte stuffing.
class _BitWriter {
  _BitWriter(this._out);
  final _ByteWriter _out;
  int _acc = 0;
  int _n = 0;

  void write(int value, int length) {
    if (length == 0) return;
    _acc = (_acc << length) | (value & ((1 << length) - 1));
    _n += length;
    while (_n >= 8) {
      final b = (_acc >> (_n - 8)) & 0xFF;
      _out.byte(b);
      if (b == 0xFF) _out.byte(0);
      _n -= 8;
    }
    _acc &= (1 << _n) - 1;
  }

  /// Pads the last byte with 1 bits.
  void flush() {
    if (_n > 0) write((1 << (8 - _n)) - 1, 8 - _n);
  }
}
