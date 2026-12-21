part of 'ai_history_store.dart';

/// A witness only. The CSV and state file still must agree.
abstract interface class AiHistoryMarkerStore {
  Future<AiHistoryMarker?> read();
  Future<void> write(AiHistoryMarker marker);
}

class PreferencesAiHistoryMarkerStore implements AiHistoryMarkerStore {
  const PreferencesAiHistoryMarkerStore(this.preferences);

  static const preferenceKey = 'ai_history_management_marker_v1';
  final SharedPreferences preferences;

  @override
  Future<AiHistoryMarker?> read() async {
    await preferences.reload();
    final raw = preferences.get(preferenceKey);
    if (raw == null) return null;
    if (raw is! String) throw const FormatException('Invalid history marker');
    final json = jsonDecode(raw);
    if (json is! Map<String, dynamic>) {
      throw const FormatException('Invalid history marker');
    }
    return AiHistoryMarker(
      managementId: _requireId(json['managementId']),
      generation: _requireInt(json['generation'], minimum: 1),
      policyDigest:
          json['policyDigest'] == null
              ? null
              : _requireDigest(json['policyDigest']),
      stateDigest:
          json['stateDigest'] == null
              ? null
              : _requireDigest(json['stateDigest']),
    );
  }

  @override
  Future<void> write(AiHistoryMarker marker) async {
    final saved = await preferences.setString(
      preferenceKey,
      jsonEncode(_markerJson(marker)),
    );
    if (!saved) throw const FileSystemException('History marker was not saved');
  }
}

sealed class AiHistoryMutation {
  const AiHistoryMutation();
}

final class AppendAiHistoryRow extends AiHistoryMutation {
  AppendAiHistoryRow(Map<String, String> row) : row = Map.unmodifiable(row);
  final Map<String, String> row;
}

final class DeleteAiHistoryKey extends AiHistoryMutation {
  const DeleteAiHistoryKey({required this.date, required this.type});
  final String date;
  final String type;
}

final class DeleteAiHistoryKeys extends AiHistoryMutation {
  DeleteAiHistoryKeys(Iterable<AiHistoryKey> keys)
    : keys = Set.unmodifiable(keys);
  final Set<AiHistoryKey> keys;
}

final class _InstallGenerationBoundary extends AiHistoryMutation {
  const _InstallGenerationBoundary();
}

final class _ReplaceAiHistoryComment extends AiHistoryMutation {
  const _ReplaceAiHistoryComment(this.comment);
  final String comment;
}

enum AiHistoryCommitStatus {
  committed,
  committedPendingCleanup,
  noPendingOperation,
  blocked,
  failedBeforeReplacement,
  recoveryRequired,
}

/// Historical commit proof and permission to return the current body.
typedef AiHistoryReplacementEvidence =
    ({AiHistoryCommitStatus? commit, bool current});

/// Managed writer. All public operations share a coordinator per directory.
class AiHistoryWriter {
  const AiHistoryWriter(this.store, this.markers, {this.generationConsent});

  final AiConsentService? generationConsent;

  final AiHistoryStore store;
  final AiHistoryMarkerStore markers;

  static const _header =
      'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo\n';

  /// Claim the directory on the root isolate before starting workers.
  /// False means this isolate routes to the existing owner.
  Future<bool> bindWriteOwner() async =>
      (await _HistoryCoordinator.resolve(this)).local != null;

  /// New production composition must own the area, not borrow another writer.
  Future<bool> claimStartupOwner() async {
    final owner = (await _HistoryCoordinator.resolve(this)).local;
    return identical(owner?.ownerWriter, this);
  }

  Future<AiHistoryCommitStatus> initialize() =>
      _dispatch(const _HistoryRequest(_HistoryOperation.initialize));

  Future<AiHistoryCommitStatus> installGenerationBoundary() =>
      commitMutation(const _InstallGenerationBoundary());

  Future<AiHistoryCommitStatus> recoverPendingCommit() =>
      _dispatch(const _HistoryRequest(_HistoryOperation.recover));

  Future<AiHistoryCommitStatus> commitMutation(AiHistoryMutation mutation) =>
      _dispatch(_HistoryRequest(_HistoryOperation.mutate, mutation: mutation));

  /// Delete only the unique saved row shown in the confirmation snapshot.
  /// The snapshot belongs to the root isolate and cannot be used remotely.
  Future<AiHistoryCommitStatus> deleteViewedComment(
    ManagedAiHistoryView view,
    AiHistoryKey key,
  ) => _deleteViewed(view, [key]);

  /// One journaled mutation for the exact confirmed set of saved keys.
  Future<AiHistoryCommitStatus> deleteViewedComments(
    ManagedAiHistoryView view,
    Set<AiHistoryKey> keys,
  ) => _deleteViewed(view, keys);

  Future<AiHistoryCommitStatus> _deleteViewed(
    ManagedAiHistoryView view,
    Iterable<AiHistoryKey> keys,
  ) async {
    final mutation = DeleteAiHistoryKeys(keys);
    if (mutation.keys.isEmpty) return AiHistoryCommitStatus.blocked;
    if (!identical(view._reader.store, store) ||
        !identical(view._reader.markers, markers)) {
      return AiHistoryCommitStatus.blocked;
    }
    final endpoint = await _HistoryCoordinator.resolve(this);
    if (endpoint.local == null) return AiHistoryCommitStatus.blocked;
    return (await endpoint.run(
          this,
          _HistoryRequest(
            _HistoryOperation.mutate,
            mutation: mutation,
            deletionView: view,
          ),
        ))
        as AiHistoryCommitStatus;
  }

  /// An ordered read. This never performs recovery or touches the filesystem
  /// except to read the history and confirm its directory identity.
  Future<AiHistorySnapshot> readSnapshot() =>
      _dispatch(const _HistoryRequest(_HistoryOperation.read));

  /// Returns a reservation for an absent key; nothing is written or held while
  /// the caller generates its comment.
  Future<AiHistoryGenerationTicket?> prepareGeneration(
    String date,
    String type,
  ) {
    final key = normalizeAiHistoryKey(date, type);
    return key == null
        ? Future.value(null)
        : _dispatch(_HistoryRequest(_HistoryOperation.prepare, key: key));
  }

  /// Commit against the current generation. Future restores/migrations that
  /// cannot preserve target-key continuity must change the management ID.
  Future<AiHistoryCommitStatus> commitGenerated(
    AiHistoryGenerationTicket ticket,
    AppendAiHistoryRow row,
  ) => _dispatch(
    _HistoryRequest(_HistoryOperation.mutate, mutation: row, ticket: ticket),
  );

  Future<bool> validateGeneration(AiHistoryGenerationTicket ticket) =>
      _dispatch(
        _HistoryRequest(_HistoryOperation.validateGeneration, ticket: ticket),
      );

  Future<bool Function()> generationFence(
    AiHistoryGenerationTicket ticket,
  ) async {
    final local = (await _HistoryCoordinator.resolve(this)).local;
    final dailyRevision = local?._dailyRevision;
    return () =>
        local != null &&
        local._dailyRevision == dailyRevision &&
        (ticket._inputId == null ||
            local._generationRevision == ticket._policyRevision);
  }

  Future<AiGenerationEligibility> generationEligibility(
    String date,
    String type,
  ) async {
    final snapshot = await readSnapshot();
    if (snapshot.inspection.status != AiHistoryStatus.managed) {
      return AiGenerationEligibility.unavailable;
    }
    final key = normalizeAiHistoryKey(date, type);
    if (key == null) return AiGenerationEligibility.notReady;
    final status = snapshot.classifyKey(key.date, key.type);
    if (status == AiHistoryKeyStatus.saved)
      return AiGenerationEligibility.saved;
    if (status == AiHistoryKeyStatus.legacyBackupOnly) {
      return AiGenerationEligibility.held;
    }
    if (status != AiHistoryKeyStatus.missing) {
      return AiGenerationEligibility.notReady;
    }
    if (store.generationClock != null) {
      final boundary = snapshot._generationBoundary;
      if (boundary == null || boundary.futureConflict) {
        return AiGenerationEligibility.unavailable;
      }
      if (!_withinGenerationBoundary(boundary, key)) {
        if (await prepareGeneration(key.date, key.type) == null) {
          return AiGenerationEligibility.held;
        }
        return AiGenerationEligibility.allowed;
      }
    }
    return await prepareGeneration(key.date, key.type) == null
        ? AiGenerationEligibility.notReady
        : AiGenerationEligibility.allowed;
  }

  Future<AiHistoryKey?> firstPeriodKey(String type) async {
    final snapshot = await readSnapshot();
    final boundary = snapshot._generationBoundary;
    if (boundary == null || boundary.futureConflict ||
        await _readFirstDayState(store, snapshot) == null) return null;
    return _initialPeriodKey(boundary, type);
  }

  Future<AiHistoryReplacementTicket?> prepareReplacement(
    String date,
    String type,
  ) {
    final key = normalizeAiHistoryKey(date, type);
    return key == null
        ? Future.value(null)
        : _dispatch(
          _HistoryRequest(_HistoryOperation.prepareReplacement, key: key),
        );
  }

  Future<AiHistoryCommitStatus> commitReplacement(
    AiHistoryReplacementTicket ticket,
    String comment,
  ) async {
    try {
      return await _dispatch(
        _HistoryRequest(
          _HistoryOperation.mutate,
          mutation: _ReplaceAiHistoryComment(comment),
          replacement: ticket,
        ),
      );
    } on TimeoutException {
      return AiHistoryCommitStatus.recoveryRequired;
    }
  }

  /// Rechecks proof of this exact operation. It never writes or retries.
  Future<AiHistoryCommitStatus> reconcileReplacement(
    AiHistoryReplacementTicket ticket,
  ) async {
    try {
      return await _dispatch(
        _HistoryRequest(
          _HistoryOperation.reconcileReplacement,
          replacement: ticket,
        ),
      );
    } on TimeoutException {
      return AiHistoryCommitStatus.recoveryRequired;
    }
  }

  Future<AiHistoryReplacementEvidence> inspectReplacement(
    AiHistoryReplacementTicket ticket,
  ) => _dispatch(
    _HistoryRequest(_HistoryOperation.inspectReplacement, replacement: ticket),
  );

  Future<T> _dispatch<T>(_HistoryRequest request) async {
    final generated =
        request.operation == _HistoryOperation.mutate &&
        (request.ticket != null || request.replacement != null);
    final authorization = AiConsentRequest.current;
    if (generated &&
        (authorization == null ||
            authorization.stop != null ||
            store.generationClock == null &&
                (!authorization.isIsolated || !kDebugMode))) {
      return AiHistoryCommitStatus.blocked as T;
    }
    final endpoint = await _HistoryCoordinator.resolve(this);
    if (generated && endpoint.local == null) {
      return AiHistoryCommitStatus.blocked as T;
    }
    return (await endpoint.run(this, request)) as T;
  }

  Future<AiHistoryCommitStatus> _commit(
    AiHistoryMutation? mutation, {
    AiHistoryGenerationTicket? ticket,
    AiHistoryReplacementTicket? replacement,
    ManagedAiHistoryView? deletionView,
    void Function(
      AiHistoryMarker? previous,
      AiHistoryMarker next,
      _HistoryJournal? journal,
      String? fingerprint,
    )?
    onVerified,
    required String area,
  }) async {
    final authorization =
        mutation is AppendAiHistoryRow || mutation is _ReplaceAiHistoryComment
            ? AiConsentRequest.current
            : null;
    if (authorization?.stop != null) return AiHistoryCommitStatus.blocked;
    final effectiveMutation = switch (mutation) {
      DeleteAiHistoryKey(:final date, :final type) => DeleteAiHistoryKeys([
        (date: date, type: type),
      ]),
      _ => mutation,
    };
    final staged = <File>[];
    var publishingJournal = false;
    var journalCleared = false;

    try {
      final marker = await markers.read();
      final before = await _readInputs();
      if (before.values.any((file) => file.unreadable) ||
          !before[AiHistoryStore.pendingFile]!.missing) {
        return AiHistoryCommitStatus.blocked;
      }

      final snapshot = await store.readSnapshot(marker: marker);
      final status = snapshot.inspection.status;
      final initializes = mutation == null;
      if (initializes
          ? status != AiHistoryStatus.newUser &&
              status != AiHistoryStatus.legacy
          : status != AiHistoryStatus.managed) {
        return AiHistoryCommitStatus.blocked;
      }
      if (!await _matchesInputs(before, marker))
        return AiHistoryCommitStatus.blocked;

      if (deletionView != null) {
        final keys = (mutation as DeleteAiHistoryKeys).keys;
        final record = await _readDeletion(store);
        final intent = record.intent;
        if (!record.valid ||
            !_sameMarker(deletionView._marker, marker) ||
            !_sameRows(deletionView._snapshot!.rows, snapshot.rows)) {
          return AiHistoryCommitStatus.blocked;
        }
        final counts = <AiHistoryKey, int>{};
        for (final row in snapshot.rows) {
          final key = _rowKey(row)!;
          if (keys.contains(key)) {
            counts.update(key, (count) => count + 1, ifAbsent: () => 1);
          }
        }
        for (final key in keys) {
          if (counts[key] != 1 ||
              snapshot.classifyKey(key.date, key.type) !=
                  AiHistoryKeyStatus.saved ||
              (intent != null &&
                  !intent.terminal &&
                  intent.dates.contains(key.date))) {
            return AiHistoryCommitStatus.blocked;
          }
        }
      }

      final oldCsv = before[AiHistoryStore.mainFile]!.bytes;
      final oldState = before[AiHistoryStore.stateFile]!.bytes;
      var policy = snapshot._generationBoundary;
      if (mutation is _InstallGenerationBoundary && policy != null) {
        return AiHistoryCommitStatus.committed;
      }
      if (store.generationClock != null &&
          policy == null &&
          (initializes || mutation is _InstallGenerationBoundary)) {
        policy = await _deriveGenerationBoundary(
          store,
          snapshot,
          (marker?.generation ?? 0) + 1,
        );
      }
      if (mutation is _InstallGenerationBoundary && policy == null) {
        return AiHistoryCommitStatus.blocked;
      }
      final id = replacement?.operationId ?? _operationId();
      final current = oldCsv ?? utf8.encode(_header);
      final sourceRows = _parseRows(utf8.decode(current));
      final deleted = <AiHistoryKey>{};
      final ambiguous = <AiHistoryKey>{};
      if (oldState != null) {
        final state = _ManagedState.fromJson(_decodeState(oldState));
        deleted.addAll(state.deletedKeys);
        ambiguous.addAll(state.legacyAmbiguousKeys);
      } else {
        if (_isUncertain(snapshot.inspection.backup) ||
            _isUncertain(snapshot.inspection.previousBackup)) {
          return AiHistoryCommitStatus.blocked;
        }
        ambiguous.addAll(
          snapshot._backupKeys.difference(
            sourceRows.map(_rowKey).whereType<AiHistoryKey>().toSet(),
          ),
        );
      }
      final List<int> nextCsv;
      final List<Map<String, String>> expectedRows;
      final periods = {...snapshot._periods};
      switch (effectiveMutation) {
        case null:
        case _InstallGenerationBoundary():
          nextCsv = current;
          expectedRows = sourceRows;
        case AppendAiHistoryRow(:final row):
          final key = normalizeAiHistoryKey(
            row['date'] ?? '',
            row['type'] ?? '',
          );
          if (key == null ||
              snapshot.classifyKey(key.date, key.type) !=
                  AiHistoryKeyStatus.missing) {
            return AiHistoryCommitStatus.blocked;
          }
          if ((store.generationClock != null || policy != null) &&
              (store.generationClock == null ||
                  ticket == null ||
                  ticket._inputId == null ||
                  !ticket._matchesInput(await _eligibleInput(store, snapshot, key)))) {
            return AiHistoryCommitStatus.blocked;
          }
          if (ticket != null &&
              (ticket._area != area ||
                  ticket.key != key ||
                  ticket.managementId != marker?.managementId ||
                  ticket.generation > (marker?.generation ?? 0))) {
            return AiHistoryCommitStatus.blocked;
          }
          final text = utf8.decode(current);
          final header = _csvHeader(text);
          final requiredColumns =
              ticket == null
                  ? row.keys
                  : row.keys.where((name) => name != 'score' && name != 'memo');
          if (!header.toSet().containsAll(requiredColumns)) {
            return AiHistoryCommitStatus.blocked;
          }
          final cells = [
            for (final name in header)
              switch (name) {
                'date' => key.date,
                'type' => key.type,
                _ => row[name] ?? '',
              },
          ];
          final eol = text.split('\n').first.endsWith('\r') ? '\r\n' : '\n';
          final line = ListToCsvConverter(eol: eol).convert([cells]);
          nextCsv = [
            ...current,
            ...utf8.encode('${text.endsWith('\n') ? '' : eol}$line'),
          ];
          expectedRows = [...sourceRows, _parseRow(header, cells)];
          if (ticket?.period case final coverage?) periods[key] = coverage;
        case _ReplaceAiHistoryComment(:final comment):
          if (policy != null ||
              replacement == null ||
              replacement.managementId != marker?.managementId ||
              replacement.generation > (marker?.generation ?? 0) ||
              comment.trim().isEmpty ||
              comment.contains('\u0000')) {
            return AiHistoryCommitStatus.blocked;
          }
          final key = replacement.key;
          final row = _uniqueReplacementRow(snapshot, key);
          if (row == null ||
              _replacementFingerprint(row) != replacement._fingerprint) {
            return AiHistoryCommitStatus.blocked;
          }
          final index = sourceRows.indexWhere((row) => _rowKey(row) == key);
          expectedRows = [...sourceRows]
            ..[index] = {...sourceRows[index], 'comment': comment};
          nextCsv = _editCsvRecords(current, (record, cells, header) {
            if (_rowKey(_parseRow(header, cells)) != key) return record;
            return _replaceCsvCell(record, header.indexOf('comment'), comment);
          });
        case DeleteAiHistoryKeys(:final keys):
          final targets = <AiHistoryKey>{};
          for (final key in keys) {
            final normalized = normalizeAiHistoryKey(key.date, key.type);
            if (normalized == null) return AiHistoryCommitStatus.blocked;
            targets.add(normalized);
          }
          if (targets.isEmpty) return AiHistoryCommitStatus.blocked;
          if (deleted.containsAll(targets)) {
            return mutation is DeleteAiHistoryKey
                ? AiHistoryCommitStatus.blocked
                : AiHistoryCommitStatus.committed;
          }
          deleted.addAll(targets);
          periods.removeWhere((key, _) => targets.contains(key));
          ambiguous.removeAll(targets);
          expectedRows =
              sourceRows
                  .where((row) => !targets.contains(_rowKey(row)))
                  .toList();
          nextCsv = _filterCsvBytes(
            current,
            (cells, header) =>
                !targets.contains(_rowKey(_parseRow(header, cells))),
          );
        case DeleteAiHistoryKey():
          throw StateError('Single deletion must be normalized');
      }
      if (!_sameRows(_parseRows(utf8.decode(nextCsv)), expectedRows)) {
        return AiHistoryCommitStatus.failedBeforeReplacement;
      }

      var nextMarker = AiHistoryMarker(
        policyDigest: policy?.digest,
        managementId: marker?.managementId ?? id,
        generation: (marker?.generation ?? 0) + 1,
      );
      final nextState = utf8.encode(
        jsonEncode({
          'schemaVersion': policy == null ? 1 : 2,
          ..._markerJson(nextMarker),
          if (policy != null) 'generationPolicy': policy.toJson(),
          if (periods.isNotEmpty) 'periodCoverage': [
            for (final entry in periods.entries)
              {
                'end': entry.key.date,
                'type': entry.key.type,
                'start': entry.value.start,
                'days': entry.value.days,
              },
          ],
          'csvByteLength': nextCsv.length,
          'csvSha256': sha256.convert(nextCsv).toString(),
          'legacyAmbiguousKeys': [
            for (final key in ambiguous) {'date': key.date, 'type': key.type},
          ],
          'deletedKeys': [
            for (final key in deleted) {'date': key.date, 'type': key.type},
          ],
        }),
      );
      _ManagedState.fromJson(_decodeState(nextState));
      if (policy != null) {
        nextMarker = AiHistoryMarker(
          managementId: nextMarker.managementId,
          generation: nextMarker.generation,
          policyDigest: nextMarker.policyDigest,
          stateDigest: sha256.convert(nextState).toString(),
        );
      }

      Future<File> stage(String role, List<int> bytes) async {
        final file = _file('.ai-history-$id-$role');
        await file.create(exclusive: true);
        staged.add(file);
        await file.writeAsBytes(bytes, flush: true);
        if (!_sameBytes(await file.readAsBytes(), bytes)) {
          throw const FormatException('History candidate failed verification');
        }
        return file;
      }

      final oldCsvFile = oldCsv == null ? null : await stage('old.csv', oldCsv);
      final oldStateFile =
          oldState == null ? null : await stage('old.json', oldState);
      final nextCsvFile = await stage('next.csv', nextCsv);
      final nextStateFile = await stage('next.json', nextState);
      // Install from separate files so the verified candidates survive a partial replacement.
      final csvReplacement =
          _sameBytes(oldCsv, nextCsv)
              ? null
              : await stage('install.csv', nextCsv);
      final stateReplacement = await stage('install.json', nextState);
      final journalBytes = utf8.encode(
        jsonEncode({
          'schemaVersion': 1,
          'operationId': id,
          'operation': switch (mutation) {
            null => 'initialize',
            AppendAiHistoryRow() => 'append',
            _ReplaceAiHistoryComment() => 'replaceComment',
            _InstallGenerationBoundary() => 'generationBoundary',
            DeleteAiHistoryKey() || DeleteAiHistoryKeys() => 'delete',
          },
          'old': {
            'marker': marker == null ? null : _markerJson(marker),
            'csv': _describe(oldCsvFile, oldCsv),
            'state': _describe(oldStateFile, oldState),
          },
          'next': {
            'marker': _markerJson(nextMarker),
            'csv': _describe(nextCsvFile, nextCsv),
            'state': _describe(nextStateFile, nextState),
          },
        }),
      );
      final journalCandidate = await stage('pending.json', journalBytes);

      if (!await _matchesInputs(before, marker))
        return AiHistoryCommitStatus.blocked;
      if (authorization?.stop != null) return AiHistoryCommitStatus.blocked;
      publishingJournal = true;
      try {
        await journalCandidate.rename(_file(AiHistoryStore.pendingFile).path);
      } on FileSystemException {
        if ((await store._readFile(AiHistoryStore.pendingFile)).missing) {
          publishingJournal = false;
          return AiHistoryCommitStatus.failedBeforeReplacement;
        }
        return AiHistoryCommitStatus.recoveryRequired;
      }
      // Recheck the original inputs immediately before the replacements.
      final beforeReplacement = {
        ...before,
        AiHistoryStore.pendingFile: (
          bytes: journalBytes,
          missing: false,
          unreadable: false,
        ),
      };
      if (!await _matchesInputs(beforeReplacement, marker)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }

      if (authorization?.stop != null) {
        final rollback = await _AiHistoryRecovery(this).recover();
        journalCleared =
            rollback == AiHistoryCommitStatus.failedBeforeReplacement;
        return journalCleared
            ? AiHistoryCommitStatus.blocked
            : AiHistoryCommitStatus.recoveryRequired;
      }
      // Dispatch of the first managed replacement is the point of no return.
      // A withdrawal before dispatch rolls back the all-old journal above.
      // After dispatch, complete or recover the already-started transaction.
      if (initializes) await _writeVerifiedMarker(nextMarker);
      await csvReplacement?.rename(_file(AiHistoryStore.mainFile).path);
      await stateReplacement.rename(_file(AiHistoryStore.stateFile).path);
      if (!initializes) await _writeVerifiedMarker(nextMarker);

      if (!_sameBytes(
            (await store._readFile(AiHistoryStore.mainFile)).bytes,
            nextCsv,
          ) ||
          !_sameBytes(
            (await store._readFile(AiHistoryStore.stateFile)).bytes,
            nextState,
          ) ||
          !_sameMarker(await markers.read(), nextMarker)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }
      onVerified?.call(
        marker,
        nextMarker,
        replacement == null ? null : _HistoryJournal.parse(journalBytes),
        replacement == null
            ? null
            : _replacementFingerprint(
              expectedRows.singleWhere(
                (row) => _rowKey(row) == replacement.key,
              ),
            ),
      );
      final outcome = await _AiHistoryRecovery(this).finish(
        journalBytes,
        _HistoryVersion.fromState(nextMarker, nextCsv, nextState),
      );
      journalCleared = outcome == AiHistoryCommitStatus.committed;
      return outcome;
    } on Exception {
      return publishingJournal
          ? AiHistoryCommitStatus.recoveryRequired
          : AiHistoryCommitStatus.failedBeforeReplacement;
    } on ArgumentError {
      return publishingJournal
          ? AiHistoryCommitStatus.recoveryRequired
          : AiHistoryCommitStatus.failedBeforeReplacement;
    } finally {
      if (!publishingJournal || journalCleared) {
        for (final file in staged) {
          try {
            await file.delete();
          } on FileSystemException {
            // Installed files have been renamed; cleanup cannot affect the commit.
          }
        }
      }
    }
  }

  File _file(String name) => store.boundary.file(name);

  Future<Map<String, _FileRead>> _readInputs() async => {
    for (final filename in const [
      AiHistoryStore.mainFile,
      AiHistoryStore.stateFile,
      AiHistoryStore.pendingFile,
      AiHistoryStore.backupFile,
      AiHistoryStore.previousBackupFile,
    ])
      filename: await store._readFile(filename),
  };

  Future<bool> _matchesInputs(
    Map<String, _FileRead> expected,
    AiHistoryMarker? marker,
  ) async {
    for (final entry in expected.entries) {
      if (!_sameFileRead(entry.value, await store._readFile(entry.key)))
        return false;
    }
    return _sameMarker(await markers.read(), marker);
  }

  Future<void> _writeVerifiedMarker(AiHistoryMarker marker) async {
    await markers.write(marker);
    if (!_sameMarker(await markers.read(), marker)) {
      throw const FormatException('History marker failed verification');
    }
  }
}

Map<String, Object> _markerJson(AiHistoryMarker marker) => {
  'managementId': marker.managementId,
  'generation': marker.generation,
  if (marker.policyDigest != null) 'policyDigest': marker.policyDigest!,
  if (marker.stateDigest != null) 'stateDigest': marker.stateDigest!,
};

bool _sameMarker(AiHistoryMarker? a, AiHistoryMarker? b) =>
    a?.managementId == b?.managementId &&
    a?.generation == b?.generation &&
    a?.policyDigest == b?.policyDigest &&
    a?.stateDigest == b?.stateDigest;

String _operationId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

Map<String, dynamic> _decodeState(List<int> bytes) {
  final state = jsonDecode(utf8.decode(bytes));
  if (state is! Map<String, dynamic>)
    throw const FormatException('Invalid state');
  return state;
}

Map<String, Object>? _describe(File? file, List<int>? bytes) {
  if (file == null || bytes == null) return null;
  return {
    'file': file.uri.pathSegments.last,
    'byteLength': bytes.length,
    'sha256': sha256.convert(bytes).toString(),
  };
}

bool _sameBytes(List<int>? a, List<int>? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameRows(List<Map<String, String>> a, List<Map<String, String>> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].length != b[i].length ||
        a[i].entries.any((entry) => b[i][entry.key] != entry.value)) {
      return false;
    }
  }
  return true;
}

List<String> _csvHeader(String csv) =>
    const CsvToListConverter(
          eol: '\n',
          shouldParseNumbers: false,
          allowInvalid: false,
        )
        .convert(_normalizeSeparators(csv))
        .first
        .map((cell) => cell.toString().trim().toLowerCase())
        .toList();

Map<String, String>? _uniqueReplacementRow(
  AiHistorySnapshot snapshot,
  AiHistoryKey key,
) {
  if (snapshot.inspection.status != AiHistoryStatus.managed ||
      snapshot.classifyKey(key.date, key.type) != AiHistoryKeyStatus.saved) {
    return null;
  }
  final rows =
      snapshot.rows.where((row) => _rowKey(row) == key).take(2).toList();
  return rows.length == 1 ? rows.single : null;
}

String _replacementFingerprint(Map<String, String> row) {
  final columns = row.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final column in columns) [column, row[column]],
          ]),
        ),
      )
      .toString();
}

/// Replace only the requested field, retaining the original record separator.
String _replaceCsvCell(String record, int column, String value) {
  if (column < 0) throw const FormatException('Missing comment column');
  final encoded = ListToCsvConverter().convert([
    [value],
  ]);
  var start = 0;
  var cell = 0;
  var quoted = false;
  for (var i = 0; i <= record.length; i++) {
    final char = i == record.length ? null : record[i];
    if (char == '"') quoted = !quoted;
    if (quoted || ![',', '\r', '\n', null].contains(char)) continue;
    if (cell == column) {
      return record.replaceRange(start, i, encoded);
    }
    if (char != ',') break;
    cell++;
    start = i + 1;
  }
  throw const FormatException('Missing comment cell');
}

/// Copy retained records byte-for-byte, including each original separator.
List<int> _filterCsvBytes(
  List<int> bytes,
  bool Function(List<dynamic>, List<String>) retain,
) => _editCsvRecords(
  bytes,
  (record, cells, header) => retain(cells, header) ? record : '',
);

List<int> _editCsvRecords(
  List<int> bytes,
  String Function(String, List<dynamic>, List<String>) edit,
) {
  final hasBom =
      bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf;
  final text = utf8.decode(bytes);
  final header = _csvHeader(text);
  final output = StringBuffer();
  var start = 0;
  var quoted = false;
  var isHeader = true;

  void editRecord(int end) {
    final record = text.substring(start, end);
    if (isHeader || record.trim().isEmpty) {
      output.write(record);
    } else {
      final cells =
          const CsvToListConverter(
            eol: '\n',
            shouldParseNumbers: false,
            allowInvalid: false,
          ).convert(_normalizeSeparators(record)).single;
      output.write(edit(record, cells, header));
    }
    isHeader = false;
    start = end;
  }

  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (char == '"') quoted = !quoted;
    if (!quoted && char == '\n') editRecord(i + 1);
  }
  if (start < text.length) editRecord(text.length);
  return [
    if (hasBom) ...const [0xef, 0xbb, 0xbf],
    ...utf8.encode(output.toString()),
  ];
}
