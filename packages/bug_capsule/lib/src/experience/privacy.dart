import 'dart:convert';
import 'dart:typed_data';

import 'nfc.dart';
import 'nfkc_names.dart';

/// The shared Experience Analytics privacy rules (decisions D40, D44–D47,
/// D49–D57): a port of the backend's canonical normalizer
/// (`bug_capsule_backend/src/experience/privacy.ts`), held to the shared
/// vector file `test/fixtures/experience/privacy-vectors.json` (v6). What
/// leaves the device is already a fixed point of the backend: the server
/// finds nothing left to scrub.
///
/// - Cards in any spelling (D44, D49): digit groups in any script joined by
///   1–3 non-alphanumeric separators, 13–19 digits passing Luhn; also
///   behind one or two percent-encodings.
/// - Password-like (D45): one token of 8+ characters with a letter, a digit
///   and a symbol; the spelled word only when decorated (`Pa55word`), never
///   `Reset password`.
/// - Screen keys (D46, D47, D50): spaces kept (never `-`), case kept, `#`
///   and `?` are URL syntax only in URL-shaped routes, numbers in any
///   script are ids.
///
/// Dart's `RegExp` follows ECMAScript, so `\s` and `\b` match what the
/// backend's JavaScript matches.
abstract final class EaPrivacy {
  static const redacted = '[REDACTED]';

  /// How a route was produced (D46): Flutter routes are `native`.
  static const routeModeNative = 'native';

  static const maxScreenKey = 200;
  static const maxElementKey = 200;

  static final _spaces = RegExp('[\\s\u180e\u200b]+');

  static String collapseSpaces(String value) =>
      _trimAscii(value.replaceAll(_spaces, ' '));

  static String _trimAscii(String s) {
    var a = 0;
    var b = s.length;
    while (a < b && s.codeUnitAt(a) == 0x20) {
      a++;
    }
    while (b > a && s.codeUnitAt(b - 1) == 0x20) {
      b--;
    }
    return a == 0 && b == s.length ? s : s.substring(a, b);
  }

  static String nfc(String value) => EaNfc.nfc(value);

  static final _percentRun = RegExp('(?:%[0-9a-fA-F]{2})+');

  /// Percent-decodes every valid UTF-8 sequence; invalid ones stay as sent.
  /// An encoded `/` (`%2F`) stays encoded so it never splits a segment.
  static String percentDecode(String value) =>
      _percentDecode(value, _keepSlash);

  static const _keepSlash = {0x2F};

  /// URL-shaped screen keys also keep `%23` and `%3F` encoded: decoded they
  /// would read as URL syntax next time (D53 c).
  static const _keepUrlSyntax = {0x2F, 0x23, 0x3F};

  static String _percentDecode(String value, Set<int> keep) {
    if (!value.contains('%')) return value;
    return value.replaceAllMapped(
      _percentRun,
      (m) => _decodeRun(m[0]!, keep) ?? m[0]!,
    );
  }

  /// At most two decodings (D49 b): `%2520` hides a space behind two
  /// encodings. Used to look for secrets.
  static String percentDecodeTwice(String value) =>
      percentDecode(percentDecode(value));

  static String? _decodeRun(String run, Set<int> keep) {
    final sb = StringBuffer();
    final bytes = <int>[];
    bool flush() {
      if (bytes.isEmpty) return true;
      try {
        sb.write(utf8.decode(bytes));
        bytes.clear();
        return true;
      } on FormatException {
        return false;
      }
    }

    for (var i = 0; i < run.length; i += 3) {
      final b = int.parse(run.substring(i + 1, i + 3), radix: 16);
      if (keep.contains(b)) {
        if (!flush()) return null;
        sb.write(run.substring(i, i + 3).toUpperCase());
      } else {
        bytes.add(b);
      }
    }
    return flush() ? sb.toString() : null;
  }

  static final _nd = RegExp(r'^\p{Nd}$', unicode: true);
  static final Map<int, int> _digitValue = {};

  /// The value of a Unicode decimal digit: Nd characters come in runs of
  /// ten from 0 to 9, so it is the position in its run.
  static int _valueOf(int cp) {
    if (cp >= 0x30 && cp <= 0x39) return cp - 0x30;
    return _digitValue[cp] ??= () {
      var start = cp;
      while (_nd.hasMatch(String.fromCharCode(start - 1))) {
        start--;
      }
      return (cp - start) % 10;
    }();
  }

  /// Any Unicode decimal digit (Nd: Arabic-Indic, full-width, …) as ASCII
  /// (D49 a).
  static String asciiDigits(String value) {
    var ascii = true;
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) {
        ascii = false;
        break;
      }
    }
    if (ascii) return value;
    final sb = StringBuffer();
    for (final r in value.runes) {
      final ch = String.fromCharCode(r);
      if (_nd.hasMatch(ch)) {
        sb.write(_valueOf(r));
      } else {
        sb.write(ch);
      }
    }
    return sb.toString();
  }

  /// JS `luhn` over a digit string: any character that is not an ASCII
  /// digit (a lone surrogate half of an astral digit) fails, as `Number()`
  /// gives NaN there.
  static bool luhn(String digits) {
    var sum = 0;
    for (var i = 0; i < digits.length; i++) {
      var d = digits.codeUnitAt(digits.length - 1 - i) - 0x30;
      if (d < 0 || d > 9) return false;
      if (i.isOdd) {
        d *= 2;
        if (d > 9) d -= 9;
      }
      sum += d;
    }
    return sum % 10 == 0;
  }

  /// Digit groups joined by separators: anything but letters and digits, at
  /// most 3 characters (D44). An HTML or JS whitespace escape (`&nbsp;`
  /// `&#32;` `&#160;` `&#x20;` `&#xa0;` `\u0020` `\u00a0` `\x20`) is one
  /// separator character (D58 g).
  static const _cardEsc =
      r'&nbsp;|&#32;|&#160;|&#[xX]20;|&#[xX][aA]0;|\\u0020|\\u00[aA]0|\\[xX]20';
  static final _digitRun = RegExp(
    '\\p{Nd}+(?:(?:$_cardEsc|[^\\p{L}\\p{N}]){1,3}\\p{Nd}+)*',
    unicode: true,
  );

  /// Digit groups of a run; the digits inside an escape separator are not a
  /// group.
  static final _cardGroup = RegExp('$_cardEsc|\\p{Nd}+', unicode: true);
  static final _startsWithDigit = RegExp(r'^\p{Nd}', unicode: true);

  /// Splits a digit run where the digit script changes (D56 a; the zero's
  /// code unit differs), per UTF-16 unit as the backend does: an astral
  /// digit's halves are runs of their own and never pass Luhn.
  static List<(int, String)> _scriptRuns(String run) {
    final out = <(int, StringBuffer)>[];
    int? zero = -1;
    for (var i = 0; i < run.length; i++) {
      final cu = run.codeUnitAt(i);
      final surrogate = cu >= 0xD800 && cu <= 0xDFFF;
      final int? z = surrogate ? null : cu - _valueOf(cu);
      // NaN (a surrogate half) never equals anything.
      if (z == null || zero == null || z != zero) {
        out.add((i, StringBuffer()));
      }
      zero = z;
      out.last.$2.writeCharCode(cu);
    }
    return [for (final (o, b) in out) (o, b.toString())];
  }

  /// `[start, end)` spans of card numbers in any spelling (D44, D49, D56 a).
  static List<(int, int)> cardSpans(String text) {
    final spans = <(int, int)>[];
    for (final m in _digitRun.allMatches(text)) {
      final groups = [
        for (final g in _cardGroup.allMatches(m[0]!))
          if (_startsWithDigit.hasMatch(g[0]!))
            for (final (o, r) in _scriptRuns(g[0]!))
              (m.start + g.start + o, r.length, asciiDigits(r)),
      ];
      var i = 0;
      while (i < groups.length) {
        final digits = StringBuffer();
        for (var j = i; j < groups.length; j++) {
          digits.write(groups[j].$3);
          if (digits.length > 19) break;
          if (digits.length >= 13 && luhn(digits.toString())) {
            spans.add((groups[i].$1, groups[j].$1 + groups[j].$2));
            i = j;
            break;
          }
        }
        i++;
      }
    }
    return spans;
  }

  static bool hasCardNumber(String text) => cardSpans(text).isNotEmpty;

  static String _replaceSpans(String text, List<(int, int)> spans, String by) {
    final sb = StringBuffer();
    var at = 0;
    for (final (a, b) in spans) {
      sb
        ..write(text.substring(at, a))
        ..write(by);
      at = b;
    }
    sb.write(text.substring(at));
    return sb.toString();
  }

  // D51, D56 b: secret names.
  static const _sensitiveKeySubstrings = [
    'password', 'passwd', 'token', 'secret', 'apikey', 'authorization', //
    'cookie', 'cardnumber', 'creditcard', 'privatekey', 'sessionid',
    'credential', 'accesskey', 'clientsecret',
  ];
  static const _sensitiveKeysExact = {
    'pin', 'pan', 'otp', 'ssn', 'cvv', 'cvc', 'passcode', 'iban', 'jwt', //
  };
  static const _secretNameExtra = {
    'pwd', 'pass', 'code', 'auth', 'session', 'sid', 'card', 'refresh', //
    'access', 'sig', 'key',
  };
  static final _keyNoise = RegExp(r'[\s_.-]');
  static final _secretInfix = RegExp(
    'csrf|xsrf|signature',
    caseSensitive: false,
  );

  /// JavaScript's `toLowerCase` where it matters for ASCII names: Dart maps
  /// `İ` (U+0130) to a plain `i`, JavaScript to `i` + U+0307.
  static String _jsLower(String s) =>
      (s.contains('\u0130') ? s.replaceAll('\u0130', 'i\u0307') : s)
          .toLowerCase();

  /// The backend Redactor's `isSensitiveKey` (case and `- _ .` ignored).
  static bool _isSensitiveKey(String key) {
    final k = _jsLower(key).replaceAll(_keyNoise, '');
    if (k.isEmpty) return false;
    if (_sensitiveKeysExact.contains(k)) return true;
    return _sensitiveKeySubstrings.any(k.contains);
  }

  /// Names that make the value of a pair a secret (D51, D56 b): the whole
  /// name or its last `-`, `_` or `.` part (`data-pin`, `sms.code`) is on
  /// the shared list or exactly pwd, pass, code, auth, session, sid, card,
  /// refresh, access, sig or key; or it contains csrf, xsrf or signature.
  static bool isSecretName(String name) {
    final parts = name.split(RegExp('[-_.]')).where((p) => p.isNotEmpty);
    final last = parts.isEmpty ? '' : parts.last;
    return [name, last].any(
      (n) =>
          n.isNotEmpty &&
          (_isSensitiveKey(n) ||
              _secretNameExtra.contains(_jsLower(n)) ||
              _secretInfix.hasMatch(n)),
    );
  }

  /// A pair name as checked (D56 b): NFKC, soft hyphens removed.
  static String _cleanName(String n) {
    var ascii = true;
    for (var i = 0; i < n.length; i++) {
      if (n.codeUnitAt(i) > 0x7F) {
        ascii = false;
        break;
      }
    }
    if (ascii) return n;
    final sb = StringBuffer();
    for (final r in n.runes) {
      final k = eaNfkcNames[r];
      if (k != null) {
        sb.write(k);
      } else {
        sb.writeCharCode(r);
      }
    }
    return nfc(sb.toString()).replaceAll('\u00ad', '');
  }

  /// A value that is already a redaction marker: never redacted or counted
  /// again (D51).
  static bool isRedactionMarker(String value) =>
      value == redacted || value == ':redacted' || value == 'REDACTED';

  /// D57: a secret by position. A name (letters, digits, `_ . -`, soft
  /// hyphen), optional `[…]` index groups, then a separator run of 1–6
  /// characters without letters or digits holding an assignment mark
  /// (`:` `=` `：` `＝` `->` `=>`). Backend `PAIR_HEAD`.
  ///
  /// D58: a separator unit is `->`, `=>`, an encoded `=` or `:` (`&#61;`
  /// `&#x3d;` `&equals;` `\u003d` `\x3d` `&#58;` `&#x3a;` `&colon;`
  /// `\u003a`), or one character that is not a letter, digit,
  /// default-ignorable (`\p{Cf}`), `/`, `>`, newline or bracket.
  /// Default-ignorables may sit anywhere in the run and never count.
  static const _encodedMark =
      r'&#(?:61|[xX]3[dDaA]|58);|&(?:equals|colon);|\\u003[dDaA]|\\[xX]3[dD]';
  static final _pairHead = RegExp(
    '([\\p{L}\\p{N}_.\\-\\u00ad]{1,64})((?:\\[(?!REDACTED\\])[^\\][\\s=:：＝]{0,64}\\])*)((?:\\p{Cf}*(?:->|=>|$_encodedMark|(?!:redacted|:id\\b)[^\\p{L}\\p{N}\\p{Cf}/>\\n[\\]])){1,6}\\p{Cf}*)',
    unicode: true,
  );
  static final _mark = RegExp('=>|->|$_encodedMark|[:=：＝]');
  static final _pairChars = RegExp(r'[=:：＝>&\\]');
  static final _indexName = RegExp(r'[^\[\]]+');
  static final _semanticPrefix = RegExp(
    r'^(?:testid|bc|action|key|id|type|role)$',
  );
  static final _onlyMarker = RegExp(
    // EA-22n (D70 b): `[REDACTED]` and `:redacted` were also `[` +
    // `REDACTED` + `]` and `:` + ...; each word now has one parse (the
    // brackets and the colon are the non-letter runs around it).
    r'^[^\p{L}\p{N}]*(?:(?:REDACTED|(?<=:)redacted)[^\p{L}\p{N}]*)*$',
    unicode: true,
  );
  // Spaces and default-ignorables before a value are never the value itself
  // (D58 a); a Cf never ends a value either.
  // EA-22n (D70 b): one class per unit. Dart `\s` and `\p{Cf}` both hold
  // U+FEFF, so `(?:[^\S\n]|\p{Cf})*` had 2^n paths for n U+FEFF.
  static final _valueLead = RegExp(r'^(?:(?!\n)[\s\p{Cf}])*', unicode: true);
  static final _escapedQuote = RegExp(r'''^\\(?=["'])''');
  static final _elementLead = RegExp(r'^(?:(?!\n)[\s\p{Cf}])*/', unicode: true);
  static final _trailingDigits = RegExp(r'[-_]?\p{Nd}+$', unicode: true);
  static final _authorizationName = RegExp(
    'authorization',
    caseSensitive: false,
  );
  static final _elementValueEnd = RegExp(r'/|(?<![=-])>|$');

  /// D51/D57: the value of a pair whose name (or index group) is a secret
  /// name becomes [marker] (`:redacted` in keys, `[REDACTED]` in text). A
  /// bare name is kept (D45); a value that is only markers is neither
  /// changed nor counted. When a match is not a secret pair, scanning
  /// resumes at its value (`testid:password=x` still finds the inner pair).
  static String redactSecretPairs(String text, String marker) =>
      _redactSecretPairs(text, marker, null);

  static String _redactSecretPairs(
    String text,
    String marker,
    _Count? c, [
    _PairMode mode = _PairMode.text,
  ]) {
    if (!_pairChars.hasMatch(text)) return text;
    final sb = StringBuffer();
    var last = 0;
    var from = 0;
    while (from <= text.length) {
      final m = nextPairHead(text, from);
      if (m == null) break;
      final name = m[1]!;
      final index = m[2]!;
      final end = _headMarkEnd(m);
      from = m.start + name.length + index.length + (end > 1 ? end : 1);
      if (end < 0 ||
          (mode != _PairMode.text &&
              _runIsColon(m) &&
              index.isEmpty &&
              _semanticPrefix.hasMatch(name))) {
        continue;
      }
      if (!_secretHead(name, index)) continue;
      final start = m.start + name.length + index.length + end;
      final rest = text.substring(start);
      int len;
      var lead = '';
      var trail = '';
      if (mode == _PairMode.element) {
        // `password:/x` (D58 b): a value that starts at a `/` is the next
        // segment; the `/` stays.
        lead = _elementLead.firstMatch(rest)?[0] ?? '';
        // A `>` that is part of a `=>` or `->` mark does not end the value
        // (D60: `x=>'v'` is a pair).
        len =
            lead.length +
            _elementValueEnd.firstMatch(rest.substring(lead.length))!.start;
      } else if (mode == _PairMode.segment) {
        len = rest.length;
      } else {
        // A quote may be escaped (`{\"password\":\"x\"}`): the backslashes
        // stay around the marker.
        lead = _valueLead.firstMatch(rest)![0]!;
        // D62 b: `( [ { - @ $ …` and a string prefix letter may sit before
        // the opening quote (`password=("x")`, `password=r"x"`); they stay.
        lead += _quotePrefix.matchAsPrefix(rest, lead.length)?[0] ?? '';
        lead += _escapedQuote.firstMatch(rest.substring(lead.length))?[0] ?? '';
        final q = lead.length < rest.length ? rest[lead.length] : '';
        final after = rest.substring(lead.length);
        final close = q == '"' || q == "'" ? after.indexOf(q, 1) : -1;
        if (close > 0) {
          final esc = close > 1 && after[close - 1] == r'\' ? r'\' : '';
          len = lead.length + close + 1;
          lead += q;
          trail = '$esc$q';
        } else {
          // An unclosed quote opens a plain value: it stays, and the value
          // is the next token.
          if (q == '"' || q == "'") lead += q;
          final tail = rest.substring(lead.length);
          // D60: the value stops before the next secret pair inside it
          // (`password=x/token="v"`); that pair is scanned on its own.
          final (word, cut) = tail.startsWith(redacted)
              ? (redacted, false)
              : _valueToken(tail);
          // After an auth scheme word (or an Authorization name) the next
          // token goes too, with the same stop; D62 a: this chains while the
          // token taken ends in a scheme word, so a scheme word inside a
          // value never hides its token. After an Authorization name the
          // next token is never the next secret pair itself; after a scheme
          // word it is the credential and always goes (fail closed).
          var n = word.length;
          var cut2 = false;
          var taken = word;
          var first = true;
          while (!cut && !cut2 && taken != redacted) {
            final scheme = _schemeEnd.hasMatch(taken);
            if (!scheme && !(first && _authorizationName.hasMatch(name))) {
              break;
            }
            first = false;
            final sp = _inlineSpaces.matchAsPrefix(tail, n);
            if (sp == null || (!scheme && _secretPairAt(tail, sp.end))) break;
            final (next, c) = _valueToken(tail, sp.end);
            if (next.isEmpty) break;
            n = sp.end + next.length;
            cut2 = c;
            taken = next;
          }
          // D60, fail closed: a value that ends in a mark right before a
          // closed quote (`xtoken="v"`) takes that quoted string too, unless
          // the string is a secret name keying the next pair or the quote
          // opens the next value (`api_key='v'`).
          final q2 =
              !cut &&
                  !cut2 &&
                  word != redacted &&
                  _endMark.hasMatch(tail.substring(0, n))
              ? _quoteAhead.matchAsPrefix(tail, n)
              : null;
          if (q2 != null) {
            final esc = q2[1]!;
            final shut = tail.indexOf('$esc${q2[2]}', q2.end);
            final close = shut + esc.length + 1;
            if (shut > 0 &&
                !_openerBefore.hasMatch(
                  tail.substring(shut - 32 < 0 ? 0 : shut - 32, shut),
                ) &&
                !(_separatorAhead.hasMatch(
                      tail.substring(
                        close,
                        close + 32 > tail.length ? tail.length : close + 32,
                      ),
                    ) &&
                    _secretHead(tail.substring(q2.end, shut), ''))) {
              n = close;
            }
          }
          len = lead.length + n;
        }
      }
      final value = rest.substring(lead.length, len - trail.length);
      if (_onlyMarker.hasMatch(value)) continue;
      c?.n++;
      sb
        ..write(text.substring(last, start))
        ..write('$lead$marker$trail');
      last = from = start + len;
    }
    if (last == 0) return text;
    sb.write(text.substring(last));
    return sb.toString();
  }

  /// The end of the last mark in a pair head's separator run, or -1.
  static int _markEnd(String run) {
    var end = -1;
    for (final k in _mark.allMatches(run)) {
      end = k.end;
    }
    return end;
  }

  /// EA-22o (D73 F-3): [_markEnd] of a head's separator run (group 3),
  /// read in place. Every position of a long default-ignorable run
  /// (`a:` + `\u00ad\ufeff`… + `"`) starts a head whose run is that same
  /// stretch, so building and scanning it per head was quadratic. A mark
  /// never holds a `\p{Cf}`, so only the unit segments between the
  /// default-ignorables (at most 6 units) are scanned; the runs between them
  /// are skipped by their memoized end. Same result as [_markEnd].
  static int _headMarkEnd(Match m) {
    if (m is! _HeadMatch) return _markEnd(m[3]!);
    final s = m.input;
    final h = m._scan;
    final run = m._groups;
    var end = -1;
    var i = run;
    while (i < m.end) {
      final j = _cfEnd(h, i);
      if (j >= m.end) break;
      var k = j;
      while (k < m.end && _cfEnd(h, k) == k) {
        k += _cpAt(s, k).$2;
      }
      for (final x in _mark.allMatches(s.substring(j, k))) {
        end = j - run + x.end;
      }
      i = k;
    }
    return end;
  }

  /// [_markEnd] of a head's run and [_headMarkEnd], for the differential
  /// test.
  static int markEnd(String run) => _markEnd(run);
  static int headMarkEnd(Match m) => _headMarkEnd(m);

  /// Whether a head's separator run is exactly `:`.
  static bool _runIsColon(Match m) {
    final start = m is _HeadMatch ? m._groups : m.end - m[3]!.length;
    return m.end - start == 1 && m.input.codeUnitAt(start) == 0x3A;
  }

  /// A pair head whose name or an index-group name is a secret name. D58 h:
  /// digits glued to the end of a name (`pin1234`, `password2`, `otp_1`,
  /// `token-３`) do not hide it.
  static bool _secretHead(String name, String index) {
    String clean(String n) => _cleanName(n).replaceFirst(_trailingDigits, '');
    return isSecretName(clean(name)) ||
        _indexName.allMatches(index).any((g) => isSecretName(clean(g[0]!)));
  }

  /// A secret name and a separator run holding a mark start exactly at [i]
  /// (D60; the device step uses it for the same boundary).
  static bool secretPairAt(String s, int i) => _secretPairAt(s, i);

  /// A secret name and a separator run holding a mark start exactly at [i]
  /// (a bounded prefix match).
  static bool _secretPairAt(String s, int i) {
    final m = _pairHeadAt(s, i);
    return m != null && _headMarkEnd(m) >= 0 && _secretHead(m[1]!, m[2]!);
  }

  /// The unquoted text value token at the start of [s] (D60): up to
  /// whitespace or `, ; & ) ] } " '` (a format character never ends it), and
  /// never past a run of `/ = : > ;` or format characters that is followed
  /// by a secret pair (`x/token="v"` → `x`). Returns the token and whether
  /// it was cut.
  static (String, bool) _valueToken(String s, [int from = 0]) {
    var i = from;
    while (i < s.length && _tokenChar.hasMatch(s[i])) {
      if (boundaryAt(s, i) == 0) {
        i++;
        continue;
      }
      var j = i;
      for (int w; j < s.length && (w = boundaryAt(s, j)) > 0;) {
        if (!_tokenChar.hasMatch(s[j])) break;
        j += w;
      }
      if (_secretPairAt(s, j)) return (s.substring(from, i), true);
      i = j;
    }
    return (s.substring(from, i), false);
  }

  static final _cfChar = RegExp(r'^\p{Cf}$', unicode: true);

  /// The length (1 or 2 UTF-16 units) of the D60 boundary character at [i]
  /// (D62 h: `/ = : > ; | + # ?`, tab, or any `\p{Cf}` code point, astral
  /// ones included), or 0.
  static int boundaryAt(String s, int i) {
    final cu = s.codeUnitAt(i);
    switch (cu) {
      case 0x2F ||
          0x3D ||
          0x3A ||
          0x3E ||
          0x3B ||
          0x7C ||
          0x2B ||
          0x23 || //
          0x3F ||
          0x09:
        return 1;
    }
    if (cu < 0xAD) return 0;
    if (cu >= 0xD800 &&
        cu <= 0xDBFF &&
        i + 1 < s.length &&
        (s.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      return _cfChar.hasMatch(s.substring(i, i + 2)) ? 2 : 0;
    }
    return _cfChar.hasMatch(s[i]) ? 1 : 0;
  }

  static final _tokenChar = RegExp(r'''\p{Cf}|[^\s,;&)\]}"']''', unicode: true);

  /// A token that is, or ends in, an auth scheme word after a
  /// non-alphanumeric (`Bearer`, `mode=Bearer`, `x/Basic`; D62 a).
  static final _schemeEnd = RegExp(
    r'(?:^|[^A-Za-z0-9])(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)$',
    caseSensitive: false,
  );

  /// D62 b′: up to 3 punctuation characters before an opening quote, or up
  /// to 2 and one r/u/b/f string prefix letter right before it.
  static final _quotePrefix = RegExp(
    r'''(?:[^\w\s"'\\,;&]{1,3}|[^\w\s"'\\,;&]{0,2}[rubfRUBF])(?=\\?["'])''',
    unicode: true,
  );
  static final _endMark = RegExp(
    '(?:=>|->|$_encodedMark|[:=：＝])\\p{Cf}*\$',
    unicode: true,
  );
  static final _inlineSpaces = RegExp(r'[^\S\n]+');
  static final _quoteAhead = RegExp(
    r'''(?:(?!\n)[\s\p{Cf}])*(\\?)(["'])''',
    unicode: true,
  );
  static final _openerBefore = RegExp(
    r'(?:[:=>：＝])[\s\p{Cf}]*$',
    unicode: true,
  );
  static final _separatorAhead = RegExp(
    r'^[\s\p{Cf}]*(?:=>|->|[:=：＝])',
    unicode: true,
  );

  /// An auth scheme value that is token-shaped (D53 e, D57): 8+ characters
  /// with a digit, one of `+/=_-`, a lower-then-upper pair, or 20+.
  static bool tokenShaped(String v) =>
      v.length >= 8 && (_tokenShapedChar.hasMatch(v) || v.length >= 20);
  static final _tokenShapedChar = RegExp(r'[\d+/=_-]|[a-z][A-Z]');

  /// EA-22p (R-36-F1): the Authorization name both auth rules start with.
  /// Their name finders ([_keyAuthName], [_contextAuthName]) are built from
  /// it too, so a finder cannot find a name its rule does not; a test ties
  /// it to the text rule's precheck words in both directions.
  static const _authName = r'(?:proxy-)?authorization';
  static final _keyAuthorization = RegExp(
    '\\b($_authName'
    r'''["'\\\]]*[^\S\n]*(?:[:=,](?!redacted)|=>|->)?[^\S\n]*["'\\[]*)(?![^A-Za-z0-9/>]*:redacted)([^/>]+)''',
    caseSensitive: false,
  );
  static final _headSeparator = RegExp('[:=,>]');
  static final _startsWithScheme = RegExp(
    r'^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)\b',
    caseSensitive: false,
  );
  static final _keyScheme = RegExp(
    r'\b(bearer|basic|token|digest|apikey)([^\S\n]+)([A-Za-z0-9._~+=-]{8,})',
    caseSensitive: false,
  );

  /// Schemes in keys (D57): an Authorization name in any code spelling takes
  /// the rest of the segment (with no separator only before a known scheme
  /// word), and a scheme word before a token-shaped value:
  /// `id/Basic dXNlcjpwYXNz` → `id/Basic :redacted`.
  static String _redactKeySchemes(String key, _Count? c) {
    // EA-22o (D72, D73 F-1/F-2): matched by [_replaceAuth], linear.
    final out = _replaceAuth(key, true, (m) {
      final head = m[1]!;
      if (!_headSeparator.hasMatch(head) &&
          !_startsWithScheme.hasMatch(m[2]!)) {
        return m[0]!;
      }
      c?.n++;
      return '$head:redacted';
    });
    return out.replaceAllMapped(_keyScheme, (m) {
      if (!tokenShaped(m[3]!)) return m[0]!;
      c?.n++;
      return '${m[1]}${m[2]}:redacted';
    });
  }

  static const _emailWhole = r'^[^@\s]+@[^@\s][^@\s.]*\.[^@\s]+$';

  /// Tokens that are credentials on their own.
  static final _strongTokens = [
    RegExp(
      r'^(?:otp|pin|cvv|cvc|code|passcode|verification|verify|2fa|mfa)[-_ =:]?[0-9]{3,8}$',
      caseSensitive: false,
    ),
    // EA-22o (D73 F-4): the domain `[^@\s]+\.[^@\s]+` tried every dot
    // (quadratic on `a@b....@`); it is a first unit, then the first later
    // dot, which is the same language with one parse.
    RegExp(_emailWhole),
    RegExp(r'^\+[0-9][0-9 -]{7,}$'),
    RegExp(r'^eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*$'),
    RegExp(
      r'^(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}$|^(?:ghp|gho|ghs|github_pat|xox[abpr]|bct|bcs|bci|AKIA)[A-Za-z0-9_-]{8,}$',
    ),
  ];

  /// A named one-time code anywhere: "Code 482913", "otp: 4821".
  // EA-22o (D72): `\s*[:=#]?\s*` split one space run between two
  // quantifiers in every way (quadratic); `\s*(?:[:=#]\s*)?` is the same
  // language with one split.
  static final _namedCode = RegExp(
    r'\b(?:otp|pin|cvv|cvc|code|passcode)\s*(?:[:=#]\s*)?[0-9]{3,8}\b',
    caseSensitive: false,
  );

  /// [_namedCode], for the EA-22o equivalence test.
  static RegExp get namedCodePattern => _namedCode;

  /// An international phone number with spaces, dots or dashes (9+ digits).
  static final _phone = RegExp(
    r'\+[0-9]{1,3}(?:[ .\-]{1,2}\(?[0-9]{2,4}\)?){2,5}',
  );

  static List<(int, int)> _phoneSpans(String text) => !_need(text.contains('+'))
      ? const []
      : [
          for (final m in _phone.allMatches(text))
            if (RegExp('[0-9]').allMatches(m[0]!).length >= 9) (m.start, m.end),
        ];

  static final _spelledPassword = RegExp(
    r'p[a@4][s5$]{2}w[o0]rd|passwd',
    caseSensitive: false,
  );
  static final _decoration = RegExp(r'[0-9@$]');
  static final _letterOne = RegExp(r'^\p{L}$', unicode: true);
  static final _numberOne = RegExp(r'^\p{N}$', unicode: true);
  static final _cpClass = <int, int>{};

  /// EA-22k: `\p{L}` (bit 1) and `\p{N}` (bit 2) of one code point, by
  /// table for ASCII and through a bounded cache otherwise (a regex scan
  /// with a Unicode property costs about 0.35 µs per character).
  static int _classOf(int cp) {
    if (cp < 0x80) {
      if (cp >= 0x30 && cp <= 0x39) return 2;
      return (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) ? 1 : 0;
    }
    final known = _cpClass[cp];
    if (known != null) return known;
    final ch = String.fromCharCode(cp);
    final k =
        (_letterOne.hasMatch(ch) ? 1 : 0) | (_numberOne.hasMatch(ch) ? 2 : 0);
    if (_cpClass.length < 4096) _cpClass[cp] = k;
    return k;
  }

  /// D45: one token of 8+ characters with a letter, a digit and a symbol
  /// (not `- _ . ~ / :`).
  static bool isPasswordLikeToken(String token) {
    if (token.runes.length < 8) return false;
    var letter = false;
    var number = false;
    var symbol = false;
    for (final cp in token.runes) {
      final k = _classOf(cp);
      if (k & 1 != 0) letter = true;
      if (k & 2 != 0) number = true;
      // `[^\p{L}\p{N}\-_.~/:]`
      if (k == 0 &&
          cp != 0x2D &&
          cp != 0x5F &&
          cp != 0x2E &&
          cp != 0x7E &&
          cp != 0x2F &&
          cp != 0x3A) {
        symbol = true;
      }
      if (letter && number && symbol) return true;
    }
    return false;
  }

  /// EA-22m (D68 a): the fewest UTF-16 units a secret token has (`a@b.c`);
  /// a test checks it is the rules' own minimum.
  static const minSecretUnits = 5;

  /// One whitespace-free token that is a secret by itself (D45 rules 2–4).
  static bool isSecretToken(String token) {
    // EA-22k: every rule below needs at least 5 UTF-16 units (`a@b.c`).
    if (!_need(token.length >= minSecretUnits)) return false;
    if (_strongTokens.any((r) => r.hasMatch(token))) return true;
    if (_spelledPassword.hasMatch(token) && _decoration.hasMatch(token)) {
      return true;
    }
    return isPasswordLikeToken(token);
  }

  /// A route segment or screen name that carries a secret: a card in any
  /// spelling, a named code, a phone number, or a token that is a secret by
  /// itself. Plain words (`password`, `Reset password`, `Step 2: Payment`)
  /// are kept. Decoded by the caller.
  static bool isSecretSegment(String seg) {
    final s = collapseSpaces(seg);
    if (s.isEmpty) return false;
    if (hasCardNumber(s)) return true;
    if (_namedCode.hasMatch(s) || _phoneSpans(s).isNotEmpty) return true;
    return s.split(' ').any(isSecretToken);
  }

  // ----------------------------------------------------------- free text

  /// The backend Redactor's text rules (`src/agents/redaction.ts`).
  ///
  /// D53 e, D57 c: in an Authorization header any value after the scheme
  /// is the credential, in any casing and code spelling (`Authorization:`,
  /// escaped JSON, `addHeader("Authorization", "…")`, `=>`, `->`, a tab or
  /// no separator; with no separator only after a known scheme word). Its
  /// token is never `=`, a scheme word or another Authorization name.
  // D60, fail closed: a token that ends in `=` followed by a closed quoted
  // string (`Bearer abcpin='4821'`) takes that string too.
  static const _notOpener = r'(?<![:=>：＝][\s\p{Cf}]*)';
  static const _quoteTail =
      '((?<==)[\\s\\p{Cf}]*(?:\\\\"[^"\\n]{0,256}?$_notOpener\\\\"'
      "|\\\\'[^'\\n]{0,256}?$_notOpener\\\\'"
      '|"[^"\\n]{0,256}$_notOpener"'
      "|'[^'\\n]{0,256}$_notOpener'))?";
  static const _authContextHead =
      '\\b($_authName'
      r'''["'\\\]]*\s*(?:[:=,]|=>|->)?\s*["'\\[]*)''';
  static const _authContextRest =
      r'''(?!REDACTED\])(?:([A-Za-z][A-Za-z0-9-]*)\s+)?(?!REDACTED\]|=|(?:bearer|basic|token|digest|apikey|(?:proxy-)?authorization)\b)([A-Za-z0-9._~+/=-]+[^\s"'&,;}]*)'''
      '$_quoteTail';
  static final _authContext = RegExp(
    '$_authContextHead$_authContextRest',
    caseSensitive: false,
    unicode: true,
  );
  // EA-22o: the rule after its head, matched where the head ends.
  static final _authContextAfter = RegExp(
    _authContextRest,
    caseSensitive: false,
    unicode: true,
  );
  static final _schemeWordAny = RegExp(
    r'^(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)$',
    caseSensitive: false,
  );
  static final _markerAhead = RegExp(r'^\s+\[REDACTED\]');

  /// D53 e, D57 b: elsewhere a scheme word in any casing is a secret only
  /// before a token-shaped value ([tokenShaped], tested case-sensitively):
  /// `Token balance` stays, `bEaReR abc123def456` goes.
  static final _authScheme = RegExp(
    r'\b(bearer|basic|token|digest|apikey)\s+([A-Za-z0-9._~+/=-]{8,})'
    '$_quoteTail',
    caseSensitive: false,
    unicode: true,
  );
  static final _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}',
  );

  /// EA-22n (QA EA-35 R-F1): the JWT precheck is the rule's literal lead.
  static final _jwtLead = literalLead(_jwt.pattern);

  /// EA-22n (D70 b): the patterns rewritten to one class per unit, for the
  /// test that times each on its own (some are reachable only behind
  /// others).
  /// With each: whether the code searches with it (`hasMatch`,
  /// `allMatches`); otherwise it only matches at a position (`matchAsPrefix`).
  static List<(RegExp, bool)> get unitClassPatterns => [
    (_valueLead, true),
    (_elementLead, true),
    (_quoteAhead, false),
    (_openerBefore, true),
    (_separatorAhead, true),
    (_onlyMarker, true),
  ];

  /// The JWT rule and its precheck lead, for the test that pins both.
  static RegExp get jwtPattern => _jwt;
  static String get jwtLead => _jwtLead;

  /// The literal text every match of [re] starts with: the letters, digits
  /// and `_` after a leading `\b` or `^`, up to the first other token (a
  /// letter a quantifier applies to is not part of it). Case-sensitive
  /// patterns only.
  static String literalLead(String re) {
    var i = re.startsWith(r'\b') ? 2 : (re.startsWith('^') ? 1 : 0);
    final from = i;
    while (i < re.length) {
      final c = re.codeUnitAt(i);
      final word =
          (c >= 0x30 && c <= 0x39) ||
          (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A) ||
          c == 0x5F;
      if (!word) break;
      i++;
    }
    var end = i;
    if (i < re.length && '?*+{'.contains(re[i]) && end > from) end--;
    return re.substring(from, end);
  }

  static final _knownKeys = RegExp(
    r'\b(?:bc(?:[isawpvt]|pd)_[A-Za-z0-9_-]{20,}|bcsdk\.v[0-9]+\.[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}'
    r'|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|sk-[A-Za-z0-9_-]{20,}|(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{8,}|whsec_[A-Za-z0-9]{10,}|AIza[0-9A-Za-z_-]{30,})\b',
  );
  static final _urlUserinfo = RegExp(
    r'\b([a-z][a-z0-9+.-]{0,31}://)[^\s/@:]+:[^\s/@]+@',
    caseSensitive: false,
  );
  static final _sensitiveTextKey = RegExp(
    r'password|passwd|secret|token|api[_-]?key|authorization|cookie|session[_-]?id|private[_-]?key|credential',
    caseSensitive: false,
  );
  // The separator may be a run (`:=`, `==`, `=>`, `->`): the value starts
  // after it.
  // Default-ignorables (`\p{Cf}`) around the separator are never the value
  // (D58 a).
  static const _pairKey = r'''((?:\\?["'])?)([A-Za-z0-9_.-]{1,128})\1''';
  static const _pairRest =
      r'''([\s\p{Cf}]*(?:-\p{Cf}*>|[:=](?:\p{Cf}*[=>])*)[\s\p{Cf}]*)((?:[^\w\s\p{Cf}"'\\,;&]{1,3}|[^\w\s\p{Cf}"'\\,;&]{0,2}[rubfRUBF])(?=\\?["']))?((?:\\?["'])?)(?=[^\s\p{Cf}"'&,;}=>])''';
  static final _pair = RegExp('$_pairKey$_pairRest', unicode: true);
  // EA-22o: [_pair] after its key (and closing quote), matched where an
  // unquoted key ends.
  static final _pairAfterKey = RegExp(_pairRest, unicode: true);
  static final _valueChar = RegExp(r'''[^\s"'&,;}]''');
  // A value that is only markers and punctuation (`[REDACTED]/[REDACTED]`)
  // is kept, so a second pass is stable.
  static final _markerOnlyValue = RegExp(
    r'^[^\p{L}\p{N}]*(?:(?:\[REDACTED\]|:redacted)[^\p{L}\p{N}]*)+$',
    unicode: true,
  );
  static final _asciiTrailingDigits = RegExp(r'[-_]?[0-9]+$');
  static final _spacedCard = RegExp(r'\b[0-9](?:[ -]?[0-9]){12,18}\b');

  /// The backend's extra free-text rules.
  static bool _isAlnumUnit(int c) =>
      (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A);
  static bool _isWordUnit(int c) => c == 0x5F || _isAlnumUnit(c);
  // `[A-Za-z0-9._%+-]`
  static bool _emailRun(int c) =>
      _isAlnumUnit(c) ||
      c == 0x2E ||
      c == 0x5F ||
      c == 0x25 ||
      c == 0x2B ||
      c == 0x2D;
  // `[A-Za-z0-9_-]`
  static bool _namedSecretRun(int c) => _isWordUnit(c) || c == 0x2D;
  static final _namedSecretNeed = RegExp(
    'secret|passwd|password|passcode|token|apikey|api_key|privatekey',
    caseSensitive: false,
  );

  /// D62 c: [re] starts with a run of [run] characters and matches from any
  /// word boundary in it if and only if it matches from the first one, so it
  /// is tried once per run (linear, the same matches as a global replace).
  static String _replaceByRun(
    String s,
    RegExp re,
    bool Function(int) run,
    bool need,
    _Count c,
  ) {
    // EA-22k: [need] is false when a part every match contains is missing,
    // so nothing can match. Characters are tested by code unit (both runs
    // are ASCII).
    if (!_need(need)) return s;
    final sb = StringBuffer();
    var last = 0;
    var i = 0;
    while (i < s.length) {
      final w = _isWordUnit(s.codeUnitAt(i));
      if (!run(s.codeUnitAt(i)) ||
          (i > 0 && _isWordUnit(s.codeUnitAt(i - 1))) == w) {
        i++;
        continue;
      }
      final m = re.matchAsPrefix(s, i);
      if (m != null) {
        sb
          ..write(s.substring(last, i))
          ..write(redacted);
        c.n++;
        i = last = m.end;
        continue;
      }
      while (i < s.length && run(s.codeUnitAt(i))) {
        i++;
      }
    }
    if (last == 0) return s;
    sb.write(s.substring(last));
    return sb.toString();
  }

  static final _email = RegExp(
    r'\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b',
  );
  static final _namedSecret = RegExp(
    r'\b[A-Za-z0-9_-]*(?:secret|passwd|password|passcode|token|apikey|api_key|privatekey)[-_:=][A-Za-z0-9_-]{3,}\b',
    caseSensitive: false,
  );
  // EA-22o (D72): as [_namedCode]; group 2 holds no digit, so it always ends
  // at the first digit after the word and the match is unchanged.
  static final _codePair = RegExp(
    r'\b(otp|pin|cvv|cvc|code|passcode)((?:\s+(?:is|was|are))?\s*(?:[:=#]\s*)?)[0-9]{3,8}\b',
    caseSensitive: false,
  );
  // Tokens end at whitespace and at `/` (D56 c).
  static final _token = RegExp('[^\\s\u200b/]+');
  static final _percent = RegExp('%[0-9a-fA-F]{2}');

  // EA-22k: a part every match of the rule contains; without it the rule
  // cannot match, so the scan is skipped (same result, less work).
  // Unicode case folding, as the rules (`ſ`, the Kelvin sign).
  static final _authSchemeNeed = RegExp(
    'bearer|basic|token|digest|apikey',
    caseSensitive: false,
    unicode: true,
  );
  static final _authContextNeed = RegExp(
    'authorization',
    caseSensitive: false,
    unicode: true,
  );
  // EA-22l (D68 a): one part of every alternative of [_knownKeys]; a test
  // derives the parts from the pattern and fails when this list drifts.
  static const _knownKeyParts = [
    'bc',
    'gh',
    'github_pat',
    'xox',
    'AKIA',
    'sk',
    'rk_',
    'pk_',
    'whsec_',
    'AIza',
  ];

  /// EA-22l (D68 a): the known-key rule and its precheck parts, for the test
  /// that checks every alternative of the rule contains one of the parts.
  static RegExp get knownKeysPattern => _knownKeys;
  static List<String> get knownKeyParts => _knownKeyParts;

  /// The whole-token rules (`ghp_…`, `github_pat_…`, `bct…`), for the same
  /// test: each of their key prefixes holds one of [knownKeyParts].
  static List<RegExp> get tokenPatterns => _strongTokens;

  /// EA-22l (D68 a): when true, every precheck passes, so each rule runs as
  /// it would without the prechecks. Tests compare both outputs; the
  /// prechecks only skip work and never change a result.
  static bool debugNoPrechecks = false;
  static bool _need(bool b) => b || debugNoPrechecks;
  static final _codePairNeed = RegExp(
    'otp|pin|cvv|cvc|code',
    caseSensitive: false,
  );

  // EA-22m (D68 a): the ASCII word lists are the need patterns' own
  // alternatives, so a list can never drift from its pattern; a test checks
  // that every word of each rule reaches it.
  static final _schemeWords = _authSchemeNeed.pattern.split('|');
  static final _contextWords = _authContextNeed.pattern.split('|');
  static final _namedWords = _namedSecretNeed.pattern.split('|');
  static final _codeWords = _codePairNeed.pattern.split('|');

  /// Each rule guarded by a word precheck with the words the precheck looks
  /// for (scheme, auth context, named secret, code pair), for the test that
  /// every word of each rule reaches it.
  static List<(RegExp, List<String>)> get wordPrechecks => [
    (_authScheme, _schemeWords),
    (_authContext, _contextWords),
    (_namedSecret, _namedWords),
    (_codePair, _codeWords),
  ];
  static final _asciiLetter = RegExp('[A-Za-z]');
  static final _asciiDigitRe = RegExp('[0-9]');

  /// Whether [s] contains one of [words] in any casing, exactly as the
  /// case-insensitive [re] (which matches one of them) would find. ASCII
  /// text is lowercased and searched; other text uses [re], whose case
  /// folding may map a non-ASCII letter to an ASCII one.
  static bool _hasWordCi(String s, RegExp re, List<String> words) {
    if (!identical(s, _lcOf)) {
      _lcOf = s;
      _lc = null;
      for (var i = 0; i < s.length; i++) {
        if (s.codeUnitAt(i) >= 0x80) break;
        if (i == s.length - 1) _lc = s.toLowerCase();
      }
    }
    final l = _lc;
    if (l == null) return s.isNotEmpty && re.hasMatch(s);
    for (final w in words) {
      if (l.contains(w)) return true;
    }
    return false;
  }

  // The last string [_hasWordCi] saw and its lowercase form (null when it
  // has a non-ASCII unit). One isolate runs this code at a time.
  static String? _lcOf;
  static String? _lc;

  static bool _hasAsciiDigit(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c >= 0x30 && c <= 0x39) return true;
    }
    return false;
  }

  /// EA-22m (D68 a): the digit prechecks, for the test that each accepts
  /// every digit its rules take.
  static bool digitPrecheck(String s) => _hasAsciiDigit(s);
  static bool anyDigitPrecheck(String s) => _maybeDigit(s);

  /// An ASCII digit or any non-ASCII unit (a digit of another script).
  static bool _maybeDigit(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if ((c >= 0x30 && c <= 0x39) || c >= 0x80) return true;
    }
    return false;
  }

  /// A superset of `[^\s\u200b/]{5,}`: a run of 5 units that are not ASCII
  /// whitespace or `/` (non-ASCII units count as token units).
  static bool _hasLongToken(String s) {
    var run = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x20 || (c >= 0x09 && c <= 0x0D) || c == 0x2F) {
        run = 0;
      } else if (++run >= minSecretUnits) {
        return true;
      }
    }
    return false;
  }

  static String _countIf(
    bool need,
    RegExp r,
    String text,
    _Count c,
    String Function(Match) by,
  ) => _need(need) ? _count(r, text, c, by) : text;

  static String _count(
    RegExp r,
    String text,
    _Count c,
    String Function(Match) by,
  ) => text.replaceAllMapped(r, (m) {
    // A rule may decline a match by returning it unchanged; that is not a
    // redaction (backend `Redactor.text`).
    final out = by(m);
    if (out != m[0]) c.n++;
    return out;
  });

  // ------------------------------- Authorization heads without backtracking
  //
  // EA-22o (D72, D73 F-1/F-2): [_keyAuthorization] and [_authContext] share
  // a head: the name, then quotes and `]` (Q1), spaces (W1), an optional
  // mark, spaces (W2), quotes and `[` (Q2). With no mark the two space runs,
  // and with nothing between them the two quote runs, split one run in
  // every way, and every split ran the rest of the rule again (whose
  // `:redacted` look-ahead scans a run itself): cubic on `authorization` +
  // 1,000 U+FEFF + `=x` (0.9 s). Here the regex's own backtracking order is
  // followed with each (part, position) answer computed once: the head ends
  // at the first position, in that order, where the rest of the rule
  // matches; the rest depends only on that position. Linear; tests compare
  // both on generated text.

  // EA-22p (R-36-F1): from [_authName], with each rule's own flags.
  static final _keyAuthName = RegExp(
    '\\b$_authName',
    caseSensitive: _keyAuthorization.isCaseSensitive,
    unicode: _keyAuthorization.isUnicode,
  );
  static final _contextAuthName = RegExp(
    '\\b$_authName',
    caseSensitive: _authContext.isCaseSensitive,
    unicode: _authContext.isUnicode,
  );
  static final _redactedAhead = RegExp('redacted', caseSensitive: false);
  static final _colonRedacted = RegExp(':redacted', caseSensitive: false);
  static final _notKeyWordChar = RegExp('[^A-Za-z0-9/>]', caseSensitive: false);

  /// The [_keyAuthorization] (when [key]) or [_authContext] matches of [s],
  /// as `allMatches`, for the differential test.
  static List<Match> authHeadMatches(String s, {required bool key}) {
    final all = <Match>[];
    _replaceAuth(s, key, (m) {
      all.add(m);
      return m[0]!;
    });
    return all;
  }

  static RegExp get keyAuthorizationPattern => _keyAuthorization;
  static RegExp get authContextPattern => _authContext;

  /// EA-22p (R-36-F1): the name finders of the key rule and the text rule.
  static RegExp get keyAuthNamePattern => _keyAuthName;
  static RegExp get contextAuthNamePattern => _contextAuthName;

  /// `s.replaceAllMapped(key ? _keyAuthorization : _authContext, by)`.
  static String _replaceAuth(String s, bool key, String Function(Match) by) {
    final name = key ? _keyAuthName : _contextAuthName;
    if (!name.hasMatch(s)) return s;
    final scan = _AuthScan(s, key);
    final sb = StringBuffer();
    var last = 0;
    var i = 0;
    while (i <= s.length) {
      final it = name.allMatches(s, i).iterator;
      if (!it.moveNext()) break;
      final n = it.current;
      final m = scan.matchAt(n.start, n.end);
      if (m == null) {
        // As the regex: no head end fits, so the search goes on at the
        // next position (a shorter name never fits: it would start later).
        i = n.start + 1;
        continue;
      }
      sb
        ..write(s.substring(last, m.start))
        ..write(by(m));
      last = i = m.end;
    }
    if (last == 0) return s;
    sb.write(s.substring(last));
    return sb.toString();
  }

  /// [_countIf] for [_authContext].
  static String _countAuth(
    bool need,
    String text,
    _Count c,
    String Function(Match) by,
  ) => _need(need)
      ? _replaceAuth(text, false, (m) {
          final out = by(m);
          if (out != m[0]) c.n++;
          return out;
        })
      : text;

  // ------------------------------------------------ linear pair search (D62 c)

  /// The two pair patterns, for the differential test of [nextPairHead] and
  /// [nextPair] against a plain regex search.
  static RegExp get pairHeadPattern => _pairHead;
  static RegExp get pairPattern => _pair;

  /// Whether the code point at [i] is a letter or a number, and its length.
  static (bool, int) _lnAt(String s, int i) {
    final cu = s.codeUnitAt(i);
    if (cu < 0x80) {
      return (
        (cu >= 0x30 && cu <= 0x39) ||
            (cu >= 0x41 && cu <= 0x5A) ||
            (cu >= 0x61 && cu <= 0x7A),
        1,
      );
    }
    if (cu >= 0xD800 &&
        cu <= 0xDBFF &&
        i + 1 < s.length &&
        (s.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      final cp =
          0x10000 + ((cu - 0xD800) << 10) + (s.codeUnitAt(i + 1) - 0xDC00);
      return (_classOf(cp) != 0, 2);
    }
    return (_classOf(cu) != 0, 1);
  }

  static bool _midPair(String s, int q) =>
      q > 0 &&
      (s.codeUnitAt(q) & 0xFC00) == 0xDC00 &&
      (s.codeUnitAt(q - 1) & 0xFC00) == 0xD800;

  // ------------------------------------- pair heads without backtracking (D68 b)
  //
  // EA-22l: [_pairHead] is matched by hand. A regex tries every name length
  // and, for each, scans the default-ignorable run after it again; a name
  // class that also holds non-letters (`_ . -` and U+00AD, which is itself
  // `\p{Cf}`) made every position of a long run a start, so the cost grew
  // with the square of the run. Here each position's facts are computed
  // once per string (where its `\p{Cf}` run ends, whether a separator unit
  // starts there, the farthest index-group end with a unit after it), so a
  // search is linear and a match at one start costs at most 64 steps. The
  // result is the regex's own: the longest name, then the most index groups,
  // that a separator unit follows; the unit run is then matched by
  // [_pairRun], which is linear. Tests compare both on generated text.

  static final _pairUnit = RegExp(
    '(?:->|=>|$_encodedMark|(?!:redacted|:id\\b)[^\\p{L}\\p{N}\\p{Cf}/>\\n[\\]])',
    unicode: true,
  );
  static final _pairRun = RegExp(
    '(?:\\p{Cf}*(?:->|=>|$_encodedMark|(?!:redacted|:id\\b)[^\\p{L}\\p{N}\\p{Cf}/>\\n[\\]])){1,6}\\p{Cf}*',
    unicode: true,
  );
  static final _indexGroup = RegExp(
    '\\[(?!REDACTED\\])[^\\][\\s=:：＝]{0,64}\\]',
    unicode: true,
  );
  static final _cfOne = RegExp(r'^\p{Cf}$', unicode: true);
  static final _cpCf = <int, bool>{};

  static bool _cfCp(int cp) {
    if (cp < 0xAD) return false;
    final known = _cpCf[cp];
    if (known != null) return known;
    final v = _cfOne.hasMatch(String.fromCharCode(cp));
    if (_cpCf.length < 4096) _cpCf[cp] = v;
    return v;
  }

  /// The code point at [i] and its length in units (a lone surrogate is one
  /// code point, as in a unicode regex).
  static (int, int) _cpAt(String s, int i) {
    final cu = s.codeUnitAt(i);
    if ((cu & 0xFC00) == 0xD800 &&
        i + 1 < s.length &&
        (s.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      return (
        0x10000 + ((cu - 0xD800) << 10) + (s.codeUnitAt(i + 1) - 0xDC00),
        2,
      );
    }
    return (cu, 1);
  }

  /// The length of the name-class (`[\p{L}\p{N}_.\-\u00ad]`) code point at
  /// [i], or 0.
  static int _nameAt(String s, int i) {
    final cu = s.codeUnitAt(i);
    if (cu == 0x5F || cu == 0x2E || cu == 0x2D || cu == 0xAD) return 1;
    final (ln, w) = _lnAt(s, i);
    return ln ? w : 0;
  }

  // Per-string facts, for the last few strings scanned (the pair loop and
  // the value-token check alternate between a text and its parts). One
  // isolate runs this code at a time.
  static final _scans = <_HeadScan>[];

  static _HeadScan _scanOf(String s) {
    for (final x in _scans) {
      if (identical(x.s, s)) return x;
    }
    final x = _HeadScan(s);
    if (_scans.length >= 4) _scans.removeAt(0);
    _scans.add(x);
    return x;
  }

  /// The end of the `\p{Cf}` run that starts at [i] (memoized per run).
  static int _cfEnd(_HeadScan h, int i) {
    final s = h.s;
    final known = h.cfEnd[i];
    if (known != 0) return known - 1;
    var j = i;
    while (j < s.length) {
      final (cp, w) = _cpAt(s, j);
      if (!_cfCp(cp)) break;
      j += w;
    }
    for (var k = i; k < j; k++) {
      h.cfEnd[k] = j + 1;
    }
    h.cfEnd[j] = j + 1;
    return j;
  }

  /// Whether `\p{Cf}*` and a separator unit match at [e].
  static bool _unitAfter(_HeadScan h, int e) {
    final known = h.unit[e];
    if (known != 0) return known == 1;
    final u = _cfEnd(h, e);
    final ok = u < h.s.length && _pairUnit.matchAsPrefix(h.s, u) != null;
    h.unit[e] = ok ? 1 : 2;
    return ok;
  }

  /// The farthest end of the index groups that start at [k] after which a
  /// separator unit follows (the regex's greedy choice), or -1 when none
  /// does (no head can end its name at [k]).
  static int _groupsEnd(_HeadScan h, int k) {
    final known = h.groups[k];
    if (known != 0) return known - 2;
    // The chain of index-group ends from [k]; each end's answer depends only
    // on the ends after it, so they are filled from the last.
    final s = h.s;
    final chain = <int>[k];
    var best = -1;
    var e = k;
    while (e < s.length && s.codeUnitAt(e) == 0x5B) {
      final g = _indexGroup.matchAsPrefix(s, e);
      if (g == null) break;
      e = g.end;
      if (h.groups[e] != 0) {
        best = h.groups[e] - 2;
        break;
      }
      chain.add(e);
    }
    for (var x = chain.length - 1; x >= 0; x--) {
      final at = chain[x];
      if (best < 0 && _unitAfter(h, at)) best = at;
      h.groups[at] = best + 2;
    }
    return best;
  }

  /// EA-22o (D73 F-3): the end of [_pairRun] matched at [e] (where a unit
  /// is known to follow), without the regex: the regex rescanned the whole
  /// default-ignorable run for each head that shares it. Each iteration is
  /// the `\p{Cf}` run (memoized) and the first unit alternative there; no
  /// unit starts with a `\p{Cf}`, so the regex never backtracks into the
  /// run, and the trailing run follows the last unit.
  static int _runEnd(_HeadScan h, int e) {
    final s = h.s;
    var end = e;
    for (var n = 0; n < 6; n++) {
      final u = _cfEnd(h, end);
      if (u >= s.length) break;
      final m = _pairUnit.matchAsPrefix(s, u);
      if (m == null) break;
      end = m.end;
    }
    return _cfEnd(h, end);
  }

  /// [_pairRun] matched at [e] by [_runEnd], and the regex itself, for the
  /// differential test.
  static int pairRunEnd(String s, int e) => _runEnd(_scanOf(s), e);
  static RegExp get pairRunPattern => _pairRun;

  /// [_pairHead] matched at exactly [i], for the differential test.
  static Match? pairHeadAt(String s, int i) => _pairHeadAt(s, i);

  /// [_pairHead] matched at exactly [i] (as `matchAsPrefix`), linear.
  static Match? _pairHeadAt(String s, int i) {
    if (i < 0 || i > s.length) return null;
    // A sticky unicode match that starts inside a surrogate pair is left to
    // the regex (no caller starts there; it fails at once).
    if (i < s.length && _midPair(s, i)) return _pairHead.matchAsPrefix(s, i);
    final h = _scanOf(s);
    final ends = <int>[];
    var k = i;
    while (ends.length < 64 && k < s.length) {
      final w = _nameAt(s, k);
      if (w == 0) break;
      k += w;
      ends.add(k);
    }
    for (var x = ends.length - 1; x >= 0; x--) {
      final e = _groupsEnd(h, ends[x]);
      if (e < 0) continue;
      return _HeadMatch(s, i, ends[x], e, _runEnd(h, e), h);
    }
    return null;
  }

  /// The leftmost [_pairHead] match at or after [from], exactly as a regex
  /// search, but linear (EA-22l): the name ends [k] are visited in order;
  /// the first that a separator unit can follow (directly or after index
  /// groups) gives the leftmost start, which is the earliest start of the
  /// name run within 64 code points before [k]. A later end can only give a
  /// later start.
  static Match? nextPairHead(String s, int from) {
    // A unicode search that starts inside a surrogate pair starts at the pair.
    if (from > 0 &&
        from < s.length &&
        (s.codeUnitAt(from) & 0xFC00) == 0xDC00 &&
        (s.codeUnitAt(from - 1) & 0xFC00) == 0xD800) {
      from--;
    }
    if (from >= s.length) return null;
    final h = _scanOf(s);
    // Start units of the current name run's last 64 code points.
    final window = List<int>.filled(64, 0);
    var count = 0;
    var q = from;
    while (q < s.length) {
      final w = _nameAt(s, q);
      if (w == 0) {
        count = 0;
        q += _cpAt(s, q).$2;
        continue;
      }
      window[count % 64] = q;
      count++;
      q += w;
      if (_groupsEnd(h, q) >= 0) {
        final start = count <= 64 ? window[0] : window[count % 64];
        return _pairHeadAt(s, start);
      }
    }
    return null;
  }

  /// Whether the Redactor [_pair] separator could follow a key ending at [e]
  /// (a superset: an optional closing quote, spaces and format characters,
  /// then `:`, `=` or `-` … `>`).
  static bool _pairSepAt(String s, int e) {
    var k = e;
    if (k < s.length && s.codeUnitAt(k) == 0x5C) k++;
    if (k < s.length && (s[k] == '"' || s[k] == "'")) k++;
    while (k < s.length) {
      final cu = s.codeUnitAt(k);
      if (cu == 0x3A || cu == 0x3D) return true;
      if (cu == 0x2D) {
        k++;
        while (k < s.length && boundaryAt(s, k) > 0 && _isCf(s, k)) {
          k += boundaryAt(s, k);
        }
        return k < s.length && s.codeUnitAt(k) == 0x3E;
      }
      if (_spaceOrCf.hasMatch(s[k])) {
        k++;
        continue;
      }
      if (cu >= 0xD800 && cu <= 0xDBFF && boundaryAt(s, k) == 2) {
        k += 2;
        continue;
      }
      return false;
    }
    return false;
  }

  static final _spaceOrCf = RegExp(r'[\s\p{Cf}]', unicode: true);
  static bool _isCf(String s, int i) {
    final cu = s.codeUnitAt(i);
    return !(cu == 0x2F ||
        cu == 0x3D ||
        cu == 0x3A ||
        cu == 0x3E ||
        cu == 0x3B ||
        cu == 0x7C ||
        cu == 0x2B ||
        cu == 0x23 ||
        cu == 0x3F ||
        cu == 0x09);
  }

  static bool _isKeyChar(int cu) =>
      (cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F ||
      cu == 0x2E ||
      cu == 0x2D;

  /// The leftmost [_pair] match at or after [from], exactly as a regex
  /// search, but linear: a key (at most 128 units) must end where a
  /// separator can follow ([_pairSepAt]), so only starts within 131 units
  /// before such a position are tried, each once.
  static final _sepRun = RegExp(r'[\s\p{Cf}=>:\-]*', unicode: true);

  /// EA-22k: true when no [_pair] match can have its key end at [e]: what
  /// follows is a run of only spaces, format characters, `=` and `>` (a `:`
  /// or `-` may only open it) up to the end or to `& , ;`. The lookahead
  /// after the separator then never finds a value, and the regex would
  /// backtrack through every split of the run (quadratic) before failing.
  static bool _pairDeadEnd(String s, int e) {
    if (e < s.length) {
      final c = s.codeUnitAt(e);
      // A quoted key closes with its quote first: not judged here.
      if (c == 0x22 || c == 0x27 || c == 0x5C) return false;
    }
    final j = _sepRun.matchAsPrefix(s, e)!.end;
    for (var i = e + 1; i < j; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x3A || c == 0x2D) return false;
    }
    if (j == s.length) return true;
    final c = s.codeUnitAt(j);
    return c == 0x26 || c == 0x2C || c == 0x3B;
  }

  static Match? nextPair(String s, int from) {
    var tried = from;
    for (var e = from; e <= s.length; e++) {
      if (e > from && !_isKeyChar(s.codeUnitAt(e - 1))) continue;
      if (!_pairSepAt(s, e) || _pairDeadEnd(s, e)) continue;
      for (var q = e - 131 > tried ? e - 131 : tried; q < e; q++) {
        final m = _pairAt2(s, q);
        if (m != null) return m;
      }
      if (e > tried) tried = e;
    }
    return null;
  }

  // EA-22o (D72): [_pair] at [q]. Every start inside one key ran the rest of
  // the rule again on the same separator run (`k`×128 + `:` + U+FEFF…: 70
  // ms). A start at a key character has no opening quote, so `\1` is empty
  // and the match is the longest key (at most 128 units) after which the
  // rest matches; the rest depends only on where the key ends, so it is
  // matched once per end. A start at a quote is left to the regex.
  static String? _restOf;
  static List<Object?> _rests = const [];
  static const _unknown = Object();

  static Match? _pairAt2(String s, int q) {
    if (q >= s.length || !_isKeyChar(s.codeUnitAt(q))) {
      return _pair.matchAsPrefix(s, q);
    }
    if (!identical(_restOf, s)) {
      _restOf = s;
      _rests = List<Object?>.filled(s.length + 1, _unknown);
    }
    var k = q;
    while (k < s.length && k - q < 128 && _isKeyChar(s.codeUnitAt(k))) {
      k++;
    }
    for (; k > q; k--) {
      var r = _rests[k];
      if (identical(r, _unknown)) {
        r = _rests[k] = _pairAfterKey.matchAsPrefix(s, k);
      }
      if (r is Match) return _PairMatch(s, q, k, r);
    }
    return null;
  }

  static String _pairs(String s, _Count c) {
    final sb = StringBuffer();
    var last = 0;
    var from = 0;
    while (from <= s.length) {
      final m = nextPair(s, from);
      if (m == null) break;
      final q = m[1]!;
      final key = m[2]!;
      final sep = m[3]!;
      final pre = m[4] ?? '';
      final q2 = m[5]!;
      // D58 h: a trailing digit run is not part of the name.
      if (!_sensitiveTextKey.hasMatch(
        key.replaceFirst(_asciiTrailingDigits, ''),
      )) {
        from = m.end == m.start ? m.start + 1 : m.end;
        continue;
      }
      final valueStart = m.end;
      var end = m.end;
      // A value that starts with a marker is that marker, unless value text
      // is glued to it (`Authorization: [REDACTED]%20abc`).
      final mk = s.startsWith(redacted, end)
          ? redacted
          : s.startsWith(':redacted', end)
          ? ':redacted'
          : null;
      if (q2.isEmpty && mk != null) {
        final a = end + mk.length;
        if (a >= s.length ||
            !_valueChar.hasMatch(s[a]) ||
            boundaryAt(s, a) > 0) {
          from = a;
          continue;
        }
      }
      // D60: an unquoted value stops before the next sensitive pair inside
      // it, after a boundary run; that pair is then redacted on its own.
      var (e, cutHere) = _scanValue(s, end, q2, true);
      end = e;
      // D62 a: a value that is, or ends in, an auth scheme word takes the
      // token after it too, chaining while the token taken ends in one.
      if (q2.isEmpty) {
        var f = valueStart;
        while (!cutHere &&
            end > f &&
            _schemeEnd.hasMatch(
              s.substring(end - 16 > f ? end - 16 : f, end),
            )) {
          final sp = _inlineSpaces.matchAsPrefix(s, end);
          if (sp == null) break;
          final (e2, c2) = _scanValue(s, sp.end, '', false);
          if (e2 == sp.end) break;
          f = sp.end;
          end = e2;
          cutHere = c2;
        }
      }
      // D62 a, fail closed: an unquoted value that is itself a sensitive key
      // before a spaced mark takes that mark and the next value too.
      if (q2.isEmpty &&
          !cutHere &&
          end > valueStart &&
          _sensitiveTextKey.hasMatch(s.substring(valueStart, end))) {
        final nv = _nextValue.matchAsPrefix(s, end);
        if (nv != null) end = nv.end;
      }
      // Nothing before the next pair: no marker for an empty value.
      if (end == valueStart && q2.isEmpty) {
        from = valueStart;
        continue;
      }
      // D60, fail closed: a value that ends in a mark right before a quote
      // takes that quoted string too (not a quoted key, and not a quote
      // right after a mark, which opens the next value).
      if (q2.isEmpty && _pairEndMark.hasMatch(s.substring(valueStart, end))) {
        final qm = _quoteNear.matchAsPrefix(
          s.substring(end, end + 64 > s.length ? s.length : end + 64),
        );
        if (qm != null) {
          final shut = s.indexOf('${qm[1]}${qm[2]}', end + qm[0]!.length);
          final close = shut + qm[1]!.length + 1;
          if (shut > 0 &&
              !_openerBefore.hasMatch(
                s.substring(shut - 32 < 0 ? 0 : shut - 32, shut),
              ) &&
              !_tailIsKey(s.substring(end, close), _ahead(s, close, 32))) {
            end = close;
          }
        }
      }
      // Already redacted (`token=[REDACTED]`, `password==[REDACTED]`): left
      // as is and not counted again (D51, D53).
      final value = s.substring(valueStart, end);
      if (_markerOnlyValue.hasMatch(value)) {
        from = end;
        continue;
      }
      final close = q2.isNotEmpty && s.startsWith(q2, end) ? q2 : '';
      sb
        ..write(s.substring(last, m.start))
        ..write(q)
        ..write(key)
        ..write(q)
        ..write(sep)
        ..write(pre)
        ..write(q2)
        ..write(redacted)
        ..write(close);
      last = end + close.length;
      from = last;
      c.n++;
    }
    if (last == 0) return s;
    sb.write(s.substring(last));
    return sb.toString();
  }

  /// The end of a pair value from [end]: value characters (up to the closing
  /// [q2] when quoted), stopping (D60) at a boundary run before a sensitive
  /// pair. At the very start of a value ([first]) a run of only `: = >`
  /// belongs to the separator (`access_token::x`, D62 a).
  static (int, bool) _scanValue(String s, int end, String q2, bool first) {
    final start = end;
    while (end < s.length &&
        _valueChar.hasMatch(s[end]) &&
        !(q2.length > 1 && s.startsWith(q2, end))) {
      if (q2.isNotEmpty || boundaryAt(s, end) == 0) {
        end++;
        continue;
      }
      var j = end;
      for (int w; j < s.length && (w = boundaryAt(s, j)) > 0;) {
        j += w;
      }
      if (_pairAt(s, j) &&
          !(first &&
              end == start &&
              _markRunOnly.hasMatch(s.substring(end, j)))) {
        return (end, true);
      }
      end = j;
    }
    return (end, false);
  }

  static final _markRunOnly = RegExp(r'^[:=>]+$');
  static final _nextValue = RegExp(
    r'''[\s\p{Cf}]{1,16}(?:-\p{Cf}*>|[:=](?:\p{Cf}*[=>])*)[\s\p{Cf}]{0,16}(?:(?:[^\w\s\p{Cf}"'\\,;&]{1,3}|[^\w\s\p{Cf}"'\\,;&]{0,2}[rubfRUBF])?(?:"[^"\n]{0,256}"|'[^'\n]{0,256}')|[^\s"'&,;}]{1,256})''',
    unicode: true,
  );

  static String _ahead(String s, int at, int n) => at >= s.length
      ? ''
      : s.substring(at, at + n > s.length ? s.length : at + n);

  /// D60: characters allowed between a value and the next pair's name.
  static final _pairAtRe = RegExp(
    r'''(["']?)([A-Za-z0-9_.-]{1,128})\1[\s\p{Cf}]{0,16}(?:->|[:=])''',
    unicode: true,
  );
  static final _pairEndMark = RegExp(r'[:=>]\p{Cf}*$', unicode: true);
  static final _quoteNear = RegExp(
    r'''[\s\p{Cf}]*(\\?)(["'])''',
    unicode: true,
  );
  static final _keyAfter = RegExp(r'^[\s\p{Cf}]*(?:->|[:=])', unicode: true);
  static final _quoteEdges = RegExp(
    r'''^[\s\p{Cf}]*\\?["']|\\?["']$''',
    unicode: true,
  );

  /// A sensitive name and `:`, `=` or `->` start exactly at [i].
  /// D62 a: the sensitive word must start the name or a word in it
  /// (`token`, `x_token`, `user.password`, `accessToken`).
  static bool _pairAt(String s, int i) {
    final m = _pairAtRe.matchAsPrefix(s, i);
    if (m == null) return false;
    final name = m[2]!.replaceFirst(_asciiTrailingDigits, '');
    return _sensitiveWordStart.hasMatch(name) || _sensitiveCamel.hasMatch(name);
  }

  static final _sensitiveWordStart = RegExp(
    r'(?:^|[_.-])(?:password|passwd|secret|token|api[_-]?key|authorization|cookie|session[_-]?id|private[_-]?key|credential)',
    caseSensitive: false,
  );
  static final _sensitiveCamel = RegExp(
    r'[a-z0-9](?:Password|Passwd|Secret|Token|Api[_-]?Key|Authorization|Cookie|Session[_-]?Id|Private[_-]?Key|Credential)',
  );

  /// D60: where a token must end because a sensitive pair starts inside it,
  /// after a run of `/ = : > ;` or format characters; else -1.
  static int _pairBoundary(String v) {
    for (var i = 0; i < v.length; i++) {
      if (boundaryAt(v, i) == 0) continue;
      var j = i;
      for (int w; j < v.length && (w = boundaryAt(v, j)) > 0;) {
        j += w;
      }
      if (_pairAt(v, j)) return i;
      i = j - 1;
    }
    return -1;
  }

  /// A quoted tail is the key of the next pair only when a separator follows
  /// it and its text is a sensitive name (`… "Authorization": "v"`).
  static bool _tailIsKey(String quoted, String after) {
    final inner = quoted.replaceAll(_quoteEdges, '');
    return _keyAfter.hasMatch(after) &&
        _sensitiveTextKey.hasMatch(
          inner.replaceFirst(_asciiTrailingDigits, ''),
        );
  }

  static bool _hides(String t) =>
      hasCardNumber(t) ||
      _phoneSpans(t).isNotEmpty ||
      redactSecretPairs(t, redacted) != t ||
      t.split(_spaces).any((tok) => tok.split(redacted).any(isSecretToken));

  static (String, int) _scrub(String value, bool passwordTokens) {
    final c = _Count();
    var out = value;
    if (_need(out.contains('%')) && _percent.hasMatch(out)) {
      // Up to two decodings (D49 b); a third only for a pair (D58 c':
      // `%25253D`). The deeper one shows the most, so it is preferred.
      final once = percentDecode(out);
      final twice = percentDecode(once);
      final thrice = percentDecode(twice);
      if (thrice != twice && redactSecretPairs(thrice, redacted) != thrice) {
        out = thrice;
      } else if (twice != once && _hides(twice)) {
        out = twice;
      } else if (_hides(once)) {
        out = once;
      }
    }
    final cards = _need(_maybeDigit(out))
        ? cardSpans(out)
        : const <(int, int)>[];
    if (cards.isNotEmpty) {
      out = _replaceSpans(out, cards, redacted);
      c.n += cards.length;
    }
    out = _redactSecretPairs(out, redacted, c);
    final phones = _phoneSpans(out);
    if (phones.isNotEmpty) {
      out = _replaceSpans(out, phones, redacted);
      c.n += phones.length;
    }
    // The backend Redactor's `text`: cards first (D57), then its rules and
    // pairs.
    if (_need(_hasAsciiDigit(out))) {
      out = out.replaceAllMapped(_spacedCard, (m) {
        final d = m[0]!.replaceAll(RegExp('[^0-9]'), '');
        if (d.length >= 13 && d.length <= 19 && luhn(d)) {
          c.n++;
          return redacted;
        }
        return m[0]!;
      });
    }
    // D62 a: the token-shaped scheme rule first, as at HEAD, so a scheme
    // word a later rule would take as part of a value never hides its token.
    out = _countIf(
      _hasWordCi(out, _authSchemeNeed, _schemeWords),
      _authScheme,
      out,
      c,
      (m) {
        final v = m[2]!;
        final tail = m[3];
        final b = _pairBoundary(v);
        final t = b >= 0 ? v.substring(0, b) : v;
        final keep =
            b >= 0 ||
                (tail != null && _tailIsKey(tail, _ahead(m.input, m.end, 32)))
            ? tail ?? ''
            : '';
        return tokenShaped(t)
            ? '${m[1]} $redacted${b >= 0 ? v.substring(b) : ''}$keep'
            : m[0]!;
      },
    );
    // EA-22o (D72, D73 F-1/F-2): matched by [_replaceAuth], linear.
    out = _countAuth(_hasWordCi(out, _authContextNeed, _contextWords), out, c, (
      m,
    ) {
      final head = m[1]!;
      final scheme = m[2];
      final declined =
          (!_headSeparator.hasMatch(head) &&
              !_schemeWordAny.hasMatch(scheme ?? '')) ||
          (scheme == null && _markerAhead.hasMatch(m.input.substring(m.end)));
      if (declined) return m[0]!;
      // D60: the token stops before a sensitive pair inside it
      // (`Bearer x/token="v"`); that pair is redacted later.
      final tok = m[3]!;
      final tail = m[4];
      final b = _pairBoundary(tok);
      if (b == 0) return m[0]!;
      final keep =
          b > 0 ||
              (tail != null && _tailIsKey(tail, _ahead(m.input, m.end, 32)))
          ? tail ?? ''
          : '';
      return '$head${scheme != null ? '$scheme ' : ''}$redacted'
          '${b > 0 ? tok.substring(b) : ''}$keep';
    });
    out = _countIf(out.contains(_jwtLead), _jwt, out, c, (_) => redacted);
    out = _countIf(
      _knownKeyParts.any(out.contains),
      _knownKeys,
      out,
      c,
      (_) => redacted,
    );
    out = _countIf(
      out.contains('://'),
      _urlUserinfo,
      out,
      c,
      (m) => '${m[1]}$redacted@',
    );
    if (_need(out.contains(':') || out.contains('=') || out.contains('>'))) {
      out = _pairs(out, c);
    }
    out = _replaceByRun(out, _email, _emailRun, out.contains('@'), c);
    out = _replaceByRun(
      out,
      _namedSecret,
      _namedSecretRun,
      _hasWordCi(out, _namedSecretNeed, _namedWords),
      c,
    );
    out = _countIf(
      _hasWordCi(out, _codePairNeed, _codeWords),
      _codePair,
      out,
      c,
      (m) => '${m[1]}${m[2]}$redacted',
    );
    // A token shorter than 5 units is never a secret (isSecretToken).
    if (passwordTokens && _need(_hasLongToken(out))) {
      // Each part of a token between markers is judged on its own (D53 c):
      // `hunter2-Pa55word!/#/password="[REDACTED]"`.
      out = out.replaceAllMapped(_token, (m) {
        final parts = m[0]!.split(redacted);
        for (var i = 0; i < parts.length; i++) {
          final part = parts[i];
          if (part.isEmpty || !isSecretToken(part)) continue;
          c.n++;
          // The quote that closes a quoted marker stays, escaped or not:
          // `"[REDACTED]"…`, `\"[REDACTED]\"…`.
          final q = _closingQuote.matchAsPrefix(part);
          parts[i] = i > 0 && q != null ? '${q[0]}$redacted' : redacted;
        }
        return parts.join(redacted);
      });
    }
    // Adjacent markers are one: `[REDACTED][REDACTED]` would read as a new
    // value next time (D53 c).
    return (
      _need(out.contains('$redacted$redacted'))
          ? out.replaceAll(_markerRun, redacted)
          : out,
      c.n,
    );
  }

  static final _markerRun = RegExp(r'(?:\[REDACTED\]){2,}');
  static final _closingQuote = RegExp(r'''\\?["']''');

  /// The backend's `scrubText`: one scrub, then [cutWhole] at [max]; a cut
  /// can leave a fragment that is a match by itself (`otp-48291`), so a
  /// value that reached the cut is scrubbed again until stable (D53 c).
  /// D62 f: a free-text value (property value, label, URL property) longer
  /// than this many UTF-16 units is replaced whole by `[REDACTED]` before any
  /// rule runs (counted once). Keys are cut to this length before their
  /// scrub (and to 200 after it).
  static const maxTextUnits = 1024;

  /// [s] cut to at most [max] UTF-16 units without splitting a surrogate
  /// pair.
  static String cutUnits(String s, int max) {
    if (s.length <= max) return s;
    final hi = s.codeUnitAt(max - 1);
    return s.substring(0, hi >= 0xD800 && hi <= 0xDBFF ? max - 1 : max);
  }

  static (String, int) _scrubText(String value, int max, bool passwordTokens) {
    if (value.length > maxTextUnits) return (redacted, 1);
    var n = 0;
    var cut = false;
    String once(String v) {
      final (out, k) = _scrub(v, passwordTokens);
      n += k;
      cut = out.length > max;
      return cutWhole(out, max);
    }

    // A cut can leave a fragment that is a match by itself: scrub again
    // until stable. Without a cut one pass is already stable (D62 f″).
    var out = once(value);
    for (var i = 0; i < 3 && cut && out.length >= max - redacted.length; i++) {
      final next = once(out);
      if (next == out) break;
      out = next;
    }
    return (out, n);
  }

  /// Free text (property values, labels): cards in any spelling (also
  /// percent-encoded), phones, the backend Redactor's rules, emails,
  /// secret-named tokens, named codes and password-like tokens become
  /// `[REDACTED]`; then cut to [max] UTF-16 units (D49 c: never before),
  /// never splitting a marker (D53 c).
  static String scrubText(String value, [int max = 256]) =>
      _scrubText(value, max, true).$1;

  // --------------------------------------------------------- labels (D56 d)

  static final _markerThenText = RegExp(
    r'''(?:\[REDACTED\]|:redacted)[^\S\n]*[^\s"'\])}]''',
  );

  /// The stored element label (D56 d, D57; backend `safeLabel`): null when
  /// the scrubber would change it (counted) or when it already holds a
  /// marker followed by more text (not counted); otherwise cut at 40 UTF-16
  /// units without splitting a pair or a marker.
  static String? safeLabel(String label) => _safeLabel(label, null);

  static String? _safeLabel(String label, _Count? c) {
    if (label.length > maxTextUnits) {
      c?.n++;
      return redacted;
    }
    if (looksSensitive(label)) {
      c?.n++;
      return null;
    }
    if (_markerThenText.hasMatch(label)) return null;
    return cutWhole(label, 40);
  }

  /// Adjacent `[REDACTED]` markers are one.
  static String mergeMarkers(String text) =>
      text.replaceAll(_markerRun, redacted);

  /// True when [scrubText] would change the value (event and outcome names
  /// are refused, as the backend does).
  static bool looksSensitive(String value) =>
      _scrubText(value, 100000, true).$2 > 0;

  // ----------------------------------------------------------------- ids

  static final _idPatterns = [
    RegExp(
      r'^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$',
      caseSensitive: false,
    ),
    RegExp(r'^\p{Nd}+$', unicode: true), // numbers in any script (D50)
    RegExp(r'^(?=.*[0-9])[0-9a-f]{8,}$', caseSensitive: false),
    RegExp(_emailWhole),
    RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}'),
  ];
  static final _opaqueChars = RegExp(r'^[A-Za-z0-9_-]+$');
  static final _word = RegExp(r'^[A-Za-z]+$');
  static final _shortNumber = RegExp(r'^[0-9]{1,4}$');

  /// Opaque tokens: 16+ chars of [A-Za-z0-9_-], 3+ digits, a letter, not
  /// made of words and short numbers.
  static bool _isOpaqueToken(String seg) {
    if (seg.length < 16 || !_opaqueChars.hasMatch(seg)) return false;
    if (RegExp('[0-9]').allMatches(seg).length < 3 ||
        !_asciiLetter.hasMatch(seg)) {
      return false;
    }
    return !seg
        .split(RegExp('[-_]'))
        .every((p) => _word.hasMatch(p) || _shortNumber.hasMatch(p));
  }

  static bool isIdLike(String seg) =>
      _idPatterns.any((r) => r.hasMatch(seg)) || _isOpaqueToken(seg);

  // ---------------------------------------------------------- screen keys

  static final _scheme = RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false);
  static final _uuidOrHex = RegExp(
    r'^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$|^(?=.*[0-9])(?=.*[a-f])[0-9a-f]{8,}$',
    caseSensitive: false,
  );

  static bool isUrlShaped(String raw) =>
      _scheme.hasMatch(raw) ||
      raw.startsWith('/') ||
      raw.startsWith('#/') ||
      raw.startsWith('#!/');

  /// The path of a URL-shaped route; `native` and `path` never read the
  /// fragment, `hash` does, none infers `#/`.
  static String _routeOf(String raw, String? mode) {
    var path = raw;
    var frag = '';
    final scheme = _scheme.firstMatch(raw);
    if (scheme != null) {
      // scheme://authority/path?query#fragment: the authority is not part
      // of the route.
      final rest = raw.substring(scheme.end);
      final cut = rest.indexOf(RegExp('[/?#]'));
      path = cut < 0 ? '' : rest.substring(cut);
      if (path.startsWith('?') || path.startsWith('#')) path = '/$path';
      if (path.isEmpty) path = '/';
    }
    final hashAt = path.indexOf('#');
    if (hashAt >= 0) {
      frag = path.substring(hashAt + 1);
      path = path.substring(0, hashAt);
    }
    final q = path.indexOf('?');
    if (q >= 0) path = path.substring(0, q);
    final hashRoute =
        mode == 'hash' ||
        (mode == null && (frag.startsWith('/') || frag.startsWith('!/')));
    if (hashRoute && frag.isNotEmpty) {
      var r = frag.startsWith('!') ? frag.substring(1) : frag;
      // A further `#` is an in-route anchor and goes like the query (D56 c).
      final fq = r.indexOf(_queryOrAnchor);
      if (fq >= 0) r = r.substring(0, fq);
      return r.startsWith('/') ? r : '/$r';
    }
    return path;
  }

  static String _normalizeSegment(String raw, _Count? c, bool urlShaped) {
    final seg = _redactSecretPairs(
      collapseSpaces(
        nfc(_percentDecode(raw, urlShaped ? _keepUrlSyntax : _keepSlash)),
      ),
      ':redacted',
      c,
      _PairMode.segment,
    );
    if (seg.isEmpty) return seg;
    // A UUID or hex id is an id even when its digit groups pass the card
    // check.
    if (_uuidOrHex.hasMatch(seg)) return ':id';
    final twice = collapseSpaces(percentDecode(seg));
    if (isSecretSegment(seg) || (twice != seg && isSecretSegment(twice))) {
      c?.n++;
      return ':redacted';
    }
    if (seg.startsWith(':')) return seg;
    if (isIdLike(seg)) return ':id';
    if (looksSensitive(seg)) {
      c?.n++;
      return ':redacted';
    }
    return seg;
  }

  static final _multiSlash = RegExp('/{2,}');

  /// The canonical screen key (backend `normalizeScreenKey`): URL-shaped
  /// routes keep their path only; plain names keep `#` and `?` as text.
  /// Each `/` segment is percent-decoded, NFC, whitespace-collapsed (never
  /// `-`), case-preserved; secrets → `:redacted`, ids → `:id`. Repeated
  /// and trailing slashes go; empty → `/`; ≤ 200 code points.
  static String normalizeScreenKey(String raw, [String? routeMode]) =>
      _screenKey(raw, routeMode, null);

  static String _screenKey(String raw, String? routeMode, _Count? c) =>
      _fixedPoint(
        cutUnits(raw, maxTextUnits),
        (k) => _screenKeyOnce(k, routeMode, c),
      );

  /// D53 c: normalizing a normalized key changes nothing. One pass can leave
  /// something the next pass rewrites (a cut that ends on a number), so
  /// passes repeat until the key stops changing (at most 4).
  static String _fixedPoint(String raw, String Function(String) once) {
    var key = once(raw);
    for (var i = 0; i < 3; i++) {
      final next = once(key);
      if (next == key) break;
      key = next;
    }
    return key;
  }

  static final _queryOrAnchor = RegExp('[?#]');
  // EA-22n (R-F3): edges are trimmed by a two-ended scan; `\s+$` searched
  // from every unit of an interior run was quadratic.
  static final _leadingHash = RegExp('^#');
  static final _leadingScheme = RegExp(
    r'^([a-z][a-z0-9+.-]*):',
    caseSensitive: false,
  );

  static final _slashRun = RegExp('/{5,}');

  static String _screenKeyOnce(String raw, String? routeMode, _Count? c) {
    var s = _trim(nfc(raw), isRegExpSpace);
    final urlShaped = isUrlShaped(s);
    if (urlShaped) s = _routeOf(s, routeMode);
    // D62 c: a run of 5+ slashes acts exactly like 4, so it is shortened
    // first and an empty segment costs nothing.
    s = s.replaceAll(_slashRun, '////');
    final raw0 = s.split('/');
    // A card spread over segments (`4111/1111/1111/1111`) redacts every
    // segment it touches.
    final decoded = [
      for (final p in raw0) collapseSpaces(nfc(percentDecodeTwice(p))),
    ];
    final joined = decoded.join('/');
    final cardSegs = <int>{};
    // D62 c: spans come in order, so one walk over the segment offsets
    // serves them all.
    final spans = cardSpans(joined);
    for (
      var i = 0, at = 0, k = 0;
      i < decoded.length && k < spans.length;
      at += decoded[i].length + 1, i++
    ) {
      while (k < spans.length && spans[k].$2 <= at) {
        k++;
      }
      for (
        var j = k;
        j < spans.length && spans[j].$1 < at + decoded[i].length;
        j++
      ) {
        if (spans[j].$2 > at) {
          cardSegs.add(i);
          break;
        }
      }
    }
    c?.n += cardSegs.length;
    final parts = [
      for (var i = 0; i < raw0.length; i++)
        cardSegs.contains(i)
            ? ':redacted'
            : _normalizeSegment(raw0[i], c, urlShaped),
    ];
    // `password:/x` (D58 b): a segment that ends in a secret name and its
    // separator run makes the next non-empty segment the value.
    // D62 c: the next non-empty segment of each one, computed once from the
    // right (a segment never becomes empty).
    final nextOf = List<int>.filled(parts.length, -1);
    for (
      var i = parts.length - 2,
          n = parts[parts.length - 1].isNotEmpty ? parts.length - 1 : -1;
      i >= 0;
      i--
    ) {
      nextOf[i] = n;
      if (parts[i].isNotEmpty) n = i;
    }
    for (var i = 0; i < parts.length; i++) {
      final next = nextOf[i];
      if (next < 0 || parts[i].isEmpty || parts[next] == ':redacted') {
        continue;
      }
      final probe = '${parts[i]}/v';
      if (_redactSecretPairs(probe, ':redacted', null, _PairMode.element) ==
          probe) {
        continue;
      }
      c?.n++;
      parts[next] = ':redacted';
    }
    s = parts.join('/');
    s = s.replaceAll(_multiSlash, '/');
    if (s.length > 1 && s.endsWith('/')) s = s.substring(0, s.length - 1);
    if (s.isEmpty) s = '/';
    // A plain name that decoding made URL-shaped (`%23/x` → `#/x`,
    // `https%3A//x`) keeps that character encoded, so the next pass reads it
    // as a plain name again (D56 c).
    if (!urlShaped && isUrlShaped(s)) {
      s = s
          .replaceFirst(_leadingHash, '%23')
          .replaceFirstMapped(_leadingScheme, (m) => '${m[1]}%3A');
    }
    return _cutKey(s, true);
  }

  /// Cuts at [max] UTF-16 code units (Dart's `String.length`, as the
  /// backend counts) without splitting a surrogate pair (EA-10h).
  static String cutUtf16(String value, [int max = maxScreenKey]) {
    if (value.length <= max) return value;
    var end = max;
    final last = value.codeUnitAt(end - 1);
    if (last >= 0xD800 && last <= 0xDBFF) end -= 1;
    return value.substring(0, end);
  }

  /// EA-22n (R-F3): a unit of Dart RegExp `\s` (the JavaScript set: the
  /// `Zs` spaces, tab, the line terminators and U+FEFF). A test checks it
  /// against `RegExp(r'\s')` for every UTF-16 unit.
  static bool isRegExpSpace(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0D) ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;

  /// The edge units of element keys: `[\s\u180e\u200b]`.
  static bool _isEdgeSpace(int c) =>
      c == 0x180E || c == 0x200B || isRegExpSpace(c);

  /// [s] without the units [edge] accepts at either end (the same result as
  /// `replaceAll(RegExp('^[…]+|[…]+\$'), '')`, in one scan from each end).
  static String _trim(String s, bool Function(int) edge, {bool start = true}) {
    var a = 0;
    var b = s.length;
    if (start) {
      while (a < b && edge(s.codeUnitAt(a))) {
        a++;
      }
    }
    while (b > a && edge(s.codeUnitAt(b - 1))) {
      b--;
    }
    return a == 0 && b == s.length ? s : s.substring(a, b);
  }

  /// EA-22n: the trims, for the test that they equal the regexes they
  /// replaced.
  static String trimScreenEdges(String s) => _trim(s, isRegExpSpace);
  static String trimElementEdges(String s) => _trim(s, _isEdgeSpace);
  static String trimElementEnd(String s) =>
      _trim(s, _isEdgeSpace, start: false);
  static const _cutMarkers = [':redacted', redacted, ':id'];

  /// Cuts at [max] UTF-16 units without splitting a surrogate pair or a
  /// marker: a `:redacted`, `[REDACTED]` or `:id` the cut would split goes
  /// whole (D53 c), so a cut never leaves `:redact` or `[REDAC`.
  static String cutWhole(String text, int max) {
    if (text.length <= max) return text;
    var end = cutUtf16(text, max).length;
    for (final m in _cutMarkers) {
      for (
        var i = text.indexOf(m);
        i >= 0 && i < end;
        i = text.indexOf(m, i + 1)
      ) {
        if (i + m.length > end) end = i;
      }
    }
    return text.substring(0, end);
  }

  /// The last step of both key normalizers (EA-10h): cut at 200 UTF-16
  /// units, then drop the trailing spaces (and, for screen keys, a trailing
  /// `/`) the cut may expose, so normalizing a stored key again gives the
  /// same key.
  static String _cutKey(String key, bool screen) {
    if (key.length <= maxScreenKey) return key;
    var out = cutWhole(key, maxScreenKey);
    for (;;) {
      final next = _trim(out, _isEdgeSpace, start: false);
      final trimmed = screen && next.length > 1 && next.endsWith('/')
          ? next.substring(0, next.length - 1)
          : next;
      if (trimmed == out) break;
      out = trimmed;
    }
    return out.isEmpty && screen ? '/' : out;
  }

  /// The web SDK's structural fallback key (`button:1a2b3c4d`,
  /// `a[link]:0f3e9b21`): kept whole when it has no card (EA-10h). D53 b:
  /// only an allow-listed HTML/SVG tag, optionally `[role]`; semantic
  /// prefixes, digit-bearing or hyphenated tags never qualify. Flutter's own
  /// fallback `type:ElevatedButton#qwertyui` passes the token rules.
  static final _webStructuralKey = RegExp(
    r'^(?:a|abbr|area|article|aside|audio|b|button|canvas|caption|circle|dd|details|dialog|div|dl|dt|em|figure|footer|form|g|h[1-6]|header|i|img|input|label|li|main|nav|ol|option|p|path|picture|rect|section|select|small|span|strong|summary|svg|td|textarea|th|tr|ul|use|video)(?:\[[a-z]{1,20}\])?:[0-9a-f]{8}$',
  );

  static bool isStructuralFallbackKey(String key) =>
      _webStructuralKey.hasMatch(key) && !hasCardNumber(key);

  static final _keyToken = RegExp(r'[A-Za-z0-9@._%+-]{4,}');
  static final _gluedId = RegExp(
    r'^([A-Za-z]+[-_])([0-9a-f]{6,}|[0-9]{3,})$',
    caseSensitive: false,
  );

  /// Element keys (backend `normalizeElementKey`): cards → `:redacted`
  /// first, then id-like tokens `:id`, secret ones `:redacted`.
  static String normalizeElementKey(String raw) => _elementKey(raw, null);

  static String _elementKey(String raw, _Count? c) =>
      _fixedPoint(cutUnits(raw, maxTextUnits), (k) => _elementKeyOnce(k, c));

  static String _elementKeyOnce(String raw, _Count? c) {
    final trimmed = _trim(raw, _isEdgeSpace);
    if (isStructuralFallbackKey(trimmed)) return trimmed;
    // Trimmed again after decoding (`%20id/pay`) and after the cut (D53 c).
    var key = _trim(nfc(percentDecode(trimmed)), _isEdgeSpace);
    // A card, pair or scheme token hidden behind more encodings is found on
    // the twice- (D49 b) or thrice-decoded key (D58 c'): the deepest decoding
    // that reveals one is used, so `password%25253D"x"` never ends as
    // `:redacted"x"`.
    bool reveals(String t) =>
        hasCardNumber(t) ||
        _redactKeySchemes(
              _redactSecretPairs(t, ':redacted', null, _PairMode.element),
              null,
            ) !=
            t;
    final twice = percentDecode(key);
    final thrice = percentDecode(twice);
    if (thrice != twice && reveals(thrice)) {
      key = thrice;
    } else if (twice != key && reveals(twice)) {
      key = twice;
    }
    final cards = cardSpans(key);
    if (cards.isNotEmpty) {
      key = _replaceSpans(key, cards, ':redacted');
      c?.n += cards.length;
    }
    key = _redactKeySchemes(
      _redactSecretPairs(key, ':redacted', c, _PairMode.element),
      c,
    );
    final out = key.replaceAllMapped(_keyToken, (m) {
      final tok = m[0]!;
      // A secret first (`otp-482913` is a code, not an id, D56 c); then ids
      // glued to a word keep the word.
      if (isSecretSegment(tok)) {
        c?.n++;
        return ':redacted';
      }
      final g = _gluedId.firstMatch(tok);
      if (g != null && (_asciiDigitRe.hasMatch(g[2]!) || g[2]!.length >= 8)) {
        return '${g[1]}:id';
      }
      if (isIdLike(tok)) return ':id';
      if (looksSensitive(tok)) {
        c?.n++;
        return ':redacted';
      }
      return tok;
    });
    return _trim(_cutKey(out, false), _isEdgeSpace);
  }

  /// How many redactions the backend counts for [input] on [surface]
  /// (`elementKey`, `screenKey`, `propertyValue`); an already-redacted value
  /// counts 0 (shared vectors `redactionCounts`).
  static int countRedactions(String surface, String input) {
    final c = _Count();
    switch (surface) {
      case 'elementKey':
        _elementKey(input, c);
      case 'screenKey':
        _screenKey(input, null, c);
      case 'propertyValue':
        return _scrubText(input, 256, true).$2;
      case 'label':
        _safeLabel(input, c);
      default:
        throw ArgumentError.value(surface, 'surface');
    }
    return c.n;
  }

  /// A numeric property value (D49 d): an integer whose decimal string is a
  /// card number (13–19 digits, Luhn) becomes `[REDACTED]`; other numbers
  /// are kept as they are.
  static Object scrubNumber(num value) {
    String digits;
    if (value is int) {
      digits = BigInt.from(value).abs().toString();
    } else {
      final d = value.toDouble();
      if (!d.isFinite || d != d.floorToDouble() || d.abs() >= 1e20) {
        return value;
      }
      digits = BigInt.from(d.abs()).toString();
    }
    return digits.length >= 13 && digits.length <= 19 && luhn(digits)
        ? redacted
        : value;
  }
}

enum _PairMode { text, segment, element }

class _Count {
  int n = 0;
}

/// EA-22l: per-string facts for the linear pair-head matcher. 0 is unknown.
final class _HeadScan {
  _HeadScan(this.s)
    : cfEnd = Int32List(s.length + 1),
      unit = Int8List(s.length + 1),
      groups = Int32List(s.length + 1);
  final String s;
  // End of the `\p{Cf}` run from each position, plus 1.
  final Int32List cfEnd;
  // 1 when `\p{Cf}*` and a separator unit match at the position, 2 when not.
  final Int8List unit;
  // [EaPrivacy._groupsEnd] plus 2.
  final Int32List groups;
}

/// EA-22o: the head of [EaPrivacy._keyAuthorization] (`key`) or
/// [EaPrivacy._authContext] matched by its backtracking order, each answer
/// memoized by position (plus 2; 0 is unknown, 1 is no match).
final class _AuthScan {
  _AuthScan(this.s, this.key)
    : _q1 = Int32List(s.length + 2),
      _w1 = Int32List(s.length + 2),
      _sep = Int32List(s.length + 2),
      _w2 = Int32List(s.length + 2),
      _q2 = Int32List(s.length + 2),
      _end = Int8List(s.length + 2),
      _lf = Int8List(s.length + 2);
  final String s;
  final bool key;
  final Int32List _q1, _w1, _sep, _w2, _q2;
  // 1 when the rest of the rule matches at the position, 2 when not.
  final Int8List _end;
  // 1 when `[^A-Za-z0-9/>]*:redacted` matches at the position, 2 when not.
  final Int8List _lf;
  final _rest = <int, Match>{};

  /// The match whose name starts at [start] and ends at [nameEnd], or null.
  Match? matchAt(int start, int nameEnd) {
    final q = _star(_q1, nameEnd, _isQ1, _starW1);
    if (q < 0) return null;
    if (key) {
      var e = q;
      while (e < s.length) {
        final cu = s.codeUnitAt(e);
        if (cu == 0x2F || cu == 0x3E) break;
        e++;
      }
      return _AuthMatch(s, start, q, e, null, EaPrivacy._keyAuthorization);
    }
    final r = _rest[q]!;
    return _AuthMatch(s, start, q, r.end, r, EaPrivacy._authContext);
  }

  // `["'\\\]]`, `["'\\[]` and the space class (`[^\S\n]` in keys).
  static bool _isQ1(int c) => c == 0x22 || c == 0x27 || c == 0x5C || c == 0x5D;
  static bool _isQ2(int c) => c == 0x22 || c == 0x27 || c == 0x5C || c == 0x5B;
  bool _isSpace(int c) => EaPrivacy.isRegExpSpace(c) && !(key && c == 0x0A);

  /// A greedy `X*` at [pos] followed by [child]: the first of child(f),
  /// child(f - 1), …, child(pos) that matches, where f ends the X run. The
  /// answer at a position is the one at the next position or else the
  /// child's own, so each position of a run is computed once.
  int _star(
    Int32List memo,
    int pos,
    bool Function(int) inClass,
    int Function(int) child,
  ) {
    final known = memo[pos];
    if (known != 0) return known - 2;
    var t = pos;
    while (t < s.length && memo[t] == 0 && inClass(s.codeUnitAt(t))) {
      t++;
    }
    var r = memo[t] != 0 ? memo[t] - 2 : child(t);
    memo[t] = r + 2;
    for (var k = t - 1; k >= pos; k--) {
      if (r < 0) r = child(k);
      memo[k] = r + 2;
    }
    return r;
  }

  int _starW1(int p) => _star(_w1, p, _isSpace, _sepAt);
  int _starW2(int p) => _star(_w2, p, _isSpace, _starQ2);
  int _starQ2(int p) => _star(_q2, p, _isQ2, _restAt);

  /// `(?:[:=,]|=>|->)?` (in keys `[:=,](?!redacted)`) and then W2.
  int _sepAt(int p) {
    final known = _sep[p];
    if (known != 0) return known - 2;
    var r = -1;
    if (p < s.length) {
      final c = s.codeUnitAt(p);
      final next = p + 1 < s.length ? s.codeUnitAt(p + 1) : -1;
      if ((c == 0x3A || c == 0x3D || c == 0x2C) &&
          !(key && EaPrivacy._redactedAhead.matchAsPrefix(s, p + 1) != null)) {
        r = _starW2(p + 1);
      }
      if (r < 0 && (c == 0x3D || c == 0x2D) && next == 0x3E) {
        r = _starW2(p + 2);
      }
    }
    if (r < 0) r = _starW2(p);
    _sep[p] = r + 2;
    return r;
  }

  /// [p] when the rest of the rule matches there, else -1.
  int _restAt(int p) {
    final known = _end[p];
    if (known != 0) return known == 1 ? p : -1;
    bool ok;
    if (key) {
      // `(?![^A-Za-z0-9/>]*:redacted)([^/>]+)`.
      ok =
          p < s.length &&
          s.codeUnitAt(p) != 0x2F &&
          s.codeUnitAt(p) != 0x3E &&
          !_redactedRun(p);
    } else {
      final m = EaPrivacy._authContextAfter.matchAsPrefix(s, p);
      ok = m != null;
      if (m != null) _rest[p] = m;
    }
    _end[p] = ok ? 1 : 2;
    return ok ? p : -1;
  }

  /// Whether `[^A-Za-z0-9/>]*:redacted` matches at [p]: a `:redacted` ends
  /// the class run that holds its colon, so the answers of a run are filled
  /// from its end.
  bool _redactedRun(int p) {
    var t = p;
    bool r;
    while (true) {
      if (t >= s.length) {
        r = false;
        break;
      }
      final known = _lf[t];
      if (known != 0) {
        r = known == 1;
        break;
      }
      if (EaPrivacy._colonRedacted.matchAsPrefix(s, t) != null) {
        r = true;
        _lf[t] = 1;
        break;
      }
      if (EaPrivacy._notKeyWordChar.matchAsPrefix(s, t) == null) {
        r = false;
        _lf[t] = 2;
        break;
      }
      t++;
    }
    // Each unit before [t] is a class unit that starts no `:redacted`.
    for (var k = t - 1; k >= p; k--) {
      _lf[k] = r ? 1 : 2;
    }
    return r;
  }
}

/// EA-22o: a [EaPrivacy._pair] match at an unquoted key found by
/// [EaPrivacy._pairAt2]: group 1 (the quote) is empty, group 2 the key, then
/// the rest's groups.
final class _PairMatch implements Match {
  _PairMatch(this.input, this.start, this._key, this._rest);
  @override
  final String input;
  @override
  final int start;
  final int _key;
  final Match _rest;
  @override
  int get end => _rest.end;
  @override
  Pattern get pattern => EaPrivacy._pair;
  @override
  int get groupCount => 5;
  @override
  String? group(int group) => switch (group) {
    0 => input.substring(start, end),
    1 => '',
    2 => input.substring(start, _key),
    3 || 4 || 5 => _rest[group - 2],
    _ => throw RangeError.range(group, 0, 5),
  };
  @override
  String? operator [](int group) => this.group(group);
  @override
  List<String?> groups(List<int> groupIndices) => [
    for (final g in groupIndices) group(g),
  ];
}

/// EA-22o: a [EaPrivacy._keyAuthorization] or [EaPrivacy._authContext]
/// match found by [_AuthScan]: group 1 is the head, then the rest's groups.
final class _AuthMatch implements Match {
  _AuthMatch(
    this.input,
    this.start,
    this._head,
    this.end,
    this._rest,
    this.pattern,
  );
  @override
  final String input;
  @override
  final int start;
  @override
  final int end;
  final int _head;
  final Match? _rest;
  @override
  final Pattern pattern;

  @override
  int get groupCount => _rest == null ? 2 : 1 + _rest.groupCount;
  @override
  String? group(int group) {
    if (group == 0) return input.substring(start, end);
    if (group == 1) return input.substring(start, _head);
    final r = _rest;
    if (r == null && group == 2) return input.substring(_head, end);
    if (r != null && group >= 2 && group <= groupCount) return r[group - 1];
    throw RangeError.range(group, 0, groupCount);
  }

  @override
  String? operator [](int group) => this.group(group);
  @override
  List<String?> groups(List<int> groupIndices) => [
    for (final g in groupIndices) group(g),
  ];
}

/// EA-22l: a [EaPrivacy._pairHead] match found without the regex: group 1
/// is the name, group 2 the index groups, group 3 the separator run.
final class _HeadMatch implements Match {
  _HeadMatch(
    this.input,
    this.start,
    this._name,
    this._groups,
    this.end,
    this._scan,
  );
  @override
  final String input;
  @override
  final int start;
  @override
  final int end;
  final int _name;
  final int _groups;
  final _HeadScan _scan;

  @override
  Pattern get pattern => EaPrivacy.pairHeadPattern;
  @override
  int get groupCount => 3;
  @override
  String? group(int group) => switch (group) {
    0 => input.substring(start, end),
    1 => input.substring(start, _name),
    2 => input.substring(_name, _groups),
    3 => input.substring(_groups, end),
    _ => throw RangeError.range(group, 0, 3),
  };
  @override
  String? operator [](int group) => this.group(group);
  @override
  List<String?> groups(List<int> groupIndices) => [
    for (final g in groupIndices) group(g),
  ];
}
