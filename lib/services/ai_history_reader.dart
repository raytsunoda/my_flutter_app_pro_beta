part of 'ai_history_store.dart';

final _aiHistoryEpoch = ValueNotifier<int>(0);
int _aiHistoryWrites = 0;

Future<T> _trackAiHistoryChanges<T>(Future<T> Function() operation) async {
  if (_aiHistoryWrites++ == 0) _aiHistoryEpoch.value++;
  try {
    return await operation();
  } finally {
    if (--_aiHistoryWrites == 0) _aiHistoryEpoch.value++;
  }
}

/// Display view. An unavailable view cannot be interpreted as a missing key.
final class ManagedAiHistoryView {
  ManagedAiHistoryView._(
    this._reader,
    this.epoch, [
    this._snapshot,
    this._intent,
    this._marker,
  ]);

  final ManagedAiHistoryReader _reader;
  final int epoch;
  final AiHistorySnapshot? _snapshot;
  final _DeleteIntent? _intent;
  final AiHistoryMarker? _marker;
  bool get available =>
      _snapshot != null &&
      _aiHistoryWrites == 0 &&
      epoch == _aiHistoryEpoch.value;
  String? get managementId => _snapshot?.inspection.managementId;
  int? get generation => _snapshot?.inspection.generation;

  List<Map<String, String>> get rows => available ? _visibleRows : const [];

  late final List<Map<String, String>> _visibleRows = List.unmodifiable(
    (_snapshot?.rows ?? const <Map<String, String>>[])
        .where((row) {
          final key = _rowKey(row);
          return key != null && !_isHeld(key);
        })
        .map((row) {
          final key = _rowKey(row)!;
          return Map<String, String>.unmodifiable({
            ...row,
            'date': key.date,
            'type': key.type,
          });
        }),
  );

  bool _isHeld(AiHistoryKey key) => _intent?.dates.contains(key.date) ?? false;

  AiHistoryKeyStatus classifyKey(String date, String type) {
    final key = normalizeAiHistoryKey(date, type);
    if (!available || key == null || _isHeld(key))
      return AiHistoryKeyStatus.blocked;
    return _snapshot?.classifyKey(key.date, key.type) ??
        AiHistoryKeyStatus.blocked;
  }

  /// Null indicates this type cannot be safely included in a bulk deletion.
  Set<AiHistoryKey>? bulkDeletionKeys(String type) {
    if (!available) return null;
    final keys = <AiHistoryKey>{};
    for (final row in _snapshot!.rows) {
      final key = _rowKey(row)!;
      if (key.type != type) continue;
      if (_isHeld(key) || row['comment']!.trim().isEmpty || !keys.add(key)) {
        return null;
      }
    }
    return Set.unmodifiable(keys);
  }

  String? savedComment(String date, String type, {String? preferredText}) {
    final key = normalizeAiHistoryKey(date, type);
    if (key == null) return null;
    String? first;
    for (final row in rows) {
      if (row['date'] != key.date || row['type'] != key.type) continue;
      final text = row['comment'];
      if (preferredText != null && text == preferredText) return text;
      first ??= text;
    }
    return first;
  }

  AiPeriodCoverage? periodCoverage(String date, String type) {
    if (classifyKey(date, type) != AiHistoryKeyStatus.saved) return null;
    final key = normalizeAiHistoryKey(date, type);
    final coverage = _snapshot?._periods[key];
    if (coverage == null || rows.where((row) => _rowKey(row) == key).length != 1) {
      return null;
    }
    return coverage;
  }
}

/// The reader never registers an owner, recovers, initializes or reads a backup.
/// UI consumers and the Writer share a root-isolate invalidation signal.
class ManagedAiHistoryReader {
  const ManagedAiHistoryReader(this.store, this.markers);

  final AiHistoryStore store;
  final AiHistoryMarkerStore markers;

  ValueListenable<int> get changes => _aiHistoryEpoch;
  bool get updating => _aiHistoryWrites != 0;
  bool isCurrent(ManagedAiHistoryView view) =>
      !updating && identical(view._reader, this) && view.epoch == changes.value;

  Future<ManagedAiHistoryView> read() async {
    final epoch = changes.value;
    if (updating) return ManagedAiHistoryView._(this, epoch);
    try {
      final marker = await markers.read();
      final before = await _readDeletion(store);
      final snapshot = await store.readSnapshot(
        marker: marker,
        managedOnly: true,
      );
      final after = await _readDeletion(store);
      if (snapshot.inspection.status != AiHistoryStatus.managed ||
          !_sameMarker(marker, await markers.read()) ||
          !_sameDeletion(before, after) ||
          updating ||
          changes.value != epoch) {
        return ManagedAiHistoryView._(this, epoch);
      }
      final intent = after.intent;
      if (intent != null && intent.managementId != marker?.managementId) {
        return ManagedAiHistoryView._(this, epoch);
      }
      return ManagedAiHistoryView._(
        this,
        epoch,
        snapshot,
        intent != null && !intent.terminal ? intent : null,
        marker,
      );
    } on Exception {
      return ManagedAiHistoryView._(this, epoch);
    } on StateError {
      return ManagedAiHistoryView._(this, epoch);
    }
  }
}

bool _sameDeletion(_DeletionRecord a, _DeletionRecord b) =>
    a.valid &&
    b.valid &&
    a.marked == b.marked &&
    _sameBytes(a.intent?.encode(), b.intent?.encode());

bool _verifiedPendingDisplay(
  List<int> bytes,
  List<int>? csv,
  List<int>? state,
  AiHistoryMarker? marker,
) {
  try {
    final journal = _HistoryJournal.parse(bytes);
    return _sameMarker(journal.next.marker, marker) &&
        _matchesArtifact(journal.next.csv, csv) &&
        _matchesArtifact(journal.next.state, state);
  } on FormatException {
    return false;
  }
}
