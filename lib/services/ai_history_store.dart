import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' show IsolateNameServer, RootIsolateToken;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:csv/csv.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;

import 'data_file_boundary.dart';

import 'ai_consent.dart';

part 'ai_history_writer.dart';
part 'ai_history_recovery.dart';
part 'ai_history_coordinator.dart';
part 'daily_ai_deletion.dart';
part 'ai_history_reader.dart';
part 'ai_generation_policy.dart';

enum AiHistoryStatus {
  newUser,
  legacy,
  managed,
  stateMissing,
  stateCorrupt,
  stateUnreadable,
  unsupportedSchema,
  markerMismatch,
  generationMismatch,
  csvLengthMismatch,
  csvDigestMismatch,
  pendingOperation,
  snapshotChanged,
  mainMissing,
  mainCorrupt,
  mainUnreadable,
}

enum AiInputEvidenceStatus { absent, verified, unverified }

enum AiHistorySourceStatus { missing, valid, corrupt, unreadable }

enum AiHistoryKeyStatus { saved, missing, legacyBackupOnly, deleted, blocked }

typedef AiHistoryKey = ({String date, String type});

/// Matches history keys without moving legacy dates to a week or month boundary.
AiHistoryKey? normalizeAiHistoryKey(String date, String type) {
  final parts = RegExp(
    r'^(\d{4})([/\-])(\d{1,2})\2(\d{1,2})$',
  ).firstMatch(date.trim());
  final kind = type.trim().toLowerCase();
  if (parts == null || !const {'daily', 'weekly', 'monthly'}.contains(kind)) {
    return null;
  }
  final year = int.parse(parts[1]!);
  final month = int.parse(parts[3]!);
  final day = int.parse(parts[4]!);
  final parsed = DateTime.utc(year, month, day);
  if (year == 0 ||
      parsed.year != year ||
      parsed.month != month ||
      parsed.day != day) {
    return null;
  }
  return (
    date:
        '${parts[1]}/${parts[3]!.padLeft(2, '0')}/${parts[4]!.padLeft(2, '0')}',
    type: kind,
  );
}

/// Witness read from independent local settings by the future writer/reader.
class AiHistoryMarker {
  const AiHistoryMarker({
    required this.managementId,
    required this.generation,
    this.policyDigest,
    this.stateDigest,
  });

  final String managementId;
  final int generation;
  final String? policyDigest;
  final String? stateDigest;
}

class AiHistoryInspection {
  const AiHistoryInspection._({
    required this.status,
    required this.main,
    required this.backup,
    required this.previousBackup,
    required this.generation,
    required this.managementId,
  });

  final AiHistoryStatus status;
  final AiHistorySourceStatus main;
  final AiHistorySourceStatus backup;
  final AiHistorySourceStatus previousBackup;

  /// Available only after the managed history and its witness agree.
  final int? generation;
  final String? managementId;
}

class AiHistorySnapshot {
  AiHistorySnapshot._(
    this.inspection, {
    List<Map<String, String>> rows = const [],
    Set<AiHistoryKey> deletedKeys = const {},
    Set<AiHistoryKey> backupKeys = const {},
    _GenerationBoundary? generationBoundary,
    Map<AiHistoryKey, AiPeriodCoverage> periods = const {},
  }) : rows = List.unmodifiable(rows),
       _generationBoundary = generationBoundary,
       _periods = periods,
       _deletedKeys = deletedKeys,
       _backupKeys = backupKeys,
       _activeKeys = rows.map(_rowKey).toSet();

  final AiHistoryInspection inspection;

  /// Eligible rows in original order, including duplicate rows and extra columns.
  final List<Map<String, String>> rows;
  final _GenerationBoundary? _generationBoundary;
  final Map<AiHistoryKey, AiPeriodCoverage> _periods;
  bool get hasGenerationBoundary => _generationBoundary != null;
  bool get generationBoundaryBlocked => _generationBoundary?.futureConflict ?? false;

  /// A missing input proof is expected before the first native entry.
  Future<AiInputEvidenceStatus> inspectInputEvidence(AiHistoryStore store) async {
    if (!(await store._readFile(_pendingInputEvidenceFile)).missing) {
      return AiInputEvidenceStatus.unverified;
    }
    if ((await store._readFile(_inputEvidenceFile)).missing) {
      return AiInputEvidenceStatus.absent;
    }
    final daily = (await store._readFile(DailyAiDeletionService.dailyFile)).bytes;
    return await _readInputEvidence(store, this, daily) == null
        ? AiInputEvidenceStatus.unverified
        : AiInputEvidenceStatus.verified;
  }
  final Set<AiHistoryKey> _deletedKeys;
  final Set<AiHistoryKey> _backupKeys;
  final Set<AiHistoryKey?> _activeKeys;

  AiHistoryKeyStatus classifyKey(String date, String type) {
    final key = normalizeAiHistoryKey(date, type);
    if (key == null) return AiHistoryKeyStatus.blocked;
    switch (inspection.status) {
      case AiHistoryStatus.managed:
        if (_deletedKeys.contains(key)) return AiHistoryKeyStatus.deleted;
        if (_activeKeys.contains(key)) return AiHistoryKeyStatus.saved;
        return _backupKeys.contains(key)
            ? AiHistoryKeyStatus.legacyBackupOnly
            : AiHistoryKeyStatus.missing;
      case AiHistoryStatus.legacy:
        if (_activeKeys.contains(key)) return AiHistoryKeyStatus.saved;
        if (_backupKeys.contains(key))
          return AiHistoryKeyStatus.legacyBackupOnly;
        if (_isUncertain(inspection.backup) ||
            _isUncertain(inspection.previousBackup)) {
          return AiHistoryKeyStatus.blocked;
        }
        return AiHistoryKeyStatus.missing;
      case AiHistoryStatus.newUser:
        return AiHistoryKeyStatus.missing;
      default:
        return AiHistoryKeyStatus.blocked;
    }
  }
}

bool _isUncertain(AiHistorySourceStatus status) =>
    status == AiHistorySourceStatus.corrupt ||
    status == AiHistorySourceStatus.unreadable;

AiHistoryKey? _rowKey(Map<String, String> row) =>
    normalizeAiHistoryKey(row['date']!, row['type']!);

/// Independent read-only basis for AI history. Never initializes or repairs it.
class AiHistoryStore {
  AiHistoryStore(
    this.directory, {
    this.generationClock,
    this.verifiedFreshInstallation = false,
    this.allowFirstDayArming = false,
    this.allowGeneratedWrites = true,
  }) : boundary = DataFileBoundary(directory);

  final DateTime Function()? generationClock;
  final bool verifiedFreshInstallation;
  final bool allowFirstDayArming;
  bool _firstDayArmAttempted = false;
  final bool allowGeneratedWrites;

  final DataFileBoundary boundary;

  static const mainFile = 'ai_comment_log.csv';
  static const backupFile = 'ai_comment_log_backup.csv';
  static const previousBackupFile = 'ai_comment_log_backup_prev.csv';
  static const stateFile = 'ai_comment_log_state.json';
  static const pendingFile = 'ai_comment_log_pending.json';

  final Directory directory;

  Future<AiHistoryInspection> inspectState({AiHistoryMarker? marker}) async =>
      (await readSnapshot(marker: marker)).inspection;

  Future<AiHistorySnapshot> readSnapshot({
    AiHistoryMarker? marker,
    bool managedOnly = false,
  }) async {
    final pending = await _readFile(pendingFile);
    final state = await _readFile(stateFile);
    final main = await _readCsv(mainFile);
    const _CsvRead omitted = (
      status: AiHistorySourceStatus.missing,
      bytes: null,
      rows: [],
    );
    final backup = managedOnly ? omitted : await _readCsv(backupFile);
    final previous = managedOnly ? omitted : await _readCsv(previousBackupFile);

    AiHistorySnapshot result(
      AiHistoryStatus status, {
      int? generation,
      String? managementId,
      List<Map<String, String>> rows = const [],
      Set<AiHistoryKey> deletedKeys = const {},
      Set<AiHistoryKey> backupKeys = const {},
      _GenerationBoundary? generationBoundary,
      Map<AiHistoryKey, AiPeriodCoverage> periods = const {},
    }) => AiHistorySnapshot._(
      AiHistoryInspection._(
        status: status,
        main: main.status,
        backup: backup.status,
        previousBackup: previous.status,
        generation: generation,
        managementId: managementId,
      ),
      rows: rows,
      deletedKeys: deletedKeys,
      backupKeys: backupKeys,
      generationBoundary: generationBoundary,
      periods: periods,
    );

    // Display can read a fully confirmed new side even if cleanup is pending.
    // Mutation and recovery callers keep using the stricter default.
    if (!pending.missing) {
      if (!managedOnly ||
          pending.bytes == null ||
          !_verifiedPendingDisplay(
            pending.bytes!,
            main.bytes,
            state.bytes,
            marker,
          )) {
        return result(AiHistoryStatus.pendingOperation);
      }
    }
    if (!_sameFileRead(state, await _readFile(stateFile)) ||
        !_sameFileRead(pending, await _readFile(pendingFile))) {
      return result(AiHistoryStatus.snapshotChanged);
    }
    if (state.unreadable) return result(AiHistoryStatus.stateUnreadable);
    if (state.missing) {
      if (marker != null) return result(AiHistoryStatus.stateMissing);
      if (main.status == AiHistorySourceStatus.missing &&
          backup.status == AiHistorySourceStatus.missing &&
          previous.status == AiHistorySourceStatus.missing) {
        return result(AiHistoryStatus.newUser);
      }
      final issue = _mainIssue(main.status);
      if (issue != null) return result(issue);
      return result(
        AiHistoryStatus.legacy,
        rows: main.rows,
        backupKeys: {
          ...backup.rows.map(_rowKey).whereType<AiHistoryKey>(),
          ...previous.rows.map(_rowKey).whereType<AiHistoryKey>(),
        },
      );
    }

    final _ManagedState managed;
    try {
      final json = jsonDecode(utf8.decode(state.bytes!));
      if (json is! Map<String, dynamic> ||
          json['schemaVersion'] is! int ||
          (json['schemaVersion'] as int) < 1) {
        return result(AiHistoryStatus.stateCorrupt);
      }
      if (json['schemaVersion'] != 1 && json['schemaVersion'] != 2) {
        return result(AiHistoryStatus.unsupportedSchema);
      }
      managed = _ManagedState.fromJson(json);
      if ((json['schemaVersion'] == 2) != (managed.boundary != null)) {
        return result(AiHistoryStatus.stateCorrupt);
      }
    } on FormatException {
      return result(AiHistoryStatus.stateCorrupt);
    }

    if (marker == null ||
        marker.managementId != managed.managementId ||
        marker.generation < 1 ||
        marker.policyDigest != managed.boundary?.digest ||
        marker.stateDigest !=
            (managed.boundary == null
                ? null
                : sha256.convert(state.bytes!).toString())) {
      return result(AiHistoryStatus.markerMismatch);
    }
    if (marker.generation != managed.generation) {
      return result(AiHistoryStatus.generationMismatch);
    }
    final issue = _mainIssue(main.status);
    if (issue != null) return result(issue);
    final bytes = main.bytes!;
    if (bytes.length != managed.csvByteLength) {
      return result(AiHistoryStatus.csvLengthMismatch);
    }
    if (sha256.convert(bytes).toString() != managed.csvSha256) {
      return result(AiHistoryStatus.csvDigestMismatch);
    }

    return result(
      AiHistoryStatus.managed,
      generation: managed.generation,
      managementId: managed.managementId,
      rows:
          main.rows
              .where((row) => !managed.deletedKeys.contains(_rowKey(row)))
              .toList(),
      deletedKeys: managed.deletedKeys,
      backupKeys: managed.legacyAmbiguousKeys,
      generationBoundary: managed.boundary,
      periods: managed.periods,
    );
  }

  Future<_FileRead> _readFile(String filename) async {
    try {
      return (
        bytes: await boundary.file(filename).readAsBytes(),
        missing: false,
        unreadable: false,
      );
    } on PathNotFoundException {
      return (bytes: null, missing: true, unreadable: false);
    } on FileSystemException {
      return (bytes: null, missing: false, unreadable: true);
    }
  }

  Future<_CsvRead> _readCsv(String filename) async {
    final file = await _readFile(filename);
    if (file.missing)
      return (
        status: AiHistorySourceStatus.missing,
        bytes: null,
        rows: const <Map<String, String>>[],
      );
    if (file.unreadable)
      return (
        status: AiHistorySourceStatus.unreadable,
        bytes: null,
        rows: const <Map<String, String>>[],
      );
    try {
      final bytes = file.bytes!;
      return (
        status: AiHistorySourceStatus.valid,
        bytes: bytes,
        rows: _parseRows(utf8.decode(bytes)),
      );
    } on FormatException {
      return (
        status: AiHistorySourceStatus.corrupt,
        bytes: null,
        rows: const <Map<String, String>>[],
      );
    } on ArgumentError {
      // csv reports multiple parser errors as ArgumentError.
      return (
        status: AiHistorySourceStatus.corrupt,
        bytes: null,
        rows: const <Map<String, String>>[],
      );
    }
  }
}

typedef _FileRead = ({List<int>? bytes, bool missing, bool unreadable});
bool _sameFileRead(_FileRead first, _FileRead second) {
  if (first.missing != second.missing ||
      first.unreadable != second.unreadable) {
    return false;
  }
  final firstBytes = first.bytes;
  final secondBytes = second.bytes;
  if (firstBytes == null || secondBytes == null)
    return firstBytes == secondBytes;
  if (firstBytes.length != secondBytes.length) return false;
  for (var i = 0; i < firstBytes.length; i++) {
    if (firstBytes[i] != secondBytes[i]) return false;
  }
  return true;
}

typedef _CsvRead =
    ({
      AiHistorySourceStatus status,
      List<int>? bytes,
      List<Map<String, String>> rows,
    });

AiHistoryStatus? _mainIssue(AiHistorySourceStatus status) => switch (status) {
  AiHistorySourceStatus.valid => null,
  AiHistorySourceStatus.missing => AiHistoryStatus.mainMissing,
  AiHistorySourceStatus.corrupt => AiHistoryStatus.mainCorrupt,
  AiHistorySourceStatus.unreadable => AiHistoryStatus.mainUnreadable,
};

List<Map<String, String>> _parseRows(String csv) {
  final records = const CsvToListConverter(
    eol: '\n',
    shouldParseNumbers: false,
    allowInvalid: false,
  ).convert(_normalizeSeparators(csv));
  if (records.isEmpty) throw const FormatException('Missing history header');
  final headers =
      records.first
          .map((cell) => cell.toString().trim().toLowerCase())
          .toList();
  final names = headers.toSet();
  if (names.length != headers.length ||
      names.contains('') ||
      !names.containsAll(['date', 'type', 'comment'])) {
    throw const FormatException('Invalid history header');
  }

  return [
    for (final cells in records.skip(1))
      if (cells.any((cell) => cell.toString().trim().isNotEmpty))
        _parseRow(headers, cells),
  ];
}

Map<String, String> _parseRow(List<String> headers, List<dynamic> cells) {
  if (cells.length > headers.length)
    throw const FormatException('Extra CSV cells');
  final row = {
    for (var i = 0; i < headers.length; i++)
      headers[i]: i < cells.length ? cells[i].toString() : '',
  };
  if (_rowKey(row) == null) throw const FormatException('Invalid history key');
  return Map.unmodifiable(row);
}

/// Normalize only record boundaries. Quoted text keeps its original newlines.
String _normalizeSeparators(String csv) {
  final output = StringBuffer();
  var quoted = false;
  for (var i = csv.startsWith('\uFEFF') ? 1 : 0; i < csv.length; i++) {
    final char = csv[i];
    if (char == '"') quoted = !quoted; // An escaped pair toggles twice.
    if (!quoted && char == '\r' && i + 1 < csv.length && csv[i + 1] == '\n') {
      continue;
    }
    output.write(char);
  }
  if (quoted) throw const FormatException('Unclosed CSV field');
  return output.toString();
}

class _ManagedState {
  _ManagedState.fromJson(Map<String, dynamic> json)
    : managementId = _requireId(json['managementId']),
      generation = _requireInt(json['generation'], minimum: 1),
      csvByteLength = _requireInt(json['csvByteLength'], minimum: 0),
      csvSha256 = _requireDigest(json['csvSha256']),
      deletedKeys = _parseDeletedKeys(json['deletedKeys']),
      periods = _parsePeriodCoverage(json['periodCoverage']),
      legacyAmbiguousKeys =
          json.containsKey('legacyAmbiguousKeys')
              ? _parseDeletedKeys(json['legacyAmbiguousKeys'])
              : const {},
      boundary =
          json.containsKey('generationPolicy')
              ? _GenerationBoundary.parse(
                json['generationPolicy'],
                _requireInt(json['generation'], minimum: 1),
              )
              : null;

  final _GenerationBoundary? boundary;
  final String managementId;
  final int generation;
  final int csvByteLength;
  final String csvSha256;
  final Set<AiHistoryKey> deletedKeys;
  final Map<AiHistoryKey, AiPeriodCoverage> periods;
  final Set<AiHistoryKey> legacyAmbiguousKeys;
}

Map<AiHistoryKey, AiPeriodCoverage> _parsePeriodCoverage(Object? value) {
  final result = <AiHistoryKey, AiPeriodCoverage>{};
  final duplicated = <AiHistoryKey>{};
  if (value is! List) return result;
  for (final item in value) {
    if (item is! Map || item['end'] is! String || item['type'] is! String ||
        item['start'] is! String || item['days'] is! int) continue;
    final key = normalizeAiHistoryKey(item['end'], item['type']);
    final String start = item['start'];
    final int days = item['days'];
    if (key == null || key.type == 'daily' || key.date != item['end'] ||
        normalizeAiHistoryKey(start, 'daily')?.date != start ||
        start.compareTo(_civilDay(_generationPeriodStart(key))) < 0 ||
        start.compareTo(key.date) > 0 || days < 1) continue;
    final end = DateTime.parse("${key.date.replaceAll('/', '-')}T00:00:00Z");
    if (key.type == 'weekly' && end.weekday != DateTime.sunday ||
        key.type == 'monthly' && end.day != DateTime.utc(end.year, end.month + 1, 0).day) {
      continue;
    }
    final maxDays = end
        .difference(DateTime.parse("${start.replaceAll('/', '-')}T00:00:00Z")).inDays + 1;
    if (days > maxDays) continue;
    if (result.containsKey(key)) duplicated.add(key);
    result[key] = (start: start, end: key.date, days: days);
  }
  result.removeWhere((key, _) => duplicated.contains(key));
  return result;
}

String _requireId(Object? value) {
  if (value is! String || !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(value)) {
    throw const FormatException('Invalid history management ID');
  }
  return value;
}

int _requireInt(Object? value, {required int minimum}) {
  if (value is! int || value < minimum) {
    throw const FormatException('Invalid history metadata number');
  }
  return value;
}

String _requireDigest(Object? value) {
  if (value is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
    throw const FormatException('Invalid history digest');
  }
  return value;
}

Set<AiHistoryKey> _parseDeletedKeys(Object? value) {
  if (value is! List<dynamic>)
    throw const FormatException('Invalid deleted keys');
  final keys = <AiHistoryKey>{};
  for (final item in value) {
    if (item is! Map<String, dynamic> ||
        item['date'] is! String ||
        item['type'] is! String) {
      throw const FormatException('Invalid deleted key');
    }
    final key = normalizeAiHistoryKey(
      item['date'] as String,
      item['type'] as String,
    );
    if (key == null || !keys.add(key))
      throw const FormatException('Invalid or duplicate deleted key');
  }
  return keys;
}
