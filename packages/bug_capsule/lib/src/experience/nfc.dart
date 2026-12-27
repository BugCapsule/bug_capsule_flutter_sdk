/// Unicode NFC for screen keys and element keys (the backend normalizes
/// with `String.prototype.normalize('NFC')`; Dart has no normalizer).
///
/// Full canonical decomposition, canonical ordering and composition for
/// every two-character canonical decomposition (Latin, Greek, Cyrillic,
/// Indic, Hangul …). Not covered: the singleton decompositions (for
/// example U+212B ANGSTROM SIGN, U+2126 OHM SIGN, CJK compatibility
/// ideographs), which stay as sent; the backend normalizes them.
library;

part 'nfc_data.dart';

abstract final class EaNfc {
  static Map<int, (int, int)>? _decomp;
  static Map<int, int>? _compose;
  static Map<int, int>? _cccMap;

  static void _load() {
    if (_decomp != null) return;
    final decomp = <int, (int, int)>{};
    final compose = <int, int>{};
    for (final e in _pairData.split(' ')) {
      if (e.isEmpty) continue;
      final excluded = e.endsWith('!');
      final p = (excluded ? e.substring(0, e.length - 1) : e).split(',');
      final cp = int.parse(p[0], radix: 36);
      final a = int.parse(p[1], radix: 36);
      final b = int.parse(p[2], radix: 36);
      decomp[cp] = (a, b);
      if (!excluded) compose[(a << 21) | b] = cp;
    }
    final ccc = <int, int>{};
    for (final e in _cccData.split(' ')) {
      if (e.isEmpty) continue;
      final p = e.split(',');
      final start = int.parse(p[0], radix: 36);
      final len = int.parse(p[1], radix: 36);
      final c = int.parse(p[2], radix: 36);
      for (var i = 0; i <= len; i++) {
        ccc[start + i] = c;
      }
    }
    _decomp = decomp;
    _compose = compose;
    _cccMap = ccc;
  }

  static int _ccc(int cp) => _cccMap![cp] ?? 0;

  // Hangul (Unicode §3.12).
  static const _sBase = 0xAC00, _lBase = 0x1100, _vBase = 0x1161;
  static const _tBase = 0x11A7, _lCount = 19, _vCount = 21, _tCount = 28;
  static const _nCount = _vCount * _tCount, _sCount = _lCount * _nCount;

  static void _decompose(int cp, List<int> out) {
    final s = cp - _sBase;
    if (s >= 0 && s < _sCount) {
      out
        ..add(_lBase + s ~/ _nCount)
        ..add(_vBase + (s % _nCount) ~/ _tCount);
      final t = s % _tCount;
      if (t != 0) out.add(_tBase + t);
      return;
    }
    final d = _decomp![cp];
    if (d == null) {
      out.add(cp);
      return;
    }
    _decompose(d.$1, out);
    _decompose(d.$2, out);
  }

  static int? _pair(int a, int b) {
    final li = a - _lBase;
    if (li >= 0 && li < _lCount) {
      final vi = b - _vBase;
      if (vi >= 0 && vi < _vCount) {
        return _sBase + (li * _vCount + vi) * _tCount;
      }
    }
    final si = a - _sBase;
    if (si >= 0 && si < _sCount && si % _tCount == 0) {
      final ti = b - _tBase;
      if (ti > 0 && ti < _tCount) return a + ti;
    }
    return _compose![(a << 21) | b];
  }

  /// [s] in Unicode Normalization Form C.
  static String nfc(String s) {
    // ASCII and text without combining material stay as they are.
    var simple = true;
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) >= 0x300) {
        simple = false;
        break;
      }
    }
    if (simple) return s;
    _load();
    final cps = <int>[];
    for (final r in s.runes) {
      _decompose(r, cps);
    }
    // Canonical ordering: stable sort of each run of non-starters.
    var i = 0;
    while (i < cps.length) {
      if (_ccc(cps[i]) == 0) {
        i++;
        continue;
      }
      var j = i;
      while (j < cps.length && _ccc(cps[j]) != 0) {
        j++;
      }
      if (j - i > 1) {
        final run = cps.sublist(i, j);
        // Insertion sort: stable, runs are short.
        for (var a = 1; a < run.length; a++) {
          final v = run[a];
          final cv = _ccc(v);
          var b = a - 1;
          while (b >= 0 && _ccc(run[b]) > cv) {
            run[b + 1] = run[b];
            b--;
          }
          run[b + 1] = v;
        }
        cps.setRange(i, j, run);
      }
      i = j;
    }
    // Canonical composition.
    final out = <int>[];
    var starter = -1;
    var lastCcc = 0;
    for (final cp in cps) {
      final c = _ccc(cp);
      if (starter >= 0) {
        final blocked =
            out.length - 1 != starter && (lastCcc == 0 || lastCcc >= c);
        if (!blocked) {
          final comp = _pair(out[starter], cp);
          if (comp != null) {
            out[starter] = comp;
            continue;
          }
        }
      }
      if (c == 0) {
        starter = out.length;
        lastCcc = 0;
      } else {
        lastCcc = c;
      }
      out.add(cp);
    }
    return String.fromCharCodes(out);
  }
}
