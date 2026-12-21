import 'dart:async';

import 'package:intl/intl.dart';

import 'ai_communication.dart';
import 'ai_consent.dart';
import 'ai_local_address.dart';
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
  consentBlocked,
  generationHeld,
  conflict,
}

enum AiHistoryReplacementBody { current, unavailable }

final class AiHistoryGenerationResult {
  const AiHistoryGenerationResult(
    this.status, {
    this.comment,
    this.communicationFailure,
    this.consentStop,
    this.newlyCommitted = false,
  }) : replacementBody = null,
       _replacementTicket = null;

  const AiHistoryGenerationResult._replacement(
    this.status,
    this._replacementTicket, {
    required this.replacementBody,
    this.comment,
    required this.newlyCommitted,
  }) : communicationFailure = null,
       consentStop = null;

  final AiHistoryGenerationStatus status;
  factory AiHistoryGenerationResult.consentDenied(AiRequestStop reason) =>
      AiHistoryGenerationResult(
        AiHistoryGenerationStatus.consentBlocked,
        consentStop: reason,
      );

  factory AiHistoryGenerationResult.communicationFailed(
    AiCommunicationFailure failure,
  ) =>
      failure is AiCommunicationConsentBlocked
          ? AiHistoryGenerationResult.consentDenied(failure.reason)
          : failure is AiCommunicationGenerationHeld
          ? const AiHistoryGenerationResult(
            AiHistoryGenerationStatus.generationHeld,
          )
          : AiHistoryGenerationResult(
            AiHistoryGenerationStatus.communicationFailed,
            communicationFailure: failure,
          );

  final AiRequestStop? consentStop;
  final String? comment;
  final AiCommunicationFailure? communicationFailure;
  final AiHistoryReplacementBody? replacementBody;
  final AiHistoryReplacementTicket? _replacementTicket;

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
    consentStop: consentStop,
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

/// Explicitly injected source of the materials and typed response for a key.
typedef AiHistoryGenerateFromDaily =
    Future<AiHistoryDraftOutcome> Function(
      AiHistoryKey key, List<int> bytes, AiPeriodCoverage? period,
    );

typedef AiHistoryRegenerate =
    Future<AiCommunicationResult> Function(AiHistoryKey key);

/// Inactive until explicitly constructed with a dedicated managed history area.
/// The root isolate owns generation, and the Writer owns all file mutations.
final class AiHistoryGenerationService {
  AiHistoryGenerationService(
    this._writer,
    this._generate, {
    AiConsentService? consent,
    AiLocalAddressSource? localAddress,
    AiHistoryGenerateFromDaily? generateFromDaily,
  }) : _consent = consent,
       _localAddress = localAddress,
       _generateFromDaily = generateFromDaily;

  final AiHistoryGenerateFromDaily? _generateFromDaily;
  final AiConsentService? _consent;
  final AiLocalAddressSource? _localAddress;

  AiConsentRequest _request() {
    final current = AiConsentRequest.current;
    if (current != null) {
      return current.belongsTo(_consent)
          ? current
          : AiConsentRequest.capture(null);
    }
    return AiConsentRequest.capture(_consent);
  }

  /// Capture before any asynchronous startup work for this operation.
  T withRequest<T>(T Function() action) =>
      _request().run(action, managed: true);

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
            AiHistoryStatus.managed =>
              _writer.store.generationClock != null &&
                      !snapshot.hasGenerationBoundary
                  ? await _writer.installGenerationBoundary()
                  : AiHistoryCommitStatus.committed,
            AiHistoryStatus.legacy ||
            AiHistoryStatus.newUser => await _writer.initialize(),
            _ => AiHistoryCommitStatus.recoveryRequired,
          };
          // A concurrent starter may have initialized the same area.
          if (outcome == AiHistoryCommitStatus.blocked &&
              _writer.store.generationClock == null &&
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

  Future<AiHistoryGenerationResult> ensureWeekly(DateTime date, {bool allowFirstPeriod = true}) {
    final day = DateTime(date.year, date.month, date.day);
    final sunday = DateTime(day.year, day.month, day.day - day.weekday % 7);
    return _ensure(_dateFormat.format(sunday), 'weekly', allowFirstPeriod: allowFirstPeriod);
  }

  Future<AiHistoryGenerationResult> ensureMonthly(DateTime date, {bool allowFirstPeriod = true}) => _ensure(
    _dateFormat.format(DateTime(date.year, date.month + 1, 0)),
    'monthly',
    allowFirstPeriod: allowFirstPeriod,
  );

  Future<AiHistoryGenerationResult> ensurePreviousMonth(DateTime now) {
    final end = DateTime(now.year, now.month, 0);
    return _ensure(_dateFormat.format(end), 'monthly', allowFirstPeriod: false);
  }

  Future<int> backfill(
    String type,
    Iterable<DateTime> dates, {
    void Function(AiHistoryGenerationResult)? onResult,
  }) async {
    final request = _request();
    final ensure = switch (type) {
      'daily' => ensureDaily,
      'weekly' => (DateTime date) => ensureWeekly(date, allowFirstPeriod: false),
      'monthly' => (DateTime date) => ensureMonthly(date, allowFirstPeriod: false),
      _ => throw ArgumentError.value(type, 'type'),
    };
    var added = 0;
    final firstPeriod = await _writer.firstPeriodKey(type);
    for (final date in dates) {
      if (firstPeriod?.date == _dateFormat.format(date)) continue;
      final result = await request.run(() => ensure(date), managed: true);
      if (result.newlyCommitted) added++;
      onResult?.call(result);
      if (request.stop != null ||
          result.status == AiHistoryGenerationStatus.recoveryRequired ||
          result.status == AiHistoryGenerationStatus.responseUnknown ||
          result.status == AiHistoryGenerationStatus.committedPendingCleanup) {
        break;
      }
    }
    return added;
  }

  /// Regeneration only uses the supplied dependency. It reads an already
  /// managed area and does not run startup recovery or initialize a history.
  Future<AiHistoryGenerationResult> regenerate(
    String date,
    String type, {
    required AiHistoryRegenerate generate,
  }) async {
    final request = _request();
    if (request.stop case final reason?)
      return AiHistoryGenerationResult.consentDenied(reason);
    if (!request.isIsolated || _writer.store.generationClock != null) {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.generationHeld,
      );
    }
    final key = normalizeAiHistoryKey(date, type);
    if (key == null) {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.notEligible,
      );
    }

    final _GenerationArea area;
    try {
      if (!await _writer.bindWriteOwner()) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.recoveryRequired,
        );
      }
      final path = await _writer.store.directory.resolveSymbolicLinks();
      area = _areas.putIfAbsent(path, _GenerationArea.new);
    } on Exception {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    } on StateError {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    }

    // Missing-key generation keeps its own in-flight requests.
    final flightKey = (key, request.sharingKey);
    final joined = area.replacements[flightKey];
    if (joined != null) {
      final result = await joined;
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      final ticket = result._replacementTicket;
      if (ticket == null) return result.forJoinedRequest();
      final outcome =
          result.status == AiHistoryGenerationStatus.committedPendingCleanup
              ? AiHistoryCommitStatus.committedPendingCleanup
              : AiHistoryCommitStatus.committed;
      final evidence =
          result.comment == null ? null : await _replacementEvidence(ticket);
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      return _confirmedReplacement(
        outcome,
        ticket,
        evidence?.current == true ? result.comment : null,
        newlyCommitted: false,
      );
    }
    final operation = request.run(
      () => _regenerateOnce(area, key, generate, request),
      managed: true,
    );
    area.replacements[flightKey] = operation;
    try {
      final result = await operation;
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      return result;
    } finally {
      area.replacements.remove(flightKey);
    }
  }

  Future<AiHistoryGenerationResult> _regenerateOnce(
    _GenerationArea area,
    AiHistoryKey key,
    AiHistoryRegenerate generate,
    AiConsentRequest request,
  ) async {
    final pending = area.unconfirmedReplacements[key];
    if (pending != null) {
      if (!identical(pending.session, request.sharingKey)) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.responseUnknown,
        );
      }
      return _reconcileRegeneration(area, key, pending);
    }

    final AiHistoryReplacementTicket? ticket;
    try {
      final snapshot = await _writer.readSnapshot();
      final status = snapshot.inspection.status;
      if (status == AiHistoryStatus.legacy ||
          status == AiHistoryStatus.newUser) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.notEligible,
        );
      }
      if (status != AiHistoryStatus.managed) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.recoveryRequired,
        );
      }
      ticket = await _writer.prepareReplacement(key.date, key.type);
    } on Exception {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    } on StateError {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.recoveryRequired,
      );
    }
    if (ticket == null) {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.notEligible,
      );
    }

    if (request.stop case final reason?)
      return AiHistoryGenerationResult.consentDenied(reason);
    // The ticket is an observation. The Writer queue is free during generation.
    final AiCommunicationResult response;
    try {
      response = await generate(key);
    } on TimeoutException {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.communicationFailed,
        communicationFailure: AiCommunicationTimeout(),
      );
    } on Exception {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.generationUnavailable,
      );
    } on StateError {
      return const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.generationUnavailable,
      );
    }

    if (request.stop case final reason?)
      return AiHistoryGenerationResult.consentDenied(reason);
    if (response is AiCommunicationFailure) {
      return AiHistoryGenerationResult.communicationFailed(response);
    }

    final comment = await finishAiLocalAddress(
      (response as AiCommunicationSuccess).comment,
      _localAddress,
      request,
    );
    if (request.stop case final reason?) {
      return AiHistoryGenerationResult.consentDenied(reason);
    }
    if (comment == null || comment.trim().isEmpty) {
      return AiHistoryGenerationResult.communicationFailed(
        const AiCommunicationEmptyComment(),
      );
    }
    final replacement = (
      session: request.sharingKey,
      ticket: ticket,
      comment: comment,
    );
    AiHistoryCommitStatus outcome;
    try {
      outcome = await _writer.commitReplacement(ticket, replacement.comment);
    } on Exception {
      outcome = AiHistoryCommitStatus.recoveryRequired;
    } on StateError {
      outcome = AiHistoryCommitStatus.recoveryRequired;
    }
    switch (outcome) {
      case AiHistoryCommitStatus.committed:
      case AiHistoryCommitStatus.committedPendingCleanup:
        final evidence = await _replacementEvidence(ticket);
        return _confirmedReplacement(
          outcome,
          ticket,
          evidence?.current == true ? replacement.comment : null,
        );
      case AiHistoryCommitStatus.failedBeforeReplacement:
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.failedBeforeReplacement,
        );
      case AiHistoryCommitStatus.blocked:
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.conflict,
        );
      case AiHistoryCommitStatus.recoveryRequired:
      case AiHistoryCommitStatus.noPendingOperation:
        area.unconfirmedReplacements[key] = replacement;
        return _reconcileRegeneration(area, key, replacement);
    }
  }

  Future<AiHistoryGenerationResult> _reconcileRegeneration(
    _GenerationArea area,
    AiHistoryKey key,
    _UnconfirmedReplacement pending,
  ) async {
    final evidence = await _replacementEvidence(pending.ticket);
    final outcome = evidence?.commit;
    if (evidence != null && outcome != null) {
      area.unconfirmedReplacements.remove(key);
      return _confirmedReplacement(
        outcome,
        pending.ticket,
        evidence.current ? pending.comment : null,
      );
    }
    return const AiHistoryGenerationResult(
      AiHistoryGenerationStatus.responseUnknown,
    );
  }

  Future<AiHistoryReplacementEvidence?> _replacementEvidence(
    AiHistoryReplacementTicket ticket,
  ) async {
    try {
      return await _writer.inspectReplacement(ticket);
    } on Exception {
      return null;
    } on StateError {
      return null;
    }
  }

  AiHistoryGenerationResult _confirmedReplacement(
    AiHistoryCommitStatus outcome,
    AiHistoryReplacementTicket ticket,
    String? comment, {
    bool newlyCommitted = true,
  }) => AiHistoryGenerationResult._replacement(
    outcome == AiHistoryCommitStatus.committedPendingCleanup
        ? AiHistoryGenerationStatus.committedPendingCleanup
        : AiHistoryGenerationStatus.committed,
    ticket,
    comment: comment,
    replacementBody:
        comment == null
            ? AiHistoryReplacementBody.unavailable
            : AiHistoryReplacementBody.current,
    newlyCommitted: newlyCommitted,
  );

  Future<AiHistoryGenerationResult> _ensure(
    String date, String type, {bool allowFirstPeriod = true}
  ) async {
    final request = _request();
    final key = (date: date, type: type);
    if (request.stop case final reason?) {
      final snapshot =
          await ManagedAiHistoryReader(_writer.store, _writer.markers).read();
      return _existing(snapshot, key) ??
          AiHistoryGenerationResult.consentDenied(reason);
    }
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

    if (request.stop case final reason?)
      return AiHistoryGenerationResult.consentDenied(reason);
    final area = _area!;
    if (!allowFirstPeriod && await _writer.firstPeriodKey(type) == key) {
      return const AiHistoryGenerationResult(AiHistoryGenerationStatus.generationHeld);
    }
    final flightKey = (key, request.sharingKey);
    final inFlight = area.inFlight[flightKey];
    if (inFlight != null) {
      final result = await inFlight;
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      return result.forJoinedRequest();
    }
    final operation = request.run(
      () => _ensureOnce(area, key, request),
      managed: true,
    );
    area.inFlight[flightKey] = operation;
    try {
      final result = await operation;
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      return result;
    } finally {
      area.inFlight.remove(flightKey);
    }
  }

  Future<AiHistoryGenerationResult> _ensureOnce(
    _GenerationArea area,
    AiHistoryKey key,
    AiConsentRequest request,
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
      if (ticket == null) {
        if (_writer.store.generationClock == null) return _recheck(key);
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationHeld,
        );
      }
      if (_writer.store.generationClock == null && !request.isIsolated) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationHeld,
        );
      }
      final guard =
          _writer.store.generationClock == null
              ? null
              : AiGenerationSendGuard(
                () => _writer.validateGeneration(ticket),
                await _writer.generationFence(ticket),
              );
      if (guard != null && (!await guard.validate() || !guard.isCurrent())) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationHeld,
        );
      }

      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      final fromDaily = _generateFromDaily;
      final bytes =
          fromDaily == null
              ? null
              : await DailyAiDeletionService(
                _writer,
              ).readGenerationDaily(ticket);
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      if (fromDaily != null &&
          (bytes == null || guard == null || !guard.isCurrent())) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationHeld,
        );
      }
      Future<AiHistoryDraftOutcome?> generate() =>
          fromDaily == null ? _generate(key) : fromDaily(key, bytes!, ticket.period);

      // The Writer has released the queue before this callback is invoked.
      final AiHistoryDraftOutcome? draft;
      try {
        draft = await (guard == null ? generate() : guard.run(generate));
      } on Exception {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationUnavailable,
        );
      }
      if (request.stop case final reason?)
        return AiHistoryGenerationResult.consentDenied(reason);
      if (draft is AiHistoryDraftFailure) {
        return AiHistoryGenerationResult.communicationFailed(draft.failure);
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

      final comment = await finishAiLocalAddress(
        draft.comment,
        _localAddress,
        request,
      );
      if (request.stop case final reason?) {
        return AiHistoryGenerationResult.consentDenied(reason);
      }
      if (comment == null || comment.trim().isEmpty) {
        return AiHistoryGenerationResult.communicationFailed(
          const AiCommunicationEmptyComment(),
        );
      }

      if (guard != null && (!await guard.validate() || !guard.isCurrent())) {
        return const AiHistoryGenerationResult(
          AiHistoryGenerationStatus.generationHeld,
        );
      }
      final AiHistoryCommitStatus outcome;
      try {
        outcome = await _writer.commitGenerated(
          ticket,
          AppendAiHistoryRow({
            'date': key.date,
            'type': key.type,
            'comment': comment,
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
      String? visibleComment = comment;
      if (fromDaily != null &&
          (outcome == AiHistoryCommitStatus.committed ||
              outcome == AiHistoryCommitStatus.committedPendingCleanup)) {
        final view =
            await ManagedAiHistoryReader(_writer.store, _writer.markers).read();
        if (view.savedComment(key.date, key.type) != comment)
          visibleComment = null;
      }
      return switch (outcome) {
        AiHistoryCommitStatus.committed => AiHistoryGenerationResult(
          AiHistoryGenerationStatus.committed,
          comment: visibleComment,
          newlyCommitted: true,
        ),
        AiHistoryCommitStatus.committedPendingCleanup =>
          AiHistoryGenerationResult(
            AiHistoryGenerationStatus.committedPendingCleanup,
            comment: visibleComment,
            newlyCommitted: true,
          ),
        AiHistoryCommitStatus.failedBeforeReplacement =>
          const AiHistoryGenerationResult(
            AiHistoryGenerationStatus.failedBeforeReplacement,
          ),
        AiHistoryCommitStatus.blocked =>
          guard == null
              ? await _recheck(key)
              : const AiHistoryGenerationResult(
                AiHistoryGenerationStatus.generationHeld,
              ),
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

typedef _UnconfirmedReplacement =
    ({AiHistoryReplacementTicket ticket, String comment, Object session});

final class _GenerationArea {
  final replacements =
      <(AiHistoryKey, Object), Future<AiHistoryGenerationResult>>{};
  final unconfirmedReplacements = <AiHistoryKey, _UnconfirmedReplacement>{};
  final inFlight =
      <(AiHistoryKey, Object), Future<AiHistoryGenerationResult>>{};
  final unconfirmed = <AiHistoryKey>{};
  bool recoveryRequired = false;
}
