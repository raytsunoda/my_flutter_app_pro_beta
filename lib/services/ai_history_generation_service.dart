import 'dart:async';

import 'package:intl/intl.dart';

import 'ai_communication.dart';
import 'ai_history_store.dart';

enum AiHistoryGenerationStatus {
  existing,
  committed,
  committedPendingCleanup,
  failedBeforeReplacement,
  recoveryRequired,
  responseUnknown,
  notEligible,
  generationUnavailable,
  communicationFailed,
}

final class AiHistoryGenerationResult {
  const AiHistoryGenerationResult(
    this.status, {
    this.comment,
    this.communicationFailure,
    this.newlyCommitted = false,
  });

  final AiHistoryGenerationStatus status;
  final String? comment;
  final AiCommunicationFailure? communicationFailure;

  bool get isSaved =>
      comment != null &&
      switch (status) {
        AiHistoryGenerationStatus.existing ||
        AiHistoryGenerationStatus.committed ||
        AiHistoryGenerationStatus.committedPendingCleanup => true,
        _ => false,
      };
  final bool newlyCommitted;

  AiHistoryGenerationResult forJoinedRequest() => AiHistoryGenerationResult(
    status,
    comment: comment,
    communicationFailure: communicationFailure,
  );
}

sealed class AiHistoryDraftOutcome {
  const AiHistoryDraftOutcome();
}

final class AiHistoryDraftFailure extends AiHistoryDraftOutcome {
  const AiHistoryDraftFailure(this.failure);

  final AiCommunicationFailure failure;
}

final class AiHistoryDraftNotEligible extends AiHistoryDraftOutcome {
  const AiHistoryDraftNotEligible();
}

/// An accepted generated comment, with optional data for the existing AI CSV.
final class AiHistoryDraft extends AiHistoryDraftOutcome {
  const AiHistoryDraft(this.comment, {this.score, this.memo});

  final String comment;
  final String? score;
  final String? memo;
}

typedef AiHistoryGenerate =
    Future<AiHistoryDraftOutcome?> Function(AiHistoryKey key);

/// Inactive until explicitly constructed with a dedicated managed history area.
/// The root isolate owns generation, and the Writer owns all file mutations.
final class AiHistoryGenerationService {
  AiHistoryGenerationService(this._writer, this._generate);

  final AiHistoryWriter _writer;
  final AiHistoryGenerate _generate;
  static final _areas = <String, _GenerationArea>{};
  static final _dateFormat = DateFormat('yyyy/MM/dd');
  Future<AiHistoryCommitStatus>? _startup;
  _GenerationArea? _area;

  Future<AiHistoryCommitStatus> start() => _startup ??= _start();

  Future<AiHistoryCommitStatus> _start() async {
    try {
      if (!await _writer.bindWriteOwner()) {
        return AiHistoryCommitStatus.blocked;
      }
      final path = await _writer.store.directory.resolveSymbolicLinks();
      _area = _areas.putIfAbsent(path, _GenerationArea.new);
      final recovery = await _writer.recoverPendingCommit();
      switch (recovery) {
        case AiHistoryCommitStatus.noPendingOperation:
        case AiHistoryCommitStatus.committed:
        case AiHistoryCommitStatus.failedBeforeReplacement:
          final snapshot = await _writer.readSnapshot();
          final outcome = switch (snapshot.inspection.status) {
            AiHistoryStatus.managed => AiHistoryCommitStatus.committed,
            AiHistoryStatus.legacy ||
            AiHistoryStatus.newUser => await _writer.initialize(),
            _ => AiHistoryCommitStatus.recoveryRequired,
          };
          // A concurrent starter may have initialized the same area.
          if (outcome == AiHistoryCommitStatus.blocked &&
              (await _writer.readSnapshot()).inspection.status ==
                  AiHistoryStatus.managed) {
            return AiHistoryCommitStatus.committed;
          }
          if (outcome == AiHistoryCommitStatus.committed) {
            _area!.recoveryRequired = false;
          }
          return outcome;
        default:
          return recovery;
      }
    } on TimeoutException {
      rethrow;
    } on Exception {
      return AiHistoryCommitStatus.recoveryRequired;
    } on StateError {
      return AiHistoryCommitStatus.recoveryRequired;
    }
  }

  /// The daily file is committed by the caller before the AI phase starts.
  Future<AiHistoryGenerationResult> afterDailyEntrySaved(DateTime date) =>
      ensureDaily(date);

  Future<AiHistoryGenerationResult> ensureDaily(DateTime date) =>
      _ensure(_dateFormat.format(date), 'daily');

  Future<AiHistoryGenerationResult> ensureWeekly(DateTime date) {
    final day = DateTime(date.year, date.month, date.day);
    final sunday = DateTime(day.year, day.month, day.day - day.weekday % 7);
    return _ensure(_dateFormat.format(sunday), 'weekly');
  }

  Future<AiHistoryGenerationResult> ensureMonthly(DateTime date) => _ensure(
    _dateFormat.format(DateTime(date.year, date.month + 1, 0)),
    'monthly',
  );

  Future<AiHistoryGenerationResult> ensurePreviousMonth(DateTime now) =>
      ensureMonthly(DateTime(now.year, now.month, 0));

  Future<int> backfill(
    String type,
    Iterable<DateTime> dates, {
    void Function(AiHistoryGenerationResult)? onResult,
  }) async {
    final ensure = switch (type) {
      'daily' => ensureDaily,
      'weekly' => ensureWeekly,
      'monthly' => ensureMonthly,
      _ => throw ArgumentError.value(type, 'type'),
    };
    var added = 0;
    for (final date in dates) {
      final result = await ensure(date);
      if (result.newlyCommitted) added++;
      onResult?.call(result);
      if (result.status == AiHistoryGenerationStatus.recoveryRequired ||
          result.status == AiHistoryGenerationStatus.responseUnknown ||
          result.status == AiHistoryGenerationStatus.committedPendingCleanup) {
        break;
      }
    }
    return added;
  }

  Future<AiHistoryGenerationResult> _ensure(String date, String type) async {
    final AiHistoryCommitStatus startup;
    try {
      startup = await start();
    } on TimeoutException {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.responseUnknown,
      );
    }
    if (startup != AiHistoryCommitStatus.committed) {
      return AiHistoryGenerationResult(switch (startup) {
        AiHistoryCommitStatus.failedBeforeReplacement =>
          AiHistoryGenerationStatus.failedBeforeReplacement,
        AiHistoryCommitStatus.committedPendingCleanup =>
          AiHistoryGenerationStatus.committedPendingCleanup,
        _ => AiHistoryGenerationStatus.recoveryRequired,
      });
    }

    final key = (date: date, type: type);
    final area = _area!;
    final inFlight = area.inFlight[key];
    if (inFlight != null) return (await inFlight).forJoinedRequest();
    final operation = _ensureOnce(area, key);
    area.inFlight[key] = operation;
    try {
      return await operation;
    } finally {
      area.inFlight.remove(key);
    }
  }

  Future<AiHistoryGenerationResult> _ensureOnce(
    _GenerationArea area,
    AiHistoryKey key,
  ) async {
    try {
      final snapshot =
          await ManagedAiHistoryReader(_writer.store, _writer.markers).read();
      final existing = _existing(snapshot, key);
      if (existing != null) {
        area.unconfirmed.remove(key);
        return existing;
      }
      if (area.unconfirmed.contains(key)) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.responseUnknown,
        );
      }
      if (area.recoveryRequired || !snapshot.available) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.recoveryRequired,
        );
      }
      if (snapshot.classifyKey(key.date, key.type) !=
          AiHistoryKeyStatus.missing) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.notEligible,
        );
      }
      final ticket = await _writer.prepareGeneration(key.date, key.type);
      if (ticket == null) return _recheck(key);

      // The Writer has released the queue before this callback is invoked.
      final AiHistoryDraftOutcome? draft;
      try {
        draft = await _generate(key);
      } on Exception {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationUnavailable,
        );
      }
      if (draft is AiHistoryDraftFailure) {
        return AiHistoryGenerationResult(
          AiHistoryGenerationStatus.communicationFailed,
          communicationFailure: draft.failure,
        );
      }
      if (draft is AiHistoryDraftNotEligible) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.notEligible,
        );
      }
      if (draft is! AiHistoryDraft || draft.comment.trim().isEmpty) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationUnavailable,
        );
      }

      final AiHistoryCommitStatus outcome;
      try {
        outcome = await _writer.commitGenerated(
          ticket,
          AppendAiHistoryRow({
            'date': key.date,
            'type': key.type,
            'comment': draft.comment,
            if (draft.score != null) 'score': draft.score!,
            if (draft.memo != null) 'memo': draft.memo!,
          }),
        );
      } on TimeoutException {
        // A lost reply cannot prove the queued mutation stopped.
        area.unconfirmed.add(key);
        rethrow;
      }
      if (outcome == AiHistoryCommitStatus.recoveryRequired) {
        area.recoveryRequired = true;
      }
      return switch (outcome) {
        AiHistoryCommitStatus.committed => AiHistoryGenerationResult(
          AiHistoryGenerationStatus.committed,
          comment: draft.comment,
          newlyCommitted: true,
        ),
        AiHistoryCommitStatus.committedPendingCleanup =>
          AiHistoryGenerationResult(
            AiHistoryGenerationStatus.committedPendingCleanup,
            comment: draft.comment,
            newlyCommitted: true,
          ),
        AiHistoryCommitStatus.failedBeforeReplacement =>
          const AiHistoryGenerationResult(
            AiHistoryGenerationStatus.failedBeforeReplacement,
          ),
        AiHistoryCommitStatus.blocked => await _recheck(key),
        _ => const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.recoveryRequired,
        ),
      };
    } on TimeoutException {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.responseUnknown,
      );
    } on Exception {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    } on StateError {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    }
  }

  Future<AiHistoryGenerationResult> _recheck(AiHistoryKey key) async {
    final snapshot =
        await ManagedAiHistoryReader(_writer.store, _writer.markers).read();
    return _existing(snapshot, key) ??
        AiHistoryGenerationResult(
          snapshot.available
              ? AiHistoryGenerationStatus.notEligible
              : AiHistoryGenerationStatus.recoveryRequired,
        );
  }

  AiHistoryGenerationResult? _existing(
    ManagedAiHistoryView snapshot,
    AiHistoryKey key,
  ) {
    if (snapshot.classifyKey(key.date, key.type) != AiHistoryKeyStatus.saved) {
      return null;
    }
    final row = snapshot.rows.lastWhere(
      (row) => normalizeAiHistoryKey(row['date']!, row['type']!) == key,
    );
    return AiHistoryGenerationResult(
      AiHistoryGenerationStatus.existing,
      comment: row['comment'],
    );
  }
}

final class _GenerationArea {
  final inFlight = <AiHistoryKey, Future<AiHistoryGenerationResult>>{};
  final unconfirmed = <AiHistoryKey>{};
  bool recoveryRequired = false;
}
