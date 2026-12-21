part of 'ai_history_store.dart';

/// Rejected generation is distinct from a failed HTTP or history write.
enum AiGenerationEligibility { allowed, saved, held, notReady, unavailable }

const _inputEvidenceFile = 'ai_comment_log_input_evidence.json';
const _pendingInputEvidenceFile = 'ai_comment_log_input_evidence_pending';
const _firstDayInputFile = 'ai_comment_log_input_evidence_first_day';

typedef AiPeriodCoverage = ({String start, String end, int days});

String _civilDay(DateTime time) =>
    '${time.year.toString().padLeft(4, '0')}/'
    '${time.month.toString().padLeft(2, '0')}/'
    '${time.day.toString().padLeft(2, '0')}';

class _GenerationBoundary {
  const _GenerationBoundary(
    this.day,
    this.generation,
    this.futureConflict,
    this.fresh,
  );

  factory _GenerationBoundary.parse(Object? value, int generation) {
    if (value is! Map<String, dynamic> ||
        value['version'] != 1 ||
        value['futureConflict'] is! bool ||
        value['fresh'] is! bool) {
      throw const FormatException('Invalid AI generation policy');
    }
    final day = value['day'];
    final started = _requireInt(value['generation'], minimum: 1);
    if (day is! String ||
        _normalizeDailyDate(day) != day ||
        started > generation) {
      throw const FormatException('Invalid AI generation boundary');
    }
    return _GenerationBoundary(
      day,
      started,
      value['futureConflict'] as bool,
      value['fresh'] as bool,
    );
  }

  final String day;
  final int generation;
  final bool futureConflict;
  final bool fresh;

  Map<String, Object> toJson() => {
    'version': 1,
    'day': day,
    'generation': generation,
    'futureConflict': futureConflict,
    'fresh': fresh,
  };

  String get digest =>
      sha256.convert(utf8.encode(jsonEncode(toJson()))).toString();

  bool includes(String day) =>
      !futureConflict &&
      (day.compareTo(this.day) > 0 || fresh && day == this.day);
}

class _InputEvidence {
  const _InputEvidence(this.id, this.dates, this.firstDayClaim, [this.period]);
  final String id;
  final Set<String> dates;
  final String? firstDayClaim;
  final AiPeriodCoverage? period;
}

Map<String, Object> _firstDayIdentity(AiHistorySnapshot snapshot) => {
  'managementId': snapshot.inspection.managementId!,
  'boundary': snapshot._generationBoundary!.digest,
  'day': snapshot._generationBoundary!.day,
  'generation': snapshot._generationBoundary!.generation,
};

Future<Map<String, dynamic>?> _readFirstDayState(
  AiHistoryStore store,
  AiHistorySnapshot snapshot,
) async {
  if (snapshot._generationBoundary == null ||
      snapshot.inspection.status != AiHistoryStatus.managed) {
    return null;
  }
  try {
    final bytes = (await store._readFile(_firstDayInputFile)).bytes;
    if (bytes == null) return null;
    final state = _decodeState(bytes);
    final identity = _firstDayIdentity(snapshot);
    if (state.length != identity.length + 1 ||
        !identity.entries.every((entry) => state[entry.key] == entry.value)) {
      return null;
    }
    if (state['armed'] != true) _requireId(state['claim']);
    return state;
  } on FormatException {
    return null;
  }
}

Future<_GenerationBoundary> _deriveGenerationBoundary(
  AiHistoryStore store,
  AiHistorySnapshot snapshot,
  int generation,
) async {
  final today = _civilDay(store.generationClock!());
  var last = today;
  var hasDailyFiles = false;
  var unverifiedDates = false;
  void consider(String day) {
    if (day.compareTo(last) > 0) last = day;
  }

  for (final key in {...snapshot._deletedKeys, ...snapshot._backupKeys}) {
    consider(key.date);
  }
  for (final file in [
    AiHistoryStore.mainFile,
    AiHistoryStore.backupFile,
    AiHistoryStore.previousBackupFile,
  ]) {
    final read = await store._readCsv(file);
    if (_isUncertain(read.status)) unverifiedDates = true;
    for (final row in read.rows) {
      final key = _rowKey(row);
      if (key == null) {
        unverifiedDates = true;
      } else {
        consider(key.date);
      }
    }
  }
  for (final file in [
    DailyAiDeletionService.dailyFile,
    DailyAiDeletionService.dailyBackup,
    DailyAiDeletionService.previousDailyBackup,
  ]) {
    final read = await store._readFile(file);
    if (read.missing) continue;
    hasDailyFiles = true;
    if (read.bytes == null) {
      unverifiedDates = true;
      continue;
    }
    try {
      _dailySelection(read.bytes!, const {}).dates.forEach(consider);
    } on FormatException {
      unverifiedDates = true;
    }
  }
  var recoveryEvidence = false;
  await for (final entity in store.boundary
      .checkDirectory(store.directory.path)
      .list(followLinks: false)) {
    final name = p.basename(entity.path);
    final aiBundle = name.startsWith('ai_history_recovery_');
    final dailyArchive =
        name.startsWith('.daily-before-restore-') && name.endsWith('.csv');
    if (!aiBundle &&
        !dailyArchive &&
        name != _inputEvidenceFile &&
        name != _pendingInputEvidenceFile)
      continue;
    recoveryEvidence = true;
    try {
      if (aiBundle) {
        if (entity is! Directory)
          throw const FormatException('Invalid recovery directory');
        final version = await _readRecoveryGeneration(entity, store.boundary);
        for (final row in _parseRows(utf8.decode(version.csv))) {
          final key = _rowKey(row);
          if (key == null) throw const FormatException('Invalid recovery date');
          consider(key.date);
        }
        final metadata = _ManagedState.fromJson(_decodeState(version.state));
        for (final key in {
          ...metadata.deletedKeys,
          ...metadata.legacyAmbiguousKeys,
        }) {
          consider(key.date);
        }
      } else if (dailyArchive) {
        final bytes = (await store._readFile(name)).bytes;
        if (bytes == null)
          throw const FormatException('Unreadable daily restore point');
        _dailySelection(bytes, const {}).dates.forEach(consider);
      }
    } on Exception {
      unverifiedDates = true;
    }
  }
  final fresh =
      store.verifiedFreshInstallation &&
      snapshot.inspection.status == AiHistoryStatus.newUser &&
      !hasDailyFiles &&
      !recoveryEvidence;
  return _GenerationBoundary(
    last,
    generation,
    unverifiedDates || last.compareTo(today) > 0,
    fresh,
  );
}

Future<_InputEvidence?> _readInputEvidence(
  AiHistoryStore store,
  AiHistorySnapshot snapshot,
  List<int>? daily,
) async {
  if (daily == null || snapshot._generationBoundary == null) return null;
  try {
    if (!(await store._readFile(_pendingInputEvidenceFile)).missing)
      return null;
    final bytes = (await store._readFile(_inputEvidenceFile)).bytes;
    if (bytes == null) return null;
    final json = _decodeState(bytes);
    if (json['version'] != 1 ||
        json['managementId'] != snapshot.inspection.managementId ||
        json['boundary'] != snapshot._generationBoundary.digest ||
        json['csvSha256'] != sha256.convert(daily).toString())
      return null;
    final id = _requireId(json['id']);
    final dates = json['dates'];
    if (dates is! List ||
        dates.any(
          (date) => date is! String || _normalizeDailyDate(date) != date,
        ))
      return null;
    final claim =
        json.containsKey('firstDayClaim')
            ? _requireId(json['firstDayClaim'])
            : null;
    return _InputEvidence(id, dates.cast<String>().toSet(), claim);
  } on FormatException {
    return null;
  }
}

DateTime _generationPeriodStart(AiHistoryKey key) {
  final end = DateTime.parse(key.date.replaceAll('/', '-'));
  return switch (key.type) {
    'weekly' => DateTime(end.year, end.month, end.day - 6),
    'monthly' => DateTime(end.year, end.month),
    _ => end,
  };
}

bool _withinGenerationBoundary(_GenerationBoundary boundary, AiHistoryKey key) {
  final start = _civilDay(_generationPeriodStart(key));
  return boundary.includes(start) &&
      (key.type == 'daily' || start.compareTo(boundary.day) > 0);
}

AiHistoryKey? _initialPeriodKey(_GenerationBoundary boundary, String type) {
  final day = DateTime.parse(boundary.day.replaceAll('/', '-'));
  final end = switch (type) {
    'weekly' => DateTime(day.year, day.month, day.day + (7 - day.weekday)),
    'monthly' => DateTime(day.year, day.month + 1, 0),
    _ => null,
  };
  return end == null ? null : (date: _civilDay(end), type: type);
}

Future<_InputEvidence?> _eligibleInput(
  AiHistoryStore store,
  AiHistorySnapshot snapshot,
  AiHistoryKey key, {
  List<int>? dailyBytes,
}) async {
  final boundary = snapshot._generationBoundary;
  if (boundary == null || boundary.futureConflict) return null;
  final withinBoundary = _withinGenerationBoundary(boundary, key);
  final firstDay = key.type == 'daily' && key.date == boundary.day;
  final initialPeriod = key == _initialPeriodKey(boundary, key.type) &&
      await _readFirstDayState(store, snapshot) != null;
  if (!withinBoundary && !firstDay && !initialPeriod) return null;
  final end = DateTime.parse(key.date.replaceAll('/', '-'));
  final start = _civilDay(_generationPeriodStart(key));
  final today = _civilDay(store.generationClock!());
  if (initialPeriod && key.date.compareTo(today) >= 0) return null;
  if (key.date.compareTo(today) > 0 ||
      key.type == 'weekly' &&
          (end.weekday != DateTime.sunday || key.date == today) ||
      key.type == 'monthly' &&
          end.day != DateTime(end.year, end.month + 1, 0).day) {
    return null;
  }
  final daily =
      dailyBytes ??
      (await store._readFile(DailyAiDeletionService.dailyFile)).bytes;
  final evidence = await _readInputEvidence(store, snapshot, daily);
  if (evidence == null || daily == null) return null;
  if (!withinBoundary && firstDay) {
    final state = await _readFirstDayState(store, snapshot);
    if (evidence.firstDayClaim == null ||
        state?['claim'] != evidence.firstDayClaim) {
      return null;
    }
  }
  try {
    if (initialPeriod) {
      final state = await _readFirstDayState(store, snapshot);
      if (state == null) return null;
      final rows = _dailyEvidenceRows(daily);
      final selected = rows.keys.where((day) =>
          day.compareTo(boundary.day) >= 0 &&
          day.compareTo(key.date) <= 0 &&
          evidence.dates.contains(day) &&
          (day != boundary.day ||
              (evidence.firstDayClaim != null && state['claim'] == evidence.firstDayClaim))).toSet();
      if (selected.any((day) => rows[day]!.length != 1)) return null;
      selected.removeWhere((day) =>
          !(jsonDecode(rows[day]!.single) as List).skip(1)
              .any((value) => value.toString().trim().isNotEmpty));
      if (selected.isEmpty) return null;
      return _InputEvidence(evidence.id, selected, evidence.firstDayClaim,
          (start: boundary.day, end: key.date, days: selected.length));
    }
    final dates = _dailySelection(daily, const {}).dates.where(
      (date) => date.compareTo(start) >= 0 && date.compareTo(key.date) <= 0,
    );
    return dates.isNotEmpty && dates.every(evidence.dates.contains)
        ? evidence
        : null;
  } on FormatException {
    return null;
  }
}
