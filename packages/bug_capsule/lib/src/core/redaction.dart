import 'dart:convert';

import '../experience/privacy.dart' show EaPrivacy;

/// On-device redaction applied before anything is recorded.
///
/// Three layers, all best effort (the capsule spec's "Redaction" section
/// lists what they do not catch):
/// * **by name**: JSON keys, header names, query/fragment parameter names
///   and tracked-text ids that look sensitive;
/// * **by shape**: [scrubText] finds credentials inside free text (bearer
///   tokens, JWTs, `key=value` / `key: value` / `"key": "value"` pairs with a
///   sensitive key, well-known API key prefixes, card numbers);
/// * **by app rules**: [extraKeys] and [patterns] from the app's config.
class Redactor {
  Redactor({
    Iterable<String> extraKeys = const [],
    Iterable<String> extraHeaders = const [],
    Iterable<RegExp> patterns = const [],
  }) : extraKeys = List.unmodifiable(extraKeys),
       extraHeaders = List.unmodifiable(extraHeaders),
       _extraKeys = {for (final k in extraKeys) _normalize(k)},
       _headers = {
         ..._defaultHeaders,
         for (final h in extraHeaders) h.toLowerCase(),
       },
       _patterns = List.unmodifiable(patterns);

  static const placeholder = '[REDACTED]';

  static const _defaultHeaders = {
    'authorization',
    'cookie',
    'set-cookie',
    'proxy-authorization',
    'x-api-key',
    'x-auth-token',
  };

  /// Matched exactly: short names that would cause false positives as
  /// substrings (`pin` in `shipping`).
  static const _exactKeys = {
    'pin',
    'pan',
    'otp',
    'ssn',
    'cvv',
    'cvc',
    'passcode',
    'iban',
  };

  /// Matched as substrings: `fcmToken`, `user_password`, `clientSecret`.
  static const _substringKeys = {
    'password',
    'passwd',
    'token',
    'secret',
    'apikey',
    'authorization',
    'cookie',
    'cardnumber',
    'creditcard',
    'privatekey',
    'sessionid',
  };

  /// Only sensitive as URL query/fragment parameters (OAuth codes, presigned
  /// URL signatures); as JSON keys these names are too common to redact.
  static const _exactQueryKeys = {
    'code',
    'sig',
    'key',
    'auth',
    'sid',
    'session',
  };
  static const _substringQueryKeys = {'signature', 'credential'};

  /// Keys the app added (config and remote config), as given.
  final List<String> extraKeys;

  /// Headers the app added, as given.
  final List<String> extraHeaders;

  final Set<String> _extraKeys;
  final Set<String> _headers;
  final List<RegExp> _patterns;

  static final _normalizeChars = RegExp(r'[_\-\s.]');
  static String _normalize(String key) =>
      key.toLowerCase().replaceAll(_normalizeChars, '');

  /// A redactor with this one's rules plus [keys], [headers] and [patterns].
  Redactor extend({
    Iterable<String> keys = const [],
    Iterable<String> headers = const [],
    Iterable<RegExp> patterns = const [],
  }) => Redactor(
    extraKeys: {...extraKeys, ...keys},
    extraHeaders: {...extraHeaders, ...headers},
    patterns: [..._patterns, ...patterns],
  );

  bool isSensitiveKey(String key) {
    final n = _normalize(key);
    if (_exactKeys.contains(n) || _extraKeys.contains(n)) return true;
    for (final s in _substringKeys) {
      if (n.contains(s)) return true;
    }
    return false;
  }

  /// Like [isSensitiveKey], plus names that are only secret inside URLs.
  bool isSensitiveQueryKey(String key) {
    if (isSensitiveKey(key)) return true;
    final n = _normalize(key);
    if (_exactQueryKeys.contains(n)) return true;
    for (final s in _substringQueryKeys) {
      if (n.contains(s)) return true;
    }
    return false;
  }

  bool isSensitiveHeader(String name) =>
      _headers.contains(name.toLowerCase()) || isSensitiveKey(name);

  // ------------------------------------------------------------------ JSON

  /// Deep copy of a JSON-like value: values under sensitive keys are
  /// replaced, strings are [scrubText]-ed, and strings holding a JSON object
  /// or array are redacted recursively (re-encoded only if that changed
  /// them). Nesting beyond [_maxDepth] is replaced, not walked.
  Object? redactJson(Object? value) => _redact(value, 0).$1;

  static const _maxDepth = 64;
  static const _maxEmbeddedJson = 64 * 1024;

  (Object?, bool) _redact(Object? value, int depth) {
    if (depth > _maxDepth) return (placeholder, true);
    if (value is String) return _redactString(value, depth);
    if (value is Map) {
      var changed = false;
      final out = <String, Object?>{};
      for (final entry in value.entries) {
        final key = '${entry.key}';
        if (entry.value != null && isSensitiveKey(key)) {
          out[key] = placeholder;
          changed = true;
        } else {
          final (v, c) = _redact(entry.value, depth + 1);
          out[key] = v;
          changed |= c;
        }
      }
      return (out, changed);
    }
    if (value is List) {
      var changed = false;
      final out = <Object?>[];
      for (final item in value) {
        final (v, c) = _redact(item, depth + 1);
        out.add(v);
        changed |= c;
      }
      return (out, changed);
    }
    return (value, false);
  }

  (Object?, bool) _redactString(String value, int depth) {
    final trimmed = value.trimLeft();
    if (trimmed.length >= 2 &&
        value.length <= _maxEmbeddedJson &&
        (trimmed.startsWith('{') || trimmed.startsWith('['))) {
      Object? decoded;
      try {
        decoded = jsonDecode(value);
      } on FormatException {
        decoded = null;
      }
      if (decoded is Map || decoded is List) {
        final (redacted, changed) = _redact(decoded, depth + 1);
        return changed ? (jsonEncode(redacted), true) : (value, false);
      }
    }
    final scrubbed = scrubText(value);
    return (scrubbed, !identical(scrubbed, value));
  }

  // ------------------------------------------------------------ free text

  static final _authScheme = RegExp(
    r'\b(Bearer|Basic|Token|Digest)\s+[A-Za-z0-9\-._~+/]{6,}=*',
    caseSensitive: false,
  );
  static final _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*',
  );
  static final _knownKeys = RegExp(
    r'\b(?:(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}'
    r'|AKIA[0-9A-Z]{16}'
    r'|gh[pousr]_[A-Za-z0-9]{20,}'
    r'|xox[abprs]-[A-Za-z0-9-]{10,}'
    r'|AIza[0-9A-Za-z_-]{30,}'
    // Every BugCapsule credential: project bci_/bcs_, SDK bct_ and
    // bcsdk.v<n>., agent bca_, console bcw_/bcp_/bcv_, patch delivery bcpd_.
    // Trust anchors (bcek./bcpk.) are public keys and stay readable.
    r'|bc(?:[isawpvt]|pd)_[A-Za-z0-9_-]{20,}'
    r'|bcsdk\.v[0-9]+\.[A-Za-z0-9_-]{20,})',
  );
  static final _quotedPair = RegExp(
    r'''(["'])([^"'\\]{1,100})\1(\s*[:=]\s*)(["'])((?:[^"'\\]|\\.)*)\4''',
  );
  // The lookbehinds anchor each match at the start of a key, so a long run of
  // key characters is scanned once instead of once per position (linear on
  // 256 KB bodies rather than seconds on the UI isolate).
  static final _equalsPair = RegExp(
    r'''(?<![A-Za-z0-9_\-.\[\]])([A-Za-z0-9_\-.\[\]]{1,100})=([^&\s"'#;,)<>]+)''',
  );
  static final _colonPair = RegExp(
    r'''(?<![A-Za-z0-9_\-.])([A-Za-z0-9_\-.]{2,100})(\s*:\s*)([^,\s}{\]\[]+)''',
  );

  /// Card-number shaped: 13-19 digits (optionally grouped) starting with a
  /// card network prefix; confirmed with a Luhn check.
  static final _digits = RegExp(r'\b[2-6]\d(?:[ -]?\d){11,17}\b');

  /// Removes credentials from free text. Returns [text] itself (the same
  /// instance) when nothing matched.
  String scrubText(String text) {
    if (text.length < 5) return text;
    var out = text;
    out = out.replaceAllMapped(_authScheme, (m) => '${m[1]} $placeholder');
    out = out.replaceAll(_jwt, placeholder);
    out = out.replaceAll(_knownKeys, placeholder);
    out = out.replaceAllMapped(_quotedPair, (m) {
      if (!isSensitiveQueryKey(m[2]!) || m[5] == placeholder) return m[0]!;
      return '${m[1]}${m[2]}${m[1]}${m[3]}${m[4]}$placeholder${m[4]}';
    });
    out = out.replaceAllMapped(_equalsPair, (m) {
      if (!isSensitiveQueryKey(m[1]!) || m[2] == placeholder) return m[0]!;
      return '${m[1]}=$placeholder';
    });
    out = out.replaceAllMapped(_colonPair, (m) {
      final value = m[3]!;
      // `https://...` is a URL scheme, not a key.
      if (value.startsWith('//') ||
          !isSensitiveKey(m[1]!) ||
          value.contains(placeholder)) {
        return m[0]!;
      }
      return '${m[1]}${m[2]}$placeholder';
    });
    out = out.replaceAllMapped(
      _digits,
      (m) => _luhn(m[0]!) ? placeholder : m[0]!,
    );
    for (final p in _patterns) {
      out = out.replaceAll(p, placeholder);
    }
    return out == text ? text : out;
  }

  static bool _luhn(String candidate) {
    final digits = candidate.replaceAll(RegExp(r'[ -]'), '');
    if (digits.length < 13 || digits.length > 19) return false;
    var sum = 0;
    var alt = false;
    for (var i = digits.length - 1; i >= 0; i--) {
      var d = digits.codeUnitAt(i) - 48;
      if (alt) {
        d *= 2;
        if (d > 9) d -= 9;
      }
      sum += d;
      alt = !alt;
    }
    return sum % 10 == 0;
  }

  // ----------------------- Experience values after the shared rules (D57 e)

  /// Experience Analytics labels and property values, which the shared
  /// Experience rules (the backend's canonical form) already scrubbed.
  ///
  /// Every device rule and every app rule ([extraKeys], [patterns]) still
  /// runs, except the built-in auth-scheme rule, which the shared D53 (e)
  /// rule replaces (`Token balance` stays a plain phrase; an app pattern
  /// such as `Token [a-z]+` still applies). A scheme word and its token are
  /// one pair value (`favcolor=Token abcdefghij`).
  ///
  /// A pair the shared rules already redacted is left alone: its value is
  /// only markers, or starts with one (`password=‏"[REDACTED]"`,
  /// `password==[REDACTED]`). Any other sensitive pair is redacted through
  /// the end of its value (D58 f): a closed quote (`"…"`, `'…'`, `\"…\"`)
  /// with its quotes, otherwise the token up to whitespace or `, ; & ) ] }`
  /// after spaces and format characters (`\p{Cf}`), so a marker is never
  /// followed by the value it hides. Adjacent markers merge and the step
  /// repeats until stable (at most 4 passes). [scrubText] and capsule
  /// redaction are unchanged.
  ///
  /// Internal to the SDK; not part of the supported API.
  String scrubTextAfterShared(String text) {
    var out = text;
    for (var i = 0; i < 4; i++) {
      final next = _scrubAfterSharedOnce(out);
      if (next == out) break;
      out = next;
    }
    return out == text ? text : out;
  }

  static final _markerRun = RegExp(r'(?:\[REDACTED\]){2,}');
  static final _markerOnly = RegExp(
    r'^[^\p{L}\p{N}]*(?:(?:\[REDACTED\]|:redacted)[^\p{L}\p{N}]*)+$',
    unicode: true,
  );
  static final _markerFirst = RegExp(
    r'''^[\s\\"'\p{Cf}]*(?:\[REDACTED\]|:redacted)''',
    unicode: true,
  );

  /// True when the shared rules already redacted this pair value: it is only
  /// markers, or it starts with one (the shared rule's own output, which the
  /// backend stores as is).
  static bool _sharedRedacted(String value) =>
      _markerOnly.hasMatch(value) || _markerFirst.hasMatch(value);

  // Spaces and format characters may surround the `=` (`nickname = "x"`).
  // EA-22n (D70 b): one class per unit (`\s` and `\p{Cf}` share U+FEFF).
  static final _equalsHead = RegExp(
    r'(?<![A-Za-z0-9_\-.\[\]])([A-Za-z0-9_\-.\[\]]{1,100})(?:(?!\n)[\s\p{Cf}])*[=\uFF1D]',
    unicode: true,
  );
  static final _colonHead = RegExp(
    r'(?<![A-Za-z0-9_\-.])([A-Za-z0-9_\-.]{2,100})(\s*:\s*)',
  );
  // D62 b′: `name->value` (the shared rules' arrow mark) for app keys too.
  static final _arrowHead = RegExp(
    r'(?<![A-Za-z0-9_\-.])([A-Za-z0-9_\-.]{1,100})(?:(?!\n)[\s\p{Cf}])*-\p{Cf}*>',
    unicode: true,
  );
  // The rest of a separator run (`==`, `=>`, `:=`): never the value.
  static final _sepRest = RegExp('(?:[=\uFF1D>]|:(?!redacted))*');
  static final _valueLead = RegExp(r'(?:(?!\n)[\s\p{Cf}])*', unicode: true);
  static final _tokenChar = RegExp(r'\p{Cf}|[^\s,;&)\]}]', unicode: true);
  static final _schemeSpace = RegExp(r'[ \t]+');

  /// The `[start, end)` of the value after a pair separator ending at [at]
  /// (D58 f): spaces and format characters before it stay outside it.
  (int, int) _valueSpan(String s, int at, RegExp sepRest) {
    var p = sepRest.matchAsPrefix(s, at)!.end;
    p = _valueLead.matchAsPrefix(s, p)!.end;
    final start = p;
    // D62 b′: punctuation or a string prefix before the opening quote
    // (`favcolor=@"x"`, `favcolor=("x")`): the prefix and the quotes stay,
    // the quoted text is the value.
    final pre = _devQuotePrefix.matchAsPrefix(s, p);
    var open = pre?.end ?? p;
    if (open + 1 < s.length &&
        s[open] == r'\' &&
        (s[open + 1] == '"' || s[open + 1] == "'")) {
      open++;
    }
    final q = open < s.length ? s[open] : '';
    if (q == '"' || q == "'") {
      final close = s.indexOf(q, open + 1);
      if (close > 0) {
        if (pre == null) return (start, close + 1);
        final esc = close > open + 1 && s[close - 1] == r'\' ? 1 : 0;
        return (open + 1, close - esc);
      }
    }
    var (end, cut) = _tokenEnd(s, start);
    // D62 a: a token that is, or ends in, a scheme word takes the next
    // token too, while the token taken ends in one.
    var from = start;
    while (!cut && end > from && _schemeEnd.hasMatch(s.substring(from, end))) {
      final sp = _schemeSpace.matchAsPrefix(s, end);
      if (sp == null) break;
      final (e2, c2) = _tokenEnd(s, sp.end);
      if (e2 == sp.end) break;
      from = sp.end;
      end = e2;
      cut = c2;
    }
    // Fail closed (D60): a token that ends in a mark right before a closed
    // quote takes the quoted string too.
    if (!cut && _endsInMark.hasMatch(s.substring(start, end))) {
      final qm = _quoteAfter.matchAsPrefix(s, end);
      if (qm != null) {
        final close = s.indexOf('${qm[1]}${qm[2]}', qm.end);
        if (close > 0) end = close + qm[1]!.length + 1;
      }
    }
    return (start, end);
  }

  static final _devQuotePrefix = RegExp(
    r'''(?:[^\w\s"'\\,;&]{1,3}|[^\w\s"'\\,;&]{0,2}[rubfRUBF])(?=\\?["'])''',
    unicode: true,
  );
  static final _schemeEnd = RegExp(
    r'(?:^|[^A-Za-z0-9])(?:bearer|basic|token|digest|apikey|negotiate|ntlm|dpop|hawk)$',
    caseSensitive: false,
  );
  static final _endsInMark = RegExp(r'[:=>：＝]\p{Cf}*$', unicode: true);
  static final _quoteAfter = RegExp(
    r'''(?:(?!\n)[\s\p{Cf}])*(\\?)(["'])''',
    unicode: true,
  );

  /// The end of the unquoted value token at [start], and whether it was cut
  /// (D60, D62 h): it never runs past a run of `/ = : > ; | + # ?`, tab or
  /// format characters (by code point) that a secret pair follows
  /// (`x/token="v"` → `x`), shared or device.
  (int, bool) _tokenEnd(String s, int start) {
    var end = start;
    while (end < s.length) {
      if (s.startsWith(placeholder, end)) {
        end += placeholder.length;
        continue;
      }
      if (!_tokenChar.hasMatch(s[end])) break;
      if (EaPrivacy.boundaryAt(s, end) == 0) {
        end++;
        continue;
      }
      var j = end;
      for (
        int w;
        j < s.length &&
            (w = EaPrivacy.boundaryAt(s, j)) > 0 &&
            _tokenChar.hasMatch(s[j]);
      ) {
        j += w;
      }
      if (_pairStartsAt(s, j)) return (end, true);
      end = j;
    }
    return (end, false);
  }

  bool _pairStartsAt(String s, int i) {
    if (EaPrivacy.secretPairAt(s, i)) return true;
    final e = _equalsHead.matchAsPrefix(s, i);
    if (e != null && isSensitiveQueryKey(e[1]!)) return true;
    final a = _arrowHead.matchAsPrefix(s, i);
    if (a != null && isSensitiveQueryKey(a[1]!)) return true;
    final c = _colonHead.matchAsPrefix(s, i);
    return c != null && isSensitiveKey(c[1]!);
  }

  /// One device pair rule over [s]: [head] finds a name and its separator,
  /// [_valueSpan] the whole value.
  String _devicePairs(
    String s,
    RegExp head,
    RegExp sepRest,
    bool Function(Match) sensitive,
  ) {
    final sb = StringBuffer();
    var last = 0;
    var from = 0;
    while (from <= s.length) {
      final m = head.allMatches(s, from).firstOrNull;
      if (m == null) break;
      from = m.end > m.start ? m.end : m.start + 1;
      if (!sensitive(m)) continue;
      final (start, end) = _valueSpan(s, m.end, sepRest);
      if (end <= start || _sharedRedacted(s.substring(start, end))) continue;
      sb
        ..write(s.substring(last, start))
        ..write(placeholder);
      last = from = end;
    }
    if (last == 0) return s;
    sb.write(s.substring(last));
    return sb.toString();
  }

  /// EA-22m (D68 a): the fewest UTF-16 units a value any device rule changes
  /// has (`pin:1`); a test checks it is the rules' own minimum.
  static const _minTextUnits = 5;

  /// EA-22n (QA EA-35 R-F1): the JWT precheck is the rule's own literal lead
  /// (`eyJ`), so the two cannot drift apart.
  static final _jwtLead = EaPrivacy.literalLead(_jwt.pattern);

  String _scrubAfterSharedOnce(String text) {
    if (!_need(text.length >= _minTextUnits)) return text;
    var out = text;
    // EA-22k: each rule runs only when a part every match of it contains is
    // present (same result; a regex scan costs far more than `contains`).
    if (_need(out.contains(_jwtLead))) out = out.replaceAll(_jwt, placeholder);
    if (_need(_knownKeyParts.any(out.contains))) {
      out = out.replaceAll(_knownKeys, placeholder);
    }
    if (_need(out.contains('"') || out.contains("'"))) {
      out = out.replaceAllMapped(_quotedPair, (m) {
        if (!isSensitiveQueryKey(m[2]!) || _sharedRedacted(m[5]!)) {
          return m[0]!;
        }
        return '${m[1]}${m[2]}${m[1]}${m[3]}${m[4]}$placeholder${m[4]}';
      });
    }
    if (_need(out.contains('=') || out.contains('\uFF1D'))) {
      out = _devicePairs(
        out,
        _equalsHead,
        _sepRest,
        (m) => isSensitiveQueryKey(m[1]!),
      );
    }
    if (_need(out.contains('>'))) {
      out = _devicePairs(
        out,
        _arrowHead,
        _sepRest,
        (m) => isSensitiveQueryKey(m[1]!),
      );
    }
    if (_need(out.contains(':'))) {
      final s = out;
      out = _devicePairs(
        s,
        _colonHead,
        _sepRest,
        // `https://...` is a URL scheme, not a key.
        (m) => !s.startsWith('//', m.end) && isSensitiveKey(m[1]!),
      );
    }
    if (_need(_hasAsciiDigit(out))) {
      out = out.replaceAllMapped(
        _digits,
        (m) => _luhn(m[0]!) ? placeholder : m[0]!,
      );
    }
    for (final p in _patterns) {
      out = out.replaceAll(p, placeholder);
    }
    return _need(out.contains('$placeholder$placeholder'))
        ? out.replaceAll(_markerRun, placeholder)
        : out;
  }

  // EA-22l (D68 a): every precheck passes while
  // [EaPrivacy.debugNoPrechecks] is set (tests compare both outputs).
  static bool _need(bool b) => b || EaPrivacy.debugNoPrechecks;

  // One part of every alternative of [_knownKeys] (test-checked).
  static const _knownKeyParts = [
    'sk_',
    'pk_',
    'rk_',
    'AKIA',
    'gh',
    'xox',
    'AIza',
    'bc',
  ];

  static bool _hasAsciiDigit(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c >= 0x30 && c <= 0x39) return true;
    }
    return false;
  }

  // ------------------------------------------------------ headers and URLs

  /// Lowercases names, joins multi-value headers, redacts sensitive ones and
  /// scrubs the values of the rest (e.g. a `location` URL with a token).
  Map<String, String> redactHeaders(Map<String, Object?> headers) => {
    for (final entry in headers.entries)
      entry.key.toLowerCase(): isSensitiveHeader(entry.key)
          ? placeholder
          : scrubText(
              entry.value is List
                  ? (entry.value as List).join(', ')
                  : '${entry.value}',
            ),
  };

  /// Redacts user info (`user:pass@`), sensitive query parameters and
  /// sensitive `key=value` pairs in the fragment (OAuth implicit flow).
  /// The path is kept: secrets in path segments need an app rule.
  Uri redactUri(Uri uri) {
    try {
      return _redactUri(uri);
    } on Object {
      // Malformed escapes (`%FF`, `%zz`) make the query unreadable: drop
      // query and fragment rather than throw into the app's request.
      return Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? uri.port : null,
        path: uri.path,
      );
    }
  }

  Uri _redactUri(Uri uri) {
    var result = uri;
    // Brackets are not allowed in user info.
    if (uri.userInfo.isNotEmpty) result = result.replace(userInfo: 'REDACTED');
    if (uri.hasQuery) {
      var changed = false;
      final params = <String, List<String>>{};
      uri.queryParametersAll.forEach((key, values) {
        if (isSensitiveQueryKey(key)) {
          changed = true;
          params[key] = [placeholder];
        } else {
          final scrubbed = [for (final v in values) scrubText(v)];
          for (var i = 0; i < values.length; i++) {
            if (!identical(scrubbed[i], values[i])) changed = true;
          }
          params[key] = scrubbed;
        }
      });
      if (changed) result = result.replace(queryParameters: params);
    }
    if (uri.hasFragment && uri.fragment.contains('=')) {
      final scrubbed = uri.fragment.replaceAllMapped(_equalsPair, (m) {
        return isSensitiveQueryKey(m[1]!) ? '${m[1]}=$placeholder' : m[0]!;
      });
      if (scrubbed != uri.fragment) result = result.replace(fragment: scrubbed);
    }
    return result;
  }

  /// [redactUri] for a string; falls back to [scrubText] when it does not
  /// parse as a URI.
  String redactUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return scrubText(url);
    final redacted = redactUri(uri);
    return identical(redacted, uri) ? url : redacted.toString();
  }

  /// Redacts free text bound to a named field (tracked text inputs): the
  /// whole value when the id looks sensitive or [sensitive] is set,
  /// otherwise credentials found inside it.
  String redactText(String fieldId, String value, {bool sensitive = false}) =>
      sensitive || isSensitiveKey(fieldId) ? placeholder : scrubText(value);
}

/// EA-22l–n (D68 a): the device redactor's prechecks, for the tests that
/// each matches the rule it guards. Test-only: `core.dart` does not export
/// it, so it is not public API (QA EA-35 R-F2).
abstract final class RedactorPrechecks {
  /// The known-key rule and its precheck parts.
  static RegExp get knownKeysPattern => Redactor._knownKeys;
  static List<String> get knownKeyParts => Redactor._knownKeyParts;

  /// The fewest UTF-16 units a value any device rule changes has (`pin:1`).
  static const minTextUnits = Redactor._minTextUnits;

  /// The digit precheck of the card rule.
  static bool digitPrecheck(String s) => Redactor._hasAsciiDigit(s);

  /// The patterns rewritten to one class per unit (D70 b), with whether the
  /// code searches with each (otherwise it matches only at a position).
  static List<(RegExp, bool)> get unitClassPatterns => [
    (Redactor._markerFirst, true),
    (Redactor._equalsHead, true),
    (Redactor._arrowHead, true),
    (Redactor._valueLead, false),
    (Redactor._quoteAfter, false),
  ];

  /// The JWT rule and its precheck lead.
  static RegExp get jwtPattern => Redactor._jwt;
  static String get jwtLead => Redactor._jwtLead;
}
