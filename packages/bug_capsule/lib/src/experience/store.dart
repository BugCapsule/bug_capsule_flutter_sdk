import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum QueueKind { batch, chunk }

/// Bounds of one persisted queue: whichever is hit first evicts the oldest.
class QueueLimits {
  const QueueLimits(this.maxCount, this.maxBytes, this.maxAgeMs);
  final int maxCount;
  final int maxBytes;
  final int maxAgeMs;
}

/// One queued batch (JSON) or recording chunk (gzip JSON) on disk. Its
/// metadata lives in the file name, so the index rebuilds from a listing.
class QueueRecord {
  QueueRecord._(
    this.file,
    this.kind,
    this.createdMs,
    this.n,
    this.sessionId,
    this.events,
    this.carried,
    this.size,
  );

  final File file;
  final QueueKind kind;
  final int createdMs;
  final int n;
  final String sessionId;

  /// Events in a batch (0 for chunks).
  final int events;

  /// Dropped-event count this batch reports (`dropped`).
  final int carried;
  final int size;

  String get name => file.uri.pathSegments.last;

  Future<Uint8List> read() => file.readAsBytes();

  static final _name = RegExp(
    r'^(\d{14})-(\d{8})-([0-9a-f-]{36})-(\d+)-(\d+)\.(json|gz)$',
  );

  static QueueRecord? parse(File f, QueueKind kind) {
    final m = _name.firstMatch(f.uri.pathSegments.last);
    if (m == null) return null;
    int size;
    try {
      size = f.lengthSync();
    } catch (_) {
      return null;
    }
    return QueueRecord._(
      f,
      kind,
      int.parse(m[1]!),
      int.parse(m[2]!),
      m[3]!,
      int.parse(m[4]!),
      int.parse(m[5]!),
      size,
    );
  }
}

/// What a bound evicted: batches' events and the dropped counts they carried.
class QueueLoss {
  QueueLoss([this.events = 0, this.carried = 0, this.kept = true]);
  int events;
  int carried;
  bool kept;

  /// The record written by `enqueue` (null when it was not kept).
  QueueRecord? record;

  /// Lost events (own + carried) per session id, so each loss is reported
  /// by the session it belongs to.
  final Map<String, int> bySession = {};

  void _add(String sessionId, int n) {
    if (n > 0) bySession.update(sessionId, (v) => v + n, ifAbsent: () => n);
  }
}

/// Serializes async critical sections (one isolate).
class _Mutex {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() fn) {
    final done = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        done.complete(await fn());
      } catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }
}

/// Experience Analytics storage under `<sdk root>/experience/`: two bounded
/// persistent queues (`batches/`, `chunks/`), a small state file (session,
/// anonymous id, counters) and the consent choice. Every write is atomic
/// (temporary file + rename) and serialized; the queue index is kept in
/// memory so listing never touches the disk. Never throws: an unwritable
/// disk loses data, not the app.
class ExperienceStore {
  ExperienceStore._(this.dir, this._now);

  final Directory dir;
  final int Function() _now;
  final _mutex = _Mutex();
  final Map<String, Object?> _state = {};
  final Map<QueueKind, List<QueueRecord>> _index = {
    QueueKind.batch: [],
    QueueKind.chunk: [],
  };
  int _counter = 0;
  bool _stateWriteScheduled = false;

  static Directory dirIn(Directory root) =>
      Directory('${root.path}/experience');

  static Future<ExperienceStore> open(
    Directory root, {
    int Function()? now,
  }) async {
    final s = ExperienceStore._(
      dirIn(root),
      now ?? () => DateTime.now().millisecondsSinceEpoch,
    );
    await s._load();
    return s;
  }

  Directory _queueDir(QueueKind k) =>
      Directory('${dir.path}/${k == QueueKind.batch ? 'batches' : 'chunks'}');
  File get _stateFile => File('${dir.path}/state.json');
  static File consentFileIn(Directory root) =>
      File('${dirIn(root).path}/consent.json');

  Future<void> _load() async {
    try {
      for (final k in QueueKind.values) {
        final d = _queueDir(k);
        await d.create(recursive: true);
        final list = <QueueRecord>[];
        await for (final e in d.list()) {
          if (e is! File) continue;
          if (e.path.endsWith('.tmp')) {
            await _deleteQuietly(e);
            continue;
          }
          final r = QueueRecord.parse(e, k);
          if (r == null) {
            await _deleteQuietly(e);
          } else {
            list.add(r);
          }
        }
        list.sort(_order);
        _index[k] = list;
        for (final r in list) {
          if (r.n >= _counter) _counter = r.n + 1;
        }
      }
      if (await _stateFile.exists()) {
        final j = jsonDecode(await _stateFile.readAsString());
        if (j is Map) _state.addAll(j.cast<String, Object?>());
      }
    } catch (_) {
      // Corrupt state starts fresh; queue files that parsed are kept.
    }
  }

  static int _order(QueueRecord a, QueueRecord b) {
    final c = a.createdMs.compareTo(b.createdMs);
    return c != 0 ? c : a.n.compareTo(b.n);
  }

  // ------------------------------------------------------------- state

  Object? get(String key) => _state[key];

  void put(String key, Object? value) {
    if (value == null) {
      _state.remove(key);
    } else {
      _state[key] = value;
    }
    _scheduleStateWrite();
  }

  void remove(String key) => put(key, null);

  void _scheduleStateWrite() {
    if (_stateWriteScheduled) return;
    _stateWriteScheduled = true;
    unawaited(
      _mutex.run(() async {
        _stateWriteScheduled = false;
        await _writeAtomically(_stateFile, utf8.encode(jsonEncode(_state)));
      }),
    );
  }

  /// Waits for every write queued so far.
  Future<void> settle() => _mutex.run(() async {});

  // ------------------------------------------------------------- queues

  List<QueueRecord> list(QueueKind kind) => List.of(_index[kind]!);

  int bytes(QueueKind kind) => _index[kind]!.fold(0, (sum, r) => sum + r.size);

  /// Persists [body] at the end of [kind], then applies [limits] (oldest
  /// first). [QueueLoss.kept] is false when the new record itself could not
  /// be kept.
  Future<QueueLoss> enqueue(
    QueueKind kind,
    String sessionId,
    List<int> body,
    QueueLimits limits, {
    int events = 0,
    int carried = 0,
  }) => _mutex.run(() async {
    final loss = QueueLoss();
    if (body.length > limits.maxBytes) {
      loss
        ..kept = false
        ..events += events
        ..carried += carried
        .._add(sessionId, events + carried);
      return loss;
    }
    final created = _now();
    final n = _counter++;
    final ext = kind == QueueKind.batch ? 'json' : 'gz';
    final file = File(
      '${_queueDir(kind).path}/${created.toString().padLeft(14, '0')}-'
      '${(n % 100000000).toString().padLeft(8, '0')}-$sessionId-$events-$carried.$ext',
    );
    try {
      await _queueDir(kind).create(recursive: true);
      await _writeAtomically(file, body);
    } catch (_) {
      loss
        ..kept = false
        ..events += events
        ..carried += carried
        .._add(sessionId, events + carried);
      return loss;
    }
    final rec = QueueRecord.parse(file, kind);
    if (rec == null) {
      loss
        ..kept = false
        ..events += events
        ..carried += carried
        .._add(sessionId, events + carried);
      return loss;
    }
    _index[kind]!.add(rec);
    final lost = await _bound(kind, limits, keep: rec);
    loss.events += lost.events;
    loss.carried += lost.carried;
    lost.bySession.forEach(loss._add);
    if (!_index[kind]!.contains(rec)) {
      loss.kept = false;
    } else {
      loss.record = rec;
    }
    return loss;
  });

  Future<QueueLoss> _bound(
    QueueKind kind,
    QueueLimits limits, {
    QueueRecord? keep,
  }) async {
    final loss = QueueLoss();
    final list = _index[kind]!;
    final cutoff = _now() - limits.maxAgeMs;
    var total = list.fold<int>(0, (s, r) => s + r.size);
    while (list.isNotEmpty) {
      final oldest = list.first;
      final tooOld = oldest.createdMs < cutoff;
      final tooMany = list.length > limits.maxCount;
      final tooBig = total > limits.maxBytes;
      if (!tooOld && !tooMany && !tooBig) break;
      if (identical(oldest, keep) && !tooOld && list.length == 1) break;
      list.removeAt(0);
      total -= oldest.size;
      loss.events += oldest.events;
      loss.carried += oldest.carried;
      loss._add(oldest.sessionId, oldest.events + oldest.carried);
      await _deleteQuietly(oldest.file);
    }
    return loss;
  }

  /// Applies [limits] now (age, mostly).
  Future<QueueLoss> expire(QueueKind kind, QueueLimits limits) =>
      _mutex.run(() => _bound(kind, limits));

  Future<void> delete(QueueRecord rec) => _mutex.run(() async {
    _index[rec.kind]!.remove(rec);
    await _deleteQuietly(rec.file);
  });

  /// Deletes queued records: of [kind], or of both queues when null.
  Future<void> purge([QueueKind? kind]) => _mutex.run(() async {
    for (final k in kind == null ? QueueKind.values : [kind]) {
      final list = _index[k]!;
      final gone = List.of(list);
      list.clear();
      for (final r in gone) {
        await _deleteQuietly(r.file);
      }
      // Anything not indexed (a write racing the purge) goes too.
      try {
        await for (final e in _queueDir(k).list()) {
          if (e is File) await _deleteQuietly(e);
        }
      } catch (_) {}
    }
  });

  /// Deletes both queues and the state (session, anonymous id, counters).
  /// The consent choice is a separate file and stays.
  Future<void> clear() async {
    await purge();
    await _mutex.run(() async {
      _state.clear();
      await _deleteQuietly(_stateFile);
    });
  }

  /// Recording consent withdrawn before `start()`: queued chunks go.
  static Future<void> clearChunks(Directory root) async {
    try {
      final q = Directory('${dirIn(root).path}/chunks');
      if (!await q.exists()) return;
      await for (final e in q.list()) {
        if (e is File) await _deleteQuietly(e);
      }
    } catch (_) {}
  }

  /// `BugCapsule.clearLocalData` / `setCollectionEnabled(false)` before (or
  /// without) a running engine: queues and state go, consent stays.
  static Future<void> clearCollected(Directory root) async {
    final d = dirIn(root);
    for (final name in const ['batches', 'chunks']) {
      try {
        final q = Directory('${d.path}/$name');
        if (!await q.exists()) continue;
        await for (final e in q.list()) {
          if (e is File) await _deleteQuietly(e);
        }
      } catch (_) {}
    }
    await _deleteQuietly(File('${d.path}/state.json'));
  }

  // ------------------------------------------------------------ consent

  /// `{analytics, recording}`; null fields were never answered.
  static Future<({bool? analytics, bool? recording})> readConsent(
    Directory root,
  ) async {
    try {
      final f = consentFileIn(root);
      if (!await f.exists()) return (analytics: null, recording: null);
      final j = jsonDecode(await f.readAsString());
      if (j is! Map) return (analytics: null, recording: null);
      final a = j['analytics'];
      final r = j['recording'];
      return (analytics: a is bool ? a : null, recording: r is bool ? r : null);
    } catch (_) {
      return (analytics: null, recording: null);
    }
  }

  static Future<bool> writeConsent(
    Directory root, {
    required bool? analytics,
    required bool? recording,
  }) async {
    try {
      await _writeAtomically(
        consentFileIn(root),
        utf8.encode(
          jsonEncode({'analytics': ?analytics, 'recording': ?recording}),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------ helpers

  static Future<void> _writeAtomically(File file, List<int> bytes) async {
    await file.parent.create(recursive: true);
    final tmp = File(
      '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(file.path);
  }

  static Future<void> _deleteQuietly(File f) async {
    try {
      await f.delete();
    } catch (_) {}
  }
}
