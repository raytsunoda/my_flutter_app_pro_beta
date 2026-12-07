part of 'ai_history_store.dart';

class _AiHistoryRecovery {
  const _AiHistoryRecovery(this.writer);

  final AiHistoryWriter writer;

  Future<AiHistoryCommitStatus> recover() async {
    var verifiedCommit = false;
    try {
      final pending = await writer.store._readFile(AiHistoryStore.pendingFile);
      // Unpublished candidates are never used as evidence of an operation.
      if (pending.missing) {
        final inspection = await writer.store.inspectState(
          marker: await writer.markers.read(),
        );
        return switch (inspection.status) {
          AiHistoryStatus.newUser ||
          AiHistoryStatus.legacy ||
          AiHistoryStatus.managed => AiHistoryCommitStatus.noPendingOperation,
          _ => AiHistoryCommitStatus.recoveryRequired,
        };
      }
      final bytes = pending.bytes;
      if (bytes == null) return AiHistoryCommitStatus.recoveryRequired;
      final journal = _HistoryJournal.parse(bytes);
      final csv = _readableBytes(
        await writer.store._readFile(AiHistoryStore.mainFile),
      );
      final state = _readableBytes(
        await writer.store._readFile(AiHistoryStore.stateFile),
      );
      final marker = await writer.markers.read();

      final csvOld = _matchesArtifact(journal.old.csv, csv);
      final stateOld = _matchesArtifact(journal.old.state, state);
      final markerOld = _sameMarker(journal.old.marker, marker);
      final csvNext = _matchesArtifact(journal.next.csv, csv);
      final stateNext = _matchesArtifact(journal.next.state, state);
      final markerNext = _sameMarker(journal.next.marker, marker);
      if (!(csvOld || csvNext) ||
          !(stateOld || stateNext) ||
          !(markerOld || markerNext)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }

      final nextMarker = journal.next.marker!;
      if (csvNext && stateNext && markerNext) {
        final version = _HistoryVersion.fromState(nextMarker, csv!, state!);
        verifiedCommit = true;
        return finish(bytes, version);
      }

      // Only states reachable by the writer's replacement order are recoverable.
      final allOld = csvOld && stateOld && markerOld;
      final reachable =
          allOld ||
          (journal.initializes
              ? markerNext && (stateOld || csvNext)
              : csvNext && markerOld);
      if (!reachable) return AiHistoryCommitStatus.recoveryRequired;

      final oldCsv = await _verifiedSource(journal.old.csv, csv);
      final oldState = await _verifiedSource(journal.old.state, state);
      if (journal.initializes) {
        if (oldCsv != null) _parseRows(utf8.decode(oldCsv));
      } else {
        _HistoryVersion.fromState(journal.old.marker!, oldCsv!, oldState!);
      }
      final nextCsv = (await _verifiedSource(journal.next.csv, csv))!;
      final nextState = (await _verifiedSource(journal.next.state, state))!;
      final version = _HistoryVersion.fromState(nextMarker, nextCsv, nextState);
      if (!await _stillCurrent(bytes, csv, state, marker)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }

      if (allOld) {
        await _clearJournal(bytes, journal);
        return AiHistoryCommitStatus.failedBeforeReplacement;
      }

      if (!csvNext) await _install(AiHistoryStore.mainFile, nextCsv);
      if (!stateNext) await _install(AiHistoryStore.stateFile, nextState);
      if (!markerNext) await writer._writeVerifiedMarker(nextMarker);
      if (!await _stillCurrent(bytes, nextCsv, nextState, nextMarker)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }
      verifiedCommit = true;
      return finish(bytes, version);
    } on Exception {
      return verifiedCommit
          ? AiHistoryCommitStatus.committedPendingCleanup
          : AiHistoryCommitStatus.recoveryRequired;
    } on ArgumentError {
      return AiHistoryCommitStatus.recoveryRequired;
    }
  }

  Future<AiHistoryCommitStatus> finish(
    List<int> pending,
    _HistoryVersion version,
  ) async {
    try {
      final journal = _HistoryJournal.parse(pending);
      if (!await _stillCurrent(
        pending,
        version.csv,
        version.state,
        version.marker,
      )) {
        return AiHistoryCommitStatus.committedPendingCleanup;
      }
      await _updateRecoveryGenerations(version);
      await _clearJournal(pending, journal);
      return AiHistoryCommitStatus.committed;
    } on Exception {
      return AiHistoryCommitStatus.committedPendingCleanup;
    } on ArgumentError {
      return AiHistoryCommitStatus.committedPendingCleanup;
    }
  }

  Future<List<int>?> _verifiedSource(
    _HistoryArtifact? artifact,
    List<int>? live,
  ) async {
    if (artifact == null) return null;
    if (_matchesArtifact(artifact, live)) return live;
    final bytes = _readableBytes(await writer.store._readFile(artifact.name));
    if (!_matchesArtifact(artifact, bytes)) {
      throw const FormatException('History recovery candidate is unavailable');
    }
    return bytes;
  }

  Future<bool> _stillCurrent(
    List<int>? pending,
    List<int>? csv,
    List<int>? state,
    AiHistoryMarker? marker,
  ) async =>
      _sameBytes(
        _readableBytes(
          await writer.store._readFile(AiHistoryStore.pendingFile),
        ),
        pending,
      ) &&
      _sameBytes(
        _readableBytes(await writer.store._readFile(AiHistoryStore.mainFile)),
        csv,
      ) &&
      _sameBytes(
        _readableBytes(await writer.store._readFile(AiHistoryStore.stateFile)),
        state,
      ) &&
      _sameMarker(await writer.markers.read(), marker);

  Future<void> _install(String filename, List<int> bytes) async {
    final temp = writer._file('.ai-history-${_operationId()}-recovery');
    try {
      await _writeVerifiedRecoveryFile(temp, bytes);
      await temp.rename(writer._file(filename).path);
    } finally {
      await _removeIfPresent(temp);
    }
  }

  Future<void> _clearJournal(
    List<int> expected,
    _HistoryJournal journal,
  ) async {
    final file = writer._file(AiHistoryStore.pendingFile);
    if (!_sameBytes(await file.readAsBytes(), expected)) {
      throw const FormatException('History journal changed');
    }
    await file.delete();
    // After journal removal cleanup is best effort. Never delete unverified artifacts.
    for (final artifact in [
      journal.old.csv,
      journal.old.state,
      journal.next.csv,
      journal.next.state,
      journal.next.csv!.withName('.ai-history-${journal.id}-install.csv'),
      journal.next.state!.withName('.ai-history-${journal.id}-install.json'),
    ]) {
      if (artifact == null) continue;
      try {
        final file = writer._file(artifact.name);
        if (_matchesArtifact(artifact, await file.readAsBytes()))
          await file.delete();
      } on FileSystemException {
        // Missing artifacts or cleanup failures do not change the confirmed outcome.
      }
    }
  }

  Future<void> _updateRecoveryGenerations(_HistoryVersion version) async {
    final marker = version.marker;
    final prefix = 'ai_history_recovery_${marker.managementId}_';
    final destination = Directory(
      '${writer.store.directory.path}/$prefix${marker.generation}',
    );
    final destinationType = await FileSystemEntity.type(
      destination.path,
      followLinks: false,
    );
    if (destinationType == FileSystemEntityType.notFound) {
      final boundary = writer.store.boundary;
      boundary.checkDirectory(writer.store.directory.path);
      final stage = await writer.store.directory.createTemp(
        '.ai-history-backup-',
      );
      try {
        await _writeVerifiedRecoveryFile(
          boundary.file('${p.basename(stage.path)}/history.csv'),
          version.csv,
        );
        await _writeVerifiedRecoveryFile(
          boundary.file('${p.basename(stage.path)}/state.json'),
          version.state,
        );
        final verified = await _readRecoveryGeneration(stage, boundary);
        if (!_sameVersion(verified, version)) {
          throw const FormatException(
            'Recovery generation failed verification',
          );
        }
        await boundary.publishDirectory(stage, destination.path);
      } finally {
        try {
          if (await stage.exists()) await boundary.removeDirectory(stage);
        } on FileSystemException {
          // Leave unexpected staging contents untouched.
        }
      }
    }
    if (await FileSystemEntity.type(destination.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FormatException('Invalid recovery destination');
    }
    if (!_sameVersion(
      await _readRecoveryGeneration(destination, writer.store.boundary),
      version,
    )) {
      throw const FormatException(
        'Recovery generation differs from committed history',
      );
    }

    // The original legacy backups may contain the only copy of some comments.
    // Rotate only verified managed bundles, and only after publishing the new one.
    final older = <({Directory directory, _HistoryVersion version})>[];
    await for (final entity in writer.store.boundary
        .checkDirectory(writer.store.directory.path)
        .list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name =
          entity.uri.pathSegments.where((segment) => segment.isNotEmpty).last;
      if (!name.startsWith(prefix)) continue;
      final generation = int.tryParse(name.substring(prefix.length));
      if (generation == null || generation >= marker.generation) continue;
      try {
        final candidate = await _readRecoveryGeneration(
          entity,
          writer.store.boundary,
        );
        if (name == '$prefix$generation' &&
            candidate.marker.managementId == marker.managementId &&
            candidate.marker.generation == generation) {
          older.add((directory: entity, version: candidate));
        }
      } on Exception {
        // An unknown or damaged generation is left unchanged.
      } on ArgumentError {
        // A malformed CSV in an older generation is left unchanged.
      }
    }
    older.sort(
      (a, b) =>
          b.version.marker.generation.compareTo(a.version.marker.generation),
    );
    if (older.isEmpty) return;
    final retained = older.first.directory.path;
    final nonEmptyIndex = older.indexWhere((entry) => entry.version.hasRows);
    final keepNonEmpty =
        version.hasRows || nonEmptyIndex < 0
            ? null
            : older[nonEmptyIndex].directory.path;
    for (final entry in older.skip(1)) {
      if (entry.directory.path != retained &&
          entry.directory.path != keepNonEmpty) {
        await writer.store.boundary.removeDirectory(entry.directory);
      }
    }
  }
}

Future<void> _writeVerifiedRecoveryFile(File file, List<int> bytes) async {
  await file.create(exclusive: true);
  await file.writeAsBytes(bytes, flush: true);
  if (!_sameBytes(await file.readAsBytes(), bytes)) {
    throw const FormatException('Recovery file failed verification');
  }
}

Future<void> _removeIfPresent(
  FileSystemEntity entity, {
  bool recursive = false,
}) async {
  try {
    if (await entity.exists()) await entity.delete(recursive: recursive);
  } on FileSystemException {
    // Leave interrupted staging artifacts for inspection.
  }
}

Future<_HistoryVersion> _readRecoveryGeneration(
  Directory directory,
  DataFileBoundary boundary,
) async {
  directory = boundary.checkDirectory(directory.path);
  final name = directory.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final files = <String, File>{};
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is! File)
      throw const FormatException('Unexpected recovery entry');
    final filename = entity.uri.pathSegments.last;
    files[filename] = boundary.file('$name/$filename');
  }
  if (files.length != 2 ||
      !files.containsKey('history.csv') ||
      !files.containsKey('state.json')) {
    throw const FormatException('Invalid recovery generation layout');
  }
  final state = await files['state.json']!.readAsBytes();
  final metadata = _ManagedState.fromJson(_decodeState(state));
  return _HistoryVersion.fromState(
    AiHistoryMarker(
      managementId: metadata.managementId,
      generation: metadata.generation,
      policyDigest: metadata.boundary?.digest,
      stateDigest:
          metadata.boundary == null ? null : sha256.convert(state).toString(),
    ),
    await files['history.csv']!.readAsBytes(),
    state,
  );
}

class _HistoryVersion {
  _HistoryVersion.fromState(this.marker, this.csv, this.state)
    : hasRows = _parseRows(utf8.decode(csv)).isNotEmpty {
    final json = _decodeState(state);
    final metadata = _ManagedState.fromJson(json);
    if (json['schemaVersion'] is! int ||
        json['schemaVersion'] != (metadata.boundary == null ? 1 : 2) ||
        marker.managementId != metadata.managementId ||
        marker.generation != metadata.generation ||
        marker.policyDigest != metadata.boundary?.digest ||
        marker.stateDigest !=
            (metadata.boundary == null
                ? null
                : sha256.convert(state).toString()) ||
        csv.length != metadata.csvByteLength ||
        sha256.convert(csv).toString() != metadata.csvSha256) {
      throw const FormatException('Inconsistent history recovery generation');
    }
  }

  final AiHistoryMarker marker;
  final List<int> csv;
  final List<int> state;
  final bool hasRows;
}

bool _sameVersion(_HistoryVersion a, _HistoryVersion b) =>
    _sameMarker(a.marker, b.marker) &&
    _sameBytes(a.csv, b.csv) &&
    _sameBytes(a.state, b.state);

List<int>? _readableBytes(_FileRead file) {
  if (file.unreadable)
    throw const FileSystemException('Unreadable history source');
  return file.bytes;
}

class _HistoryArtifact {
  const _HistoryArtifact(this.name, this.byteLength, this.digest);

  final String name;
  final int byteLength;
  final String digest;

  _HistoryArtifact withName(String name) =>
      _HistoryArtifact(name, byteLength, digest);

  static _HistoryArtifact? read(Object? value, String expectedName) {
    if (value == null) return null;
    if (value is! Map<String, dynamic> || value['file'] != expectedName) {
      throw const FormatException('Invalid history candidate reference');
    }
    return _HistoryArtifact(
      expectedName,
      _requireInt(value['byteLength'], minimum: 0),
      _requireDigest(value['sha256']),
    );
  }
}

bool _matchesArtifact(_HistoryArtifact? artifact, List<int>? bytes) {
  if (artifact == null || bytes == null)
    return artifact == null && bytes == null;
  return bytes.length == artifact.byteLength &&
      sha256.convert(bytes).toString() == artifact.digest;
}

class _JournalSide {
  _JournalSide.read(Object? value, String id, String side) {
    if (value is! Map<String, dynamic>)
      throw const FormatException('Invalid journal side');
    csv = _HistoryArtifact.read(value['csv'], '.ai-history-$id-$side.csv');
    state = _HistoryArtifact.read(value['state'], '.ai-history-$id-$side.json');
    final candidate = value['marker'];
    if (candidate == null) {
      marker = null;
    } else if (candidate is Map<String, dynamic>) {
      marker = AiHistoryMarker(
        managementId: _requireId(candidate['managementId']),
        generation: _requireInt(candidate['generation'], minimum: 1),
        policyDigest:
            candidate['policyDigest'] == null
                ? null
                : _requireDigest(candidate['policyDigest']),
        stateDigest:
            candidate['stateDigest'] == null
                ? null
                : _requireDigest(candidate['stateDigest']),
      );
    } else {
      throw const FormatException('Invalid recovery marker');
    }
  }

  late final _HistoryArtifact? csv;
  late final _HistoryArtifact? state;
  late final AiHistoryMarker? marker;
}

class _HistoryJournal {
  _HistoryJournal.parse(List<int> bytes) {
    final json = _decodeState(bytes);
    final operation = json['operation'];
    id = _requireId(json['operationId']);
    if (json['schemaVersion'] is! int ||
        json['schemaVersion'] != 1 ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
        !const {
          'initialize',
          'append',
          'delete',
          'replaceComment',
          'generationBoundary',
        }.contains(operation)) {
      throw const FormatException('Unrecognized history operation');
    }
    initializes = operation == 'initialize';
    replacesComment = operation == 'replaceComment';
    old = _JournalSide.read(json['old'], id, 'old');
    next = _JournalSide.read(json['next'], id, 'next');
    final marker = next.marker;
    final oldMarker = old.marker;
    if (next.csv == null ||
        next.state == null ||
        marker == null ||
        (initializes
            ? oldMarker != null ||
                old.state != null ||
                marker.managementId != id ||
                marker.generation != 1
            : oldMarker == null ||
                old.csv == null ||
                old.state == null ||
                marker.managementId != oldMarker.managementId ||
                marker.generation != oldMarker.generation + 1)) {
      throw const FormatException('Invalid history generation transition');
    }
  }

  late final String id;
  late final bool initializes;
  late final bool replacesComment;
  late final _JournalSide old;
  late final _JournalSide next;
}
