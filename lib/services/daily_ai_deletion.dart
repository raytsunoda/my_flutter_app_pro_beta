part of 'ai_history_store.dart';

enum DailyDeletionStatus { unchanged, committed, unknown }

enum DailyDeletionCancellation { none, available, cleanupPending, cancelled }

enum LinkedAiDeletionStatus {
  notStarted,
  pending,
  committed,
  committedPendingCleanup,
  unknown,
}

/// Only dailyCommitted + committed constitutes a fully completed deletion.
/// A confirmed AI deletion can still need backup/journal cleanup.
final class DailyAiDeletionResult {
  const DailyAiDeletionResult(
    this.daily,
    this.ai, {
    this.dates = const {},
    this.dailyBackupPending = false,
    this.cancellation = DailyDeletionCancellation.none,
  });

  final DailyDeletionStatus daily;
  final LinkedAiDeletionStatus ai;
  final Set<String> dates;
  final bool dailyBackupPending;
  final DailyDeletionCancellation cancellation;

  bool get canRetryAi =>
      daily == DailyDeletionStatus.committed &&
      (ai == LinkedAiDeletionStatus.pending ||
          ai == LinkedAiDeletionStatus.committedPendingCleanup);
}

final class DailyWriteResult {
  const DailyWriteResult(this.committed, {this.backupPending = false});
  final bool committed;
  final bool backupPending;
}

final class DailyRecordVersion {
  DailyRecordVersion._(this._owner, this._revision, List<int> bytes)
    : bytes = List.unmodifiable(bytes),
      _identity = _fingerprint(bytes);
  final _HistoryCoordinator _owner;
  final int _revision;
  final List<int> bytes;
  final _FileFingerprint _identity;
}

final class DailyRestorePoint {
  DailyRestorePoint._(this._store, this.name, this.modified, List<int> bytes)
    : bytes = List.unmodifiable(bytes);
  final AiHistoryStore _store;
  final String name;
  final DateTime modified;
  final List<int> bytes;
}

enum DailyRestoreStatus {
  reconfirm,
  unavailable,
  preservationFailed,
  replacementFailed,
  replacementUnknown,
  committed,
  committedBackupPending,
}

extension DailyRestoreOutcome on DailyRestoreStatus {
  bool get committed =>
      this == DailyRestoreStatus.committed ||
      this == DailyRestoreStatus.committedBackupPending;
}

final class DailyRestoreRequest {
  const DailyRestoreRequest._(
    this.point,
    this._owner,
    this._revision,
    this._original,
  );

  final DailyRestorePoint point;
  final _HistoryCoordinator _owner;
  final int _revision;
  final _FileFingerprint? _original;
}

final class DailyDeletionPlan {
  const DailyDeletionPlan._(
    this._owner,
    this._revision,
    this._original,
    this.dates,
  );

  final _HistoryCoordinator _owner;
  final int _revision;
  final _FileFingerprint _original;
  final Set<String> dates;
}

typedef _FileFingerprint = ({int length, String sha256});

_FileFingerprint _fingerprint(List<int> bytes) => (
  length: bytes.length,
  sha256: sha256.convert(bytes).toString(),
);

enum _DeletionPhase {
  prepared,
  installing,
  dailyCommitted,
  aiCommitted,
  complete,
  cancelled,
}

final class _DeleteIntent {
  const _DeleteIntent(
    this.id,
    this.managementId,
    this.phase,
    this.dates,
    this.before,
    this.after,
  );

  final String id;
  final String managementId;
  final _DeletionPhase phase;
  final Set<String> dates;
  final _FileFingerprint before;
  final _FileFingerprint after;

  _DeleteIntent at(_DeletionPhase phase) =>
      _DeleteIntent(id, managementId, phase, dates, before, after);

  bool get terminal =>
      phase == _DeletionPhase.complete || phase == _DeletionPhase.cancelled;

  Set<AiHistoryKey> get keys => {
    for (final date in dates)
      for (final type in ['daily', 'weekly', 'monthly'])
        (date: date, type: type),
  };

  List<int> encode() {
    final payload = jsonEncode({
      'version': 1,
      'id': id,
      'managementId': managementId,
      'phase': phase.name,
      'dates': dates.toList(),
      'before': {'length': before.length, 'sha256': before.sha256},
      'after': {'length': after.length, 'sha256': after.sha256},
    });
    return utf8.encode(
      jsonEncode({
        'payload': payload,
        'sha256': sha256.convert(utf8.encode(payload)).toString(),
      }),
    );
  }

  static _DeleteIntent decode(List<int> bytes) {
    final envelope = _decodeState(bytes);
    final payload = envelope['payload'];
    if (payload is! String ||
        sha256.convert(utf8.encode(payload)).toString() != envelope['sha256']) {
      throw const FormatException('Invalid deletion intent checksum');
    }
    final json = _decodeState(utf8.encode(payload));
    final id = _requireId(json['id']);
    final phase = _DeletionPhase.values.where(
      (phase) => phase.name == json['phase'],
    );
    final dates = json['dates'];
    if (json['version'] is! int ||
        json['version'] != 1 ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
        phase.length != 1 ||
        dates is! List ||
        dates.isEmpty ||
        dates.any(
          (date) => date is! String || _normalizeDailyDate(date) != date,
        )) {
      throw const FormatException('Invalid deletion intent');
    }
    _FileFingerprint readFingerprint(Object? value) {
      if (value is! Map<String, dynamic>) {
        throw const FormatException('Invalid daily fingerprint');
      }
      return (
        length: _requireInt(value['length'], minimum: 0),
        sha256: _requireDigest(value['sha256']),
      );
    }

    final before = readFingerprint(json['before']);
    final after = readFingerprint(json['after']);
    if (before == after) throw const FormatException('Empty daily mutation');
    return _DeleteIntent(
      id,
      _requireId(json['managementId']),
      phase.single,
      Set.unmodifiable(dates.cast<String>()),
      before,
      after,
    );
  }
}

String? _normalizeDailyDate(String date) =>
    normalizeAiHistoryKey(date, 'daily')?.date;

typedef _DeletionRecord = ({_DeleteIntent? intent, bool valid, bool marked});

Future<_DeletionRecord> _readDeletion(AiHistoryStore store) async {
  try {
    final ledger = _readableBytes(
      await store._readFile(DailyAiDeletionService.intentFile),
    );
    final witness = _readableBytes(
      await store._readFile(DailyAiDeletionService.markerFile),
    );
    final intent = ledger == null ? null : _DeleteIntent.decode(ledger);
    final marker = witness == null ? null : utf8.decode(witness);
    final valid =
        marker == null
            ? intent == null ||
                intent.terminal ||
                intent.phase == _DeletionPhase.prepared
            : intent?.id == marker;
    return (
      intent: valid ? intent : null,
      valid: valid,
      marked: marker != null,
    );
  } on Exception {
    return (intent: null, valid: false, marked: false);
  }
}

Future<bool> _deletionHolds(AiHistoryStore store, AiHistoryKey key) async {
  final record = await _readDeletion(store);
  if (!record.valid) return true;
  final intent = record.intent;
  return intent != null && !intent.terminal && intent.dates.contains(key.date);
}

/// Explicit composition for a managed area. Production still uses the legacy
/// path. All daily writers in a managed area must enter this same boundary.
final class DailyAiDeletionService {
  const DailyAiDeletionService(
    this._writer, {
    this.protectMissingWithRecovery = false,
  });

  final bool protectMissingWithRecovery;

  static const intentFile = 'daily_ai_delete_intent_v1.json';
  static const markerFile = 'daily_ai_delete_marker_v1';
  static const dailyFile = 'HappinessLevelDB1_v2.csv';
  final AiHistoryWriter _writer;

  Future<T> _ordered<T>(
    Future<T> Function(_HistoryCoordinator) action, {
    bool changesVisibility = false,
  }) async {
    final target = await _HistoryCoordinator.resolve(_writer);
    final owner = target.local;
    if (owner == null ||
        Zone.current[_HistoryCoordinator._activeArea] == target.area) {
      throw StateError('Daily history operation requires the root coordinator');
    }
    return owner._serialize(
      () => action(owner),
      changesVisibility: changesVisibility,
    );
  }

  /// The callback runs under the root writer's queue and receives the latest bytes.
  Future<bool> updateDaily(List<int> Function(List<int>) transform) async =>
      (await saveDaily(transform)).committed;

  Future<DailyWriteResult> saveDaily(
    List<int> Function(List<int>) transform, {
    DailyRecordVersion? expected,
    bool createIfMissing = false,
    bool missingOnly = false,
    String? nativeInputDate,
  }) => _saveDaily(
    transform,
    expected: expected,
    createIfMissing: createIfMissing,
    missingOnly: missingOnly,
    nativeInputDate: nativeInputDate,
  );

  Future<DailyWriteResult> _saveDaily(
    List<int> Function(List<int>) transform, {
    DailyRecordVersion? expected,
    bool createIfMissing = false,
    bool missingOnly = false,
    String? nativeInputDate,
  }) => _ordered((owner) async {
    try {
      if (!_dailyWritesAllowed(await _readDeletion(_writer.store))) {
        return const DailyWriteResult(false);
      }
      final original = await _readDailyBytes();
      if ((original == null && !createIfMissing) ||
          (original != null && missingOnly)) {
        return const DailyWriteResult(false);
      }
      if (protectMissingWithRecovery &&
          original == null &&
          await _writer.store.boundary
              .checkDirectory(_writer.store.directory.path)
              .list(followLinks: false)
              .any((entry) => isDailyRecoveryEntry(p.basename(entry.path)))) {
        return const DailyWriteResult(false);
      }
      if (original != null) _dailySelection(original, const {});
      if (expected != null &&
          (!identical(expected._owner, owner) ||
              expected._revision != owner._dailyRevision ||
              expected._identity !=
                  (original == null ? null : _fingerprint(original)))) {
        return const DailyWriteResult(false);
      }
      final replacement = transform(List.unmodifiable(original ?? const []));
      _dailySelection(replacement, const {});
      final hadPolicy = _writer.store.generationClock != null;
      AiHistorySnapshot? snapshot;
      _InputEvidence? previous;
      if (hadPolicy &&
          (nativeInputDate != null ||
              await _file(_firstDayInputFile).exists())) {
        try {
          snapshot = await _writer.store.readSnapshot(
            marker: await _writer.markers.read(),
          );
          previous = await _readInputEvidence(
            _writer.store,
            snapshot,
            original,
          );
        } on Exception {
          // AI evidence is optional for the daily save.
        } on StateError {
          // An unavailable marker must not prevent a healthy daily save.
        }
      }
      final firstDayClaim =
          snapshot == null
              ? null
              : await _consumeFirstDay(
                snapshot,
                original,
                replacement,
                nativeInputDate,
              );
      await _eraseInputEvidence();
      owner._dailyRevision++;
      await _replace(dailyFile, replacement);
      if (nativeInputDate != null &&
          snapshot != null &&
          snapshot._generationBoundary != null &&
          snapshot.inspection.status == AiHistoryStatus.managed) {
        await _recordInputEvidence(
          snapshot,
          original,
          replacement,
          nativeInputDate,
          previous,
          firstDayClaim,
        );
      }
      return DailyWriteResult(
        true,
        backupPending: !await _backupDaily(replacement),
      );
    } on Exception {
      return const DailyWriteResult(false);
    } on ArgumentError {
      return const DailyWriteResult(false);
    }
  });

  /// Capture the exact daily bytes whose proof was checked for this request.
  Future<List<int>?> readGenerationDaily(AiHistoryGenerationTicket ticket) =>
      _ordered((owner) async {
        final store = _writer.store;
        final request = AiConsentRequest.current;
        if (request == null ||
            request.stop != null ||
            owner.ownerWriter.generationConsent == null ||
            !request.belongsTo(owner.ownerWriter.generationConsent) ||
            ticket._area != owner.area ||
            ticket._policyRevision != owner._generationRevision ||
            ticket._inputId == null ||
            await _deletionHolds(store, ticket.key))
          return null;
        final snapshot = await store.readSnapshot(
          marker: await _writer.markers.read(),
        );
        if (snapshot.inspection.managementId != ticket.managementId ||
            snapshot.classifyKey(ticket.key.date, ticket.key.type) !=
                AiHistoryKeyStatus.missing) {
          return null;
        }
        final bytes = await _readDailyBytes();
        if (bytes == null ||
            !ticket._matchesInput(await _eligibleInput(
                  store,
                  snapshot,
                  ticket.key,
                  dailyBytes: bytes,
                ))) {
          return null;
        }
        if (request.stop != null) return null;
        owner._materialRequests[ticket] = request;
        final dates = ticket._periodDates;
        return List<int>.unmodifiable(dates == null
            ? bytes
            : _filterCsvBytes(bytes, (cells, _) =>
                dates.contains(_normalizeDailyDate(cells.first))));
      });

  Future<DailyRecordVersion?> readDailyVersion() => _ordered((owner) async {
    try {
      final bytes = await _readDailyBytes();
      if (bytes == null) return null;
      _dailySelection(bytes, const {});
      return DailyRecordVersion._(owner, owner._dailyRevision, bytes);
    } on Exception {
      return null;
    } on ArgumentError {
      return null;
    }
  });

  static const dailyBackup = '$dailyFile.bak';
  static const previousDailyBackup = '$dailyFile.bak.prev';

  static bool isDailyRecoveryEntry(String name) {
    final lower = name.toLowerCase();
    return lower == dailyBackup.toLowerCase() ||
        lower == previousDailyBackup.toLowerCase() ||
        lower.startsWith('.daily-before-restore-') ||
        lower.startsWith('.daily-damaged-');
  }

  static const _restoreArchivePrefix = '.daily-before-restore-';

  Future<List<DailyRestorePoint>> listRestorePoints() => _ordered(
    (_) async => [
      for (final name in [
        dailyBackup,
        previousDailyBackup,
        ...await _restoreArchives(),
      ])
        if (await _restorePoint(name) case final point?) point,
    ],
  );

  Future<List<String>> _restoreArchives() async {
    final names = <String>[];
    await for (final entry in _writer.store.boundary
        .checkDirectory(_writer.store.directory.path)
        .list(followLinks: false)) {
      final name = entry.uri.pathSegments.last;
      if (entry is File &&
          name.startsWith(_restoreArchivePrefix) &&
          name.endsWith('.csv')) {
        names.add(name);
      }
    }
    return names..sort();
  }

  bool _dailyWritesAllowed(_DeletionRecord record) {
    final phase = record.intent?.phase;
    return record.valid &&
        phase != _DeletionPhase.prepared &&
        phase != _DeletionPhase.installing &&
        !(phase == _DeletionPhase.cancelled && record.marked);
  }

  Future<DailyRestoreRequest?> prepareDailyRestore(DailyRestorePoint point) =>
      _ordered((owner) async {
        if (!_dailyWritesAllowed(await _readDeletion(_writer.store)))
          return null;
        if (!await _matchesRestorePoint(point)) return null;
        try {
          final original = await _readDailyBytes();
          return DailyRestoreRequest._(
            point,
            owner,
            owner._dailyRevision,
            original == null ? null : _fingerprint(original),
          );
        } on Exception {
          return null;
        }
      });

  Future<bool> _matchesRestorePoint(DailyRestorePoint point) async {
    if (!identical(point._store, _writer.store)) return false;
    final current = await _restorePoint(point.name);
    return current != null &&
        current.modified == point.modified &&
        _fingerprint(current.bytes) == _fingerprint(point.bytes);
  }

  Future<DailyRestoreStatus> restoreDaily(DailyRestoreRequest request) =>
      _ordered((owner) async {
        if (!_dailyWritesAllowed(await _readDeletion(_writer.store))) {
          return DailyRestoreStatus.unavailable;
        }
        if (!identical(request._owner, owner) ||
            request._revision != owner._dailyRevision ||
            !await _matchesRestorePoint(request.point)) {
          return DailyRestoreStatus.reconfirm;
        }
        final List<int>? original;
        try {
          original = await _readDailyBytes();
        } on Exception {
          return DailyRestoreStatus.unavailable;
        }
        if ((original == null ? null : _fingerprint(original)) !=
            request._original) {
          return DailyRestoreStatus.reconfirm;
        }
        final replacement = request.point.bytes;
        if (original != null && !_sameBytes(original, replacement)) {
          try {
            await _preserveBeforeRestore(original);
          } on Exception {
            return DailyRestoreStatus.preservationFailed;
          } on ArgumentError {
            return DailyRestoreStatus.preservationFailed;
          }
        }

        File? candidate;
        var renameAttempted = false;
        try {
          candidate = await _stage(
            '.daily-before-restore-candidate',
            replacement,
          );
          // Recheck both inputs after the preservation and staging I/O.
          if (!await _matchesRestorePoint(request.point) ||
              !_sameBytes(original, await _readDailyBytes())) {
            return DailyRestoreStatus.reconfirm;
          }
          await _eraseInputEvidence();
          owner._dailyRevision++;
          renameAttempted = true;
          await candidate.rename(_file(dailyFile).path);
        } on Exception {
          if (!renameAttempted) return DailyRestoreStatus.replacementFailed;
          // A rename error may be reported after publication.
          try {
            final live = await _readDailyBytes();
            if (_sameBytes(original, live)) {
              return DailyRestoreStatus.replacementFailed;
            }
            if (!_sameBytes(replacement, live)) {
              return DailyRestoreStatus.replacementUnknown;
            }
          } on Exception {
            return DailyRestoreStatus.replacementUnknown;
          }
        } finally {
          if (candidate != null) await _discardCandidate(candidate);
        }
        try {
          if (!_sameBytes(replacement, await _readDailyBytes())) {
            return DailyRestoreStatus.replacementUnknown;
          }
        } on Exception {
          return DailyRestoreStatus.replacementUnknown;
        }
        return await _backupDaily(replacement)
            ? DailyRestoreStatus.committed
            : DailyRestoreStatus.committedBackupPending;
      });

  Future<void> _preserveBeforeRestore(List<int> original) async {
    var healthy = true;
    try {
      _dailySelection(original, const {});
    } on FormatException {
      healthy = false;
    } on ArgumentError {
      healthy = false;
    }
    if (healthy) {
      // These independent restore points are never evicted by .bak rotation.
      for (final name in await _restoreArchives()) {
        final existing = await _restorePoint(name);
        if (existing != null &&
            _fingerprint(existing.bytes) == _fingerprint(original)) {
          return;
        }
      }
    }
    final prefix = healthy ? _restoreArchivePrefix : '.daily-damaged-';
    final name = '$prefix${_operationId()}.csv';
    await _replace(name, original);
    final preserved = await _readRegular(name);
    if (preserved == null ||
        _fingerprint(preserved) != _fingerprint(original)) {
      throw const FormatException('Unverified pre-restore copy');
    }
    if (healthy) _dailySelection(preserved, const {});
  }

  Future<DailyRestorePoint?> _restorePoint(String name) async {
    try {
      final bytes = await _readRegular(name);
      if (bytes == null) return null;
      _dailySelection(bytes, const {});
      return DailyRestorePoint._(
        _writer.store,
        name,
        await _file(name).lastModified(),
        bytes,
      );
    } on Exception {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  Future<List<int>?> _readRegular(String name) async {
    final type = await FileSystemEntity.type(
      _file(name).path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw const FileSystemException('Unexpected managed file type');
    }
    return _file(name).readAsBytes();
  }

  Future<List<int>> _requiredDailyBytes() async =>
      await _readDailyBytes() ??
      (throw const FileSystemException('Daily records unavailable'));

  Future<List<int>?> _readDailyBytes() => _readRegular(dailyFile);

  Future<bool> _backupDaily(List<int> verified) async {
    try {
      final current = await _restorePoint(dailyBackup);
      if (current != null) {
        if (_sameBytes(current.bytes, verified)) return true;
        // Preserve the last restore point before publishing a new one.
        final earlier = await _restorePoint(previousDailyBackup);
        if (_dailySelection(current.bytes, const {}).dates.isNotEmpty ||
            earlier == null ||
            _dailySelection(earlier.bytes, const {}).dates.isEmpty) {
          await _replace(previousDailyBackup, current.bytes);
        }
      }
      await _replace(dailyBackup, verified);
      return true;
    } on Exception {
      return false;
    }
  }

  Future<DailyDeletionPlan?> planDeletion({
    Set<String>? dates,
    DailyRecordVersion? expected,
  }) => _ordered((owner) async {
    final record = await _readDeletion(_writer.store);
    if (!_available(record)) return null;
    final original = await _readDailyBytes();
    if (original == null) return null;
    if (expected != null &&
        (!identical(expected._owner, owner) ||
            expected._revision != owner._dailyRevision ||
            expected._identity != _fingerprint(original)))
      return null;
    final selection = _dailySelection(original, const {});
    final requested = dates?.map(_normalizeDailyDate).toSet();
    if (requested != null &&
        (requested.contains(null) || !selection.dates.containsAll(requested))) {
      return null;
    }
    final targets = requested?.cast<String>() ?? selection.dates;
    if (targets.isEmpty) return null;
    return DailyDeletionPlan._(
      owner,
      owner._dailyRevision,
      _fingerprint(original),
      Set.unmodifiable(targets),
    );
  });

  Future<DailyAiDeletionResult> commitDeletion(DailyDeletionPlan plan) =>
      _ordered((owner) async {
        final record = await _readDeletion(_writer.store);
        if (!_available(record)) return _result(record);
        if (!identical(owner, plan._owner) ||
            owner._dailyRevision != plan._revision) {
          return _unchanged;
        }
        final id = _operationId();
        try {
          final original = await _requiredDailyBytes();
          if (_fingerprint(original) != plan._original) return _unchanged;
          final snapshot = await _writer.store.readSnapshot(
            marker: await _writer.markers.read(),
          );
          final managementId = snapshot.inspection.managementId;
          if (managementId == null || owner._needsRecovery) return _unchanged;
          final next = _dailySelection(original, plan.dates);
          if (!next.dates.containsAll(plan.dates) ||
              _sameBytes(next.bytes, original)) {
            return _unchanged;
          }
          final intent = _DeleteIntent(
            id,
            managementId,
            _DeletionPhase.prepared,
            plan.dates,
            plan._original,
            _fingerprint(next.bytes),
          );
          final candidate = await _stage(
            '.daily-delete-${intent.id}',
            next.bytes,
          );
          try {
            owner._generationRevision++;
            // An intent that is later cancelled still invalidates old drafts.
            for (final key in intent.keys) {
              owner._touchReplacement(key);
            }
            await _persist(intent);
            await _replace(markerFile, utf8.encode(intent.id));
            await _persist(intent.at(_DeletionPhase.installing));
            if (!_sameBytes(original, await _requiredDailyBytes())) {
              return _unknown;
            }
            await _eraseInputEvidence();
            owner._dailyRevision++;
            await candidate.rename(_file(dailyFile).path);
            if (_fingerprint(await _requiredDailyBytes()) != intent.after) {
              return _unknown;
            }
            final committed = intent.at(_DeletionPhase.dailyCommitted);
            await _persist(committed);
            final backedUp = await _backupDaily(next.bytes);
            final result = await _completeAi(owner, committed);
            return DailyAiDeletionResult(
              result.daily,
              result.ai,
              dates: result.dates,
              dailyBackupPending: !backedUp,
            );
          } finally {
            await _discardCandidate(candidate);
          }
        } on Exception {
          final latest = await _readDeletion(_writer.store);
          if (latest.valid && latest.intent?.id != id) return _unchanged;
          return _result(latest);
        }
      }, changesVisibility: true);

  /// A pure read. Installation interrupted after rename remains unknown until
  /// the explicit reconciliation verifies the post-image behind the write fence.
  Future<DailyAiDeletionResult> inspectPendingDeletion() => _ordered(
    (_) async => _inspectDeletion(await _readDeletion(_writer.store)),
  );

  /// Never rewrites the daily CSV. A matching post-image is evidence only
  /// because every admitted daily update is fenced while 'installing'.
  Future<DailyAiDeletionResult> reconcileAfterRestart({
    bool recoverAi = true,
  }) => _ordered((owner) async {
    final record = await _readDeletion(_writer.store);
    final intent = record.intent;
    if (!record.valid || intent == null) return _result(record);
    try {
      if (intent.phase == _DeletionPhase.installing) {
        final bytes = await _requiredDailyBytes();
        if (_fingerprint(bytes) != intent.after)
          return _inspectDeletion(record);
        if ((await _writer.markers.read())?.managementId !=
                intent.managementId ||
            _dailySelection(bytes, const {}).dates.any(intent.dates.contains)) {
          return _unknown;
        }
        final committed = intent.at(_DeletionPhase.dailyCommitted);
        await _persist(committed);
        await _backupDaily(await _requiredDailyBytes());
        return _observeAi((intent: committed, valid: true, marked: true));
      }
      if (recoverAi &&
          (intent.phase == _DeletionPhase.dailyCommitted ||
              intent.phase == _DeletionPhase.aiCommitted)) {
        if ((await _writer.markers.read())?.managementId !=
            intent.managementId) {
          return _partial(intent, LinkedAiDeletionStatus.unknown);
        }
        // Recover an already published AI transaction only. A not-yet-started
        // batch still requires the explicit retry action.
        await owner._execute(
          _writer,
          const _HistoryRequest(_HistoryOperation.recover),
        );
      }
      if (intent.phase == _DeletionPhase.dailyCommitted ||
          intent.phase == _DeletionPhase.aiCommitted ||
          intent.phase == _DeletionPhase.complete) {
        final live = await _readDailyBytes();
        if (live != null && _fingerprint(live) == intent.after) {
          _dailySelection(live, const {});
          await _backupDaily(live);
        }
      }
      if (intent.terminal && record.marked) await _file(markerFile).delete();
    } on Exception {
      return _inspectDeletion(await _readDeletion(_writer.store));
    } on ArgumentError {
      return _inspectDeletion(await _readDeletion(_writer.store));
    }
    return _inspectDeletion(await _readDeletion(_writer.store));
  }, changesVisibility: true);

  Future<DailyAiDeletionResult> _inspectDeletion(_DeletionRecord record) async {
    if (!record.valid) return _unknown;
    final intent = record.intent;
    if (intent == null ||
        (intent.phase != _DeletionPhase.prepared &&
            intent.phase != _DeletionPhase.installing)) {
      return _observeAi(record);
    }
    try {
      if ((await _writer.markers.read())?.managementId != intent.managementId) {
        return _unknown;
      }
      final live = await _requiredDailyBytes();
      // Both phases fence all daily updates. Reproduce the recorded deletion
      // from the verified old version and require a distinct, matching
      // post-image. The atomic replacement cannot publish the old version.
      if (_fingerprint(live) != intent.before) return _unknown;
      final candidate = _dailySelection(live, intent.dates);
      if (!candidate.dates.containsAll(intent.dates) ||
          _sameBytes(live, candidate.bytes) ||
          _fingerprint(candidate.bytes) != intent.after) {
        return _unknown;
      }
      return DailyAiDeletionResult(
        DailyDeletionStatus.unchanged,
        LinkedAiDeletionStatus.notStarted,
        dates: intent.dates,
        cancellation: DailyDeletionCancellation.available,
      );
    } on Exception {
      return _unknown;
    } on ArgumentError {
      return _unknown;
    }
  }

  /// Rechecks eligibility under the write fence and never writes the daily CSV.
  Future<DailyAiDeletionResult> cancelUncommittedDeletion() =>
      _ordered((owner) async {
        final record = await _readDeletion(_writer.store);
        final intent = record.intent;
        final state = await _inspectDeletion(record);
        try {
          if (state.cancellation == DailyDeletionCancellation.available) {
            owner._dailyRevision++;
            await _finish(intent!.at(_DeletionPhase.cancelled), record.marked);
          } else if (state.cancellation ==
              DailyDeletionCancellation.cleanupPending) {
            await _file(markerFile).delete();
          }
        } on Exception {
          return _inspectDeletion(await _readDeletion(_writer.store));
        }
        return _inspectDeletion(await _readDeletion(_writer.store));
      }, changesVisibility: true);

  Future<DailyAiDeletionResult> retryAiOnly() => _ordered((owner) async {
    final record = await _readDeletion(_writer.store);
    final intent = record.intent;
    if (record.valid &&
        record.marked &&
        intent?.phase == _DeletionPhase.complete) {
      try {
        await _file(markerFile).delete();
        return _partial(intent!, LinkedAiDeletionStatus.committed);
      } on Exception {
        return _result(record);
      }
    }
    if (!record.valid ||
        intent == null ||
        (intent.phase != _DeletionPhase.dailyCommitted &&
            intent.phase != _DeletionPhase.aiCommitted))
      return _result(record);
    return _completeAi(owner, intent);
  }, changesVisibility: true);

  Future<DailyAiDeletionResult> _observeAi(_DeletionRecord record) async {
    final intent = record.intent;
    if (!record.valid || intent?.phase != _DeletionPhase.dailyCommitted) {
      return _result(record);
    }
    try {
      final snapshot = await _writer.store.readSnapshot(
        marker: await _writer.markers.read(),
      );
      if (snapshot.inspection.managementId != intent!.managementId) {
        return _partial(intent, LinkedAiDeletionStatus.unknown);
      }
      return _partial(
        intent,
        _allKeysDeleted(snapshot, intent)
            ? LinkedAiDeletionStatus.committedPendingCleanup
            : LinkedAiDeletionStatus.pending,
      );
    } on Exception {
      return _partial(intent!, LinkedAiDeletionStatus.unknown);
    }
  }

  bool _allKeysDeleted(AiHistorySnapshot snapshot, _DeleteIntent intent) =>
      intent.keys.every(
        (key) =>
            snapshot.classifyKey(key.date, key.type) ==
            AiHistoryKeyStatus.deleted,
      );

  Future<DailyAiDeletionResult> _completeAi(
    _HistoryCoordinator owner,
    _DeleteIntent intent,
  ) async {
    var confirmed = intent.phase == _DeletionPhase.aiCommitted;
    try {
      if ((await _writer.markers.read())?.managementId != intent.managementId) {
        return _partial(intent, LinkedAiDeletionStatus.unknown);
      }
      final recovery = await owner._execute(
        _writer,
        const _HistoryRequest(_HistoryOperation.recover),
      );
      if (recovery == AiHistoryCommitStatus.committedPendingCleanup &&
          confirmed) {
        return _partial(intent, LinkedAiDeletionStatus.committedPendingCleanup);
      }
      if (recovery == AiHistoryCommitStatus.recoveryRequired ||
          recovery == AiHistoryCommitStatus.committedPendingCleanup) {
        return _partial(intent, LinkedAiDeletionStatus.unknown);
      }
      final snapshot = await _writer.store.readSnapshot(
        marker: await _writer.markers.read(),
      );
      if (snapshot.inspection.managementId != intent.managementId) {
        return _partial(intent, LinkedAiDeletionStatus.unknown);
      }
      final alreadyDeleted = _allKeysDeleted(snapshot, intent);
      if (confirmed && !alreadyDeleted)
        return _partial(intent, LinkedAiDeletionStatus.unknown);
      if (!alreadyDeleted) {
        final outcome = await owner._execute(
          _writer,
          _HistoryRequest(
            _HistoryOperation.mutate,
            mutation: DeleteAiHistoryKeys(intent.keys),
          ),
        );
        if (outcome == AiHistoryCommitStatus.committedPendingCleanup) {
          confirmed = true;
          await _persist(intent.at(_DeletionPhase.aiCommitted));
          return _partial(
            intent,
            LinkedAiDeletionStatus.committedPendingCleanup,
          );
        }
        if (outcome != AiHistoryCommitStatus.committed) {
          return _partial(
            intent,
            outcome == AiHistoryCommitStatus.failedBeforeReplacement
                ? LinkedAiDeletionStatus.pending
                : LinkedAiDeletionStatus.unknown,
          );
        }
      }
      confirmed = true;
      await _finish(intent.at(_DeletionPhase.complete), true);
      return _partial(intent, LinkedAiDeletionStatus.committed);
    } on Exception {
      return _partial(
        intent,
        confirmed
            ? LinkedAiDeletionStatus.committedPendingCleanup
            : LinkedAiDeletionStatus.unknown,
      );
    }
  }

  File _file(String name) => _writer._file(name);

  Future<File> _stage(String name, List<int> bytes) async {
    final temporary = _file('$name-${_operationId()}.tmp');
    await temporary.create(exclusive: true);
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      if (!_sameBytes(bytes, await temporary.readAsBytes())) {
        throw const FormatException('Unverified deletion candidate');
      }
      return temporary;
    } on Exception {
      await _discardCandidate(temporary);
      rethrow;
    }
  }

  Future<void> _eraseInputEvidence() async {
    try {
      final file = _file(_inputEvidenceFile);
      if (await file.exists()) await file.delete();
      if (await file.exists()) {
        throw const FormatException('Input evidence not invalidated');
      }
    } on Exception {
      // Preserve daily writes when the proof cannot be removed but a durable
      // barrier can still prevent using it after restart.
      await _replace(_pendingInputEvidenceFile, utf8.encode(_operationId()));
    }
  }

  Future<void> armFirstDayInput() => _ordered((_) async {
    final store = _writer.store;
    if (!store.allowFirstDayArming || store._firstDayArmAttempted) return;
    store._firstDayArmAttempted = true;
    final snapshot = await store.readSnapshot(
      marker: await _writer.markers.read(),
    );
    final boundary = snapshot._generationBoundary;
    if (snapshot.inspection.status != AiHistoryStatus.managed ||
        boundary == null ||
        boundary.fresh ||
        boundary.futureConflict ||
        snapshot.inspection.generation != boundary.generation ||
        !(await store._readFile(_firstDayInputFile)).missing ||
        !(await store._readFile(dailyFile)).missing) {
      return;
    }
    await _replace(
      _firstDayInputFile,
      utf8.encode(jsonEncode({..._firstDayIdentity(snapshot), 'armed': true})),
    );
  });

  Future<String?> _consumeFirstDay(
    AiHistorySnapshot snapshot,
    List<int>? original,
    List<int> replacement,
    String? nativeDate,
  ) async {
    try {
      final store = _writer.store;
      final boundary = snapshot._generationBoundary;
      final state = await _readFirstDayState(store, snapshot);
      if (state?['armed'] != true || boundary == null) return null;
      // Burn the opportunity before the daily replacement, including imports
      // and failed replacements. A missing or invalid witness never re-arms.
      final id = _operationId();
      await _replace(
        _firstDayInputFile,
        utf8.encode(jsonEncode({..._firstDayIdentity(snapshot), 'claim': id})),
      );
      if (original != null ||
          nativeDate == null ||
          nativeDate != boundary.day ||
          nativeDate != _civilDay(store.generationClock!()) ||
          snapshot.inspection.generation != boundary.generation ||
          snapshot.classifyKey(nativeDate, 'daily') !=
              AiHistoryKeyStatus.missing ||
          await _deletionHolds(
            store,
            normalizeAiHistoryKey(nativeDate, 'daily')!,
          ) ||
          !(await store._readFile(_inputEvidenceFile)).missing ||
          !(await store._readFile(_pendingInputEvidenceFile)).missing) {
        return null;
      }
      final rows = _dailyEvidenceRows(replacement);
      return rows.length == 1 && rows[nativeDate]?.length == 1 ? id : null;
    } on Exception {
      return null;
    } on StateError {
      return null;
    }
  }

  Future<void> _recordInputEvidence(
    AiHistorySnapshot snapshot,
    List<int>? oldBytes,
    List<int> newBytes,
    String nativeDate,
    _InputEvidence? previous,
    String? firstDayClaim,
  ) async {
    try {
      final boundary = snapshot._generationBoundary!;
      final day = _normalizeDailyDate(nativeDate);
      final oldRows =
          oldBytes == null
              ? <String, List<String>>{}
              : _dailyEvidenceRows(oldBytes);
      final newRows = _dailyEvidenceRows(newBytes);
      final changedOtherDay = {
        ...oldRows.keys,
        ...newRows.keys,
      }.any((date) => date != day && !listEquals(oldRows[date], newRows[date]));
      final dates = <String>{
        for (final date in previous?.dates ?? const <String>{})
          if (date != day &&
              newRows.containsKey(date) &&
              listEquals(oldRows[date], newRows[date]))
            date,
        if (day != null &&
            !changedOtherDay &&
            (boundary.includes(day) || firstDayClaim != null) &&
            day.compareTo(_civilDay(_writer.store.generationClock!())) <= 0 &&
            newRows[day]?.length == 1)
          day,
      };
      if (dates.isEmpty) return;
      final claim =
          firstDayClaim ??
          (day != boundary.day && dates.contains(boundary.day)
              ? previous?.firstDayClaim
              : null);
      final pending = _file(_pendingInputEvidenceFile);
      final id = _operationId();
      await _replace(_pendingInputEvidenceFile, utf8.encode(id));
      await _replace(
        _inputEvidenceFile,
        utf8.encode(
          jsonEncode({
            'version': 1,
            'managementId': snapshot.inspection.managementId!,
            'boundary': boundary.digest,
            'csvSha256': sha256.convert(newBytes).toString(),
            'id': id,
            'dates': dates.toList()..sort(),
            if (claim != null) 'firstDayClaim': claim,
          }),
        ),
      );
      await pending.delete();
    } on Exception {
      // A confirmed daily record remains saved. Missing evidence prevents AI.
      try {
        await _eraseInputEvidence();
      } on Exception {
        // A malformed or unreadable file cannot authorize generation.
      }
    }
  }

  Future<void> _replace(String name, List<int> bytes) async {
    final candidate = await _stage('.$name', bytes);
    try {
      await candidate.rename(_file(name).path);
      if (!_sameBytes(bytes, await _file(name).readAsBytes())) {
        throw const FormatException('Unverified deletion replacement');
      }
    } finally {
      await _discardCandidate(candidate);
    }
  }

  Future<void> _discardCandidate(File candidate) async {
    try {
      if (await candidate.exists()) await candidate.delete();
    } on FileSystemException {
      // Never reuse abandoned candidates as evidence of a committed deletion.
    }
  }

  Future<void> _persist(_DeleteIntent intent) =>
      _replace(intentFile, intent.encode());

  Future<void> _finish(_DeleteIntent terminal, bool marked) async {
    await _persist(terminal);
    if (marked) await _file(markerFile).delete();
  }
}

const _unchanged = DailyAiDeletionResult(
  DailyDeletionStatus.unchanged,
  LinkedAiDeletionStatus.notStarted,
);
const _unknown = DailyAiDeletionResult(
  DailyDeletionStatus.unknown,
  LinkedAiDeletionStatus.unknown,
);

bool _available(_DeletionRecord record) =>
    record.valid && !record.marked && (record.intent?.terminal ?? true);

DailyAiDeletionResult _partial(
  _DeleteIntent intent,
  LinkedAiDeletionStatus ai,
) => DailyAiDeletionResult(
  DailyDeletionStatus.committed,
  ai,
  dates: intent.dates,
);

DailyAiDeletionResult _result(_DeletionRecord record) {
  if (!record.valid) return _unknown;
  final intent = record.intent;
  return switch (intent?.phase) {
    null => _unchanged,
    _DeletionPhase.cancelled => DailyAiDeletionResult(
      DailyDeletionStatus.unchanged,
      LinkedAiDeletionStatus.notStarted,
      dates: intent!.dates,
      cancellation:
          record.marked
              ? DailyDeletionCancellation.cleanupPending
              : DailyDeletionCancellation.cancelled,
    ),
    _DeletionPhase.prepared => DailyAiDeletionResult(
      DailyDeletionStatus.unchanged,
      LinkedAiDeletionStatus.notStarted,
      dates: intent!.dates,
    ),
    _DeletionPhase.installing => _unknown,
    _DeletionPhase.dailyCommitted => _partial(
      intent!,
      LinkedAiDeletionStatus.pending,
    ),
    _DeletionPhase.aiCommitted => _partial(
      intent!,
      LinkedAiDeletionStatus.committedPendingCleanup,
    ),
    _DeletionPhase.complete => _partial(
      intent!,
      record.marked
          ? LinkedAiDeletionStatus.committedPendingCleanup
          : LinkedAiDeletionStatus.committed,
    ),
  };
}

({List<int> bytes, Set<String> dates}) _dailySelection(
  List<int> bytes,
  Set<String> targets,
) {
  final text = utf8.decode(bytes);
  final header = _csvHeader(text);
  if (header.length != 18 ||
      header.first != '日付' ||
      header.toSet().length != 18) {
    throw const FormatException('Unrecognized daily CSV header');
  }
  final dates = <String>{};
  final filtered = _filterCsvBytes(bytes, (cells, _) {
    if (cells.length != header.length)
      throw const FormatException('Invalid daily CSV row');
    final date = _normalizeDailyDate(cells.first.toString());
    if (date == null) throw const FormatException('Invalid daily date');
    dates.add(date);
    return !targets.contains(date);
  });
  return (bytes: filtered, dates: dates);
}

Map<String, List<String>> _dailyEvidenceRows(List<int> bytes) {
  final rows = <String, List<String>>{};
  _filterCsvBytes(bytes, (cells, _) {
    final date = _normalizeDailyDate(cells.first.toString());
    if (date == null) throw const FormatException('Invalid daily date');
    (rows[date] ??= []).add(jsonEncode(cells));
    return false;
  });
  return rows;
}
