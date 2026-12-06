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

enum AiHistoryCommitStatus {
  committed,
  committedPendingCleanup,
  noPendingOperation,
  blocked,
  failedBeforeReplacement,
  recoveryRequired,
}

/// Managed writer. All public operations share a coordinator per directory.
class AiHistoryWriter {
  const AiHistoryWriter(this.store, this.markers);

  final AiHistoryStore store;
  final AiHistoryMarkerStore markers;

  static const _header =
      'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo\n';

  /// Claim the directory on the root isolate before starting workers.
  /// False means this isolate routes to the existing owner.
  Future<bool> bindWriteOwner() async =>
      (await _HistoryCoordinator.resolve(this)).local != null;

  Future<AiHistoryCommitStatus> initialize() =>
      _dispatch(const _HistoryRequest(_HistoryOperation.initialize));

  Future<AiHistoryCommitStatus> recoverPendingCommit() =>
      _dispatch(const _HistoryRequest(_HistoryOperation.recover));

  Future<AiHistoryCommitStatus> commitMutation(AiHistoryMutation mutation) =>
      _dispatch(_HistoryRequest(_HistoryOperation.mutate, mutation: mutation));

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

  Future<T> _dispatch<T>(_HistoryRequest request) async {
    final endpoint = await _HistoryCoordinator.resolve(this);
    return (await endpoint.run(this, request)) as T;
  }

  Future<AiHistoryCommitStatus> _commit(
    AiHistoryMutation? mutation, {
    AiHistoryGenerationTicket? ticket,
    required String area,
  }) async {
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

      final oldCsv = before[AiHistoryStore.mainFile]!.bytes;
      final oldState = before[AiHistoryStore.stateFile]!.bytes;
      final id = _operationId();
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
      switch (effectiveMutation) {
        case null:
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

      final nextMarker = AiHistoryMarker(
        managementId: marker?.managementId ?? id,
        generation: (marker?.generation ?? 0) + 1,
      );
      final nextState = utf8.encode(
        jsonEncode({
          'schemaVersion': 1,
          ..._markerJson(nextMarker),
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
};

bool _sameMarker(AiHistoryMarker? a, AiHistoryMarker? b) =>
    a?.managementId == b?.managementId && a?.generation == b?.generation;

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

/// Copy retained records byte-for-byte, including each original separator.
List<int> _filterCsvBytes(
  List<int> bytes,
  bool Function(List<dynamic>, List<String>) retain,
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

  void copyUnlessTarget(int end) {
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
      if (retain(cells, header)) output.write(record);
    }
    isHeader = false;
    start = end;
  }

  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (char == '"') quoted = !quoted;
    if (!quoted && char == '\n') copyUnlessTarget(i + 1);
  }
  if (start < text.length) copyUnlessTarget(text.length);
  return [
    if (hasBom) ...const [0xef, 0xbb, 0xbf],
    ...utf8.encode(output.toString()),
  ];
}
