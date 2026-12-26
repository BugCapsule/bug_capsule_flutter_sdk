import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../runtime/config.dart';

/// The outcome of one Experience Analytics upload.
sealed class EaSendResult {
  const EaSendResult();

  /// Classifies an HTTP answer (backend `experience-ingest.ts`).
  static EaSendResult classify(
    int status,
    Map<String, Object?>? json,
    Duration? retryAfter,
  ) {
    // Any 2xx (a proxy may answer 202/204 without a body).
    if (status >= 200 && status < 300) return EaOk(json ?? const {});
    final code = json?['code'] is String ? json!['code'] as String : null;
    final reason = json?['reason'] is String ? json!['reason'] as String : null;
    // Cross-SDK status table (D41), most specific first.
    // 403 capture_disabled (kill switch, project off): stop and delete.
    if (status == 403) return EaDisabled(reason ?? code);
    if (status == 404) return const EaUnsupported();
    // 507 recording quota: the session's recording ends (not retried).
    if (status == 507) return const EaRejected('quota_exceeded');
    // 401: the credential may rotate, so keep the queue and retry with
    // backoff. 409 session_unknown: a chunk ahead of its session's first
    // batch.
    if (status == 401 ||
        status == 408 ||
        status == 429 ||
        status >= 500 ||
        (status == 409 && reason == 'session_unknown')) {
      return EaRetry(
        'HTTP $status',
        // A chunk ahead of its session's first batch: wait for the batch
        // (30 s unless the server says otherwise, as the other SDKs).
        retryAfter: status == 409
            ? (retryAfter ?? const Duration(seconds: 30))
            : retryAfter,
      );
    }
    // 400/413/422, 409 chunk_conflict and other 4xx: this payload is final.
    return EaRejected(reason ?? code ?? 'HTTP $status');
  }
}

class EaOk extends EaSendResult {
  const EaOk(this.json);
  final Map<String, Object?> json;
}

class EaRetry extends EaSendResult {
  const EaRetry(this.message, {this.retryAfter});
  final String message;
  final Duration? retryAfter;
}

/// Final refusal of this payload only (must not be retried).
class EaRejected extends EaSendResult {
  const EaRejected(this.code);
  final String code;
}

/// 403: Experience Analytics is off for this project (kill switch).
class EaDisabled extends EaSendResult {
  const EaDisabled(this.reason);
  final String? reason;
}

/// 404: this backend has no Experience Analytics.
class EaUnsupported extends EaSendResult {
  const EaUnsupported();
}

/// Sends batches (`POST /v1/experience/batch`) and recording chunks
/// (`POST /v1/experience/recording`). Tests substitute a fake.
abstract interface class ExperienceTransport {
  /// [json] is the batch JSON (gzip is applied over 1 KiB).
  Future<EaSendResult> sendBatch(List<int> json);

  /// [gzipped] is a gzip-compressed chunk document.
  Future<EaSendResult> sendChunk(List<int> gzipped);
}

/// Over `dart:io` with the project's ingest credential, like the SDK's
/// other traffic (never through the app's HTTP client, so it is neither
/// captured nor replayed). No cookies, no device identifiers in headers.
class HttpExperienceTransport implements ExperienceTransport {
  HttpExperienceTransport(this.backend);

  final BugCapsuleBackendConfig backend;
  static const _timeout = Duration(seconds: 20);

  Uri _uri(String path) =>
      Uri.parse('${backend.url.replaceAll(RegExp(r'/+$'), '')}$path');

  @override
  Future<EaSendResult> sendBatch(List<int> json) => json.length > 1024
      ? _post('/v1/experience/batch', gzip.encode(json), gzipped: true)
      : _post('/v1/experience/batch', json, gzipped: false);

  @override
  Future<EaSendResult> sendChunk(List<int> gzipped) =>
      _post('/v1/experience/recording', gzipped, gzipped: true);

  Future<EaSendResult> _post(
    String path,
    List<int> body, {
    required bool gzipped,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final timeout = _timeout + Duration(seconds: body.length ~/ (16 * 1024));
    try {
      final req = await client.postUrl(_uri(path)).timeout(_timeout);
      req.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer ${backend.ingestKey}')
        ..contentType = ContentType.json
        ..contentLength = body.length;
      if (gzipped) req.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.add(body);
      final res = await req.close().timeout(timeout);
      final text = await utf8.decodeStream(res).timeout(_timeout);
      Map<String, Object?>? json;
      try {
        final v = jsonDecode(text.length > 256 * 1024 ? '' : text);
        if (v is Map) json = v.cast<String, Object?>();
      } catch (_) {}
      final raw = res.headers.value(HttpHeaders.retryAfterHeader);
      final seconds = raw == null ? null : int.tryParse(raw.trim());
      return EaSendResult.classify(
        res.statusCode,
        json,
        seconds == null ? null : Duration(seconds: seconds.clamp(0, 86400)),
      );
    } catch (e) {
      return EaRetry(e.runtimeType.toString());
    } finally {
      client.close(force: true);
    }
  }
}
