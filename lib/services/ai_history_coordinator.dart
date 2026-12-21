part of 'ai_history_store.dart';

/// Identifies an eligible target before the caller starts generation.
/// This is an observation, not a reservation that excludes other operations.
final class AiHistoryGenerationTicket {
  const AiHistoryGenerationTicket._(
    this._area,
    this.key,
    this.managementId,
    this.generation,
    this._inputId,
    this._policyRevision,
    this.period,
    this._periodDates,
  );

  final String _area;
  final AiHistoryKey key;
  final String managementId;
  final int generation;
  final String? _inputId;
  final int _policyRevision;
  final AiPeriodCoverage? period;
  final Set<String>? _periodDates;

  bool _matchesInput(_InputEvidence? proof) =>
      _inputId == proof?.id &&
      period == proof?.period &&
      (period == null || setEquals(_periodDates, proof?.dates));
}

/// A one-use observation of a single saved row. No lock is held by the caller.
final class AiHistoryReplacementTicket {
  const AiHistoryReplacementTicket._(
    this._area,
    this._ownerId,
    this.operationId,
    this.key,
    this.managementId,
    this.generation,
    this._fingerprint,
  );

  final String _area;
  final String _ownerId;
  final String operationId;
  final AiHistoryKey key;
  final String managementId;
  final int generation;
  final String _fingerprint;
}

enum _HistoryOperation {
  initialize,
  recover,
  mutate,
  read,
  prepare,
  prepareReplacement,
  reconcileReplacement,
  inspectReplacement,
  validateGeneration,
}

final class _HistoryRequest {
  const _HistoryRequest(
    this.operation, {
    this.mutation,
    this.ticket,
    this.key,
    this.replacement,
    this.deletionView,
  });

  final _HistoryOperation operation;
  final AiHistoryMutation? mutation;
  final AiHistoryGenerationTicket? ticket;
  final AiHistoryKey? key;
  final AiHistoryReplacementTicket? replacement;
  final ManagedAiHistoryView? deletionView;
}

final class _HistoryEndpoint {
  const _HistoryEndpoint(this.area, this.port, this.local);

  final String area;
  final SendPort port;
  final _HistoryCoordinator? local;

  Future<Object?> run(AiHistoryWriter writer, _HistoryRequest request) async {
    if (Zone.current[_HistoryCoordinator._activeArea] == area) {
      throw StateError('Reentrant AI history operation');
    }
    final owner = local;
    if (owner != null) return owner.enqueue(writer, request);

    final reply = ReceivePort();
    try {
      port.send((reply.sendPort, request));
      final result = await reply.first.timeout(const Duration(seconds: 60));
      if (result is! (Object?,)) {
        throw StateError('AI history owner could not complete the request');
      }
      return result.$1;
    } finally {
      reply.close();
    }
  }
}

/// The name server elects one owner across isolates in the same Flutter engine.
/// A separate process or Flutter engine must not write this directory.
final class _HistoryCoordinator {
  _HistoryCoordinator(this.area, this.ownerWriter) {
    inbox = RawReceivePort(_receive)..keepIsolateAlive = false;
  }

  static const _activeArea = #aiHistoryActiveArea;
  static final _owners = <String, _HistoryCoordinator>{};

  final String area;
  final AiHistoryWriter ownerWriter;
  late final RawReceivePort inbox;
  Future<void> _tail = Future.value();
  bool _needsRecovery = false;
  int _dailyRevision = 0;
  int _generationRevision = 0;
  final _materialRequests = Expando<AiConsentRequest>();
  final _ownerId = _operationId();
  final _replacements = <AiHistoryKey, String>{};
  // Keep historical proof separately from the lifetime of a visible row.
  final _replacementReceipts = <String, _HistoryJournal>{};
  final _replacementProofs =
      <
        String,
        ({AiHistoryCommitStatus commit, int revision, String? fingerprint})
      >{};
  final _keyRevisions = <AiHistoryKey, int>{};
  int _revision = 0;
  int _resetRevision = 0;
  AiHistoryMarker? _verifiedMarker;

  void _touchReplacement(AiHistoryKey? key) {
    if (key == null) return;
    _replacements.remove(key);
    _keyRevisions[key] = ++_revision;
  }

  void _forgetReplacementContinuity() {
    _replacements.clear();
    _keyRevisions.clear();
    _resetRevision = ++_revision;
    _verifiedMarker = null;
  }

  void _rememberReplacement(
    _HistoryJournal journal,
    AiHistoryCommitStatus commit, {
    String? fingerprint,
  }) {
    _replacementReceipts[journal.id] = journal;
    _replacementProofs[journal.id] = (
      commit: commit,
      revision: _revision,
      fingerprint: fingerprint,
    );
    if (_replacementReceipts.length > 64) {
      final expired = _replacementReceipts.keys.first;
      _replacementReceipts.remove(expired);
      _replacementProofs.remove(expired);
    }
  }

  static Future<_HistoryEndpoint> resolve(AiHistoryWriter writer) async {
    // Canonical paths make directory aliases and symbolic links share one owner.
    final area = await writer.store.directory.resolveSymbolicLinks();
    final name = 'ai-history-writer:$area';
    var port = IsolateNameServer.lookupPortByName(name);
    if (port == null) {
      if (RootIsolateToken.instance == null) {
        throw StateError('AI history owner has not been bound');
      }
      final candidate = _HistoryCoordinator(area, writer);
      if (IsolateNameServer.registerPortWithName(
        candidate.inbox.sendPort,
        name,
      )) {
        _owners[area]?.inbox.close();
        _owners[area] = candidate;
        port = candidate.inbox.sendPort;
      } else {
        candidate.inbox.close();
        port = IsolateNameServer.lookupPortByName(name);
        if (port == null) throw StateError('AI history owner unavailable');
      }
    }
    final candidate = _owners[area];
    return _HistoryEndpoint(
      area,
      port,
      candidate?.inbox.sendPort == port ? candidate : null,
    );
  }

  void _receive(Object? message) async {
    if (message is! (SendPort, _HistoryRequest)) return;
    final (reply, request) = message;
    try {
      reply.send((await enqueue(ownerWriter, request),));
    } catch (_) {
      reply.send(null);
    }
  }

  Future<Object?> enqueue(AiHistoryWriter writer, _HistoryRequest request) {
    final view = request.deletionView;
    return _serialize(
      () => _execute(writer, request),
      reject:
          view == null
              ? null
              : () {
                final mutation = request.mutation! as DeleteAiHistoryKeys;
                return mutation.keys.every(
                      (key) =>
                          view.classifyKey(key.date, key.type) ==
                          AiHistoryKeyStatus.saved,
                    )
                    ? null
                    : AiHistoryCommitStatus.blocked;
              },
      changesVisibility:
          request.operation != _HistoryOperation.read &&
          request.operation != _HistoryOperation.prepare &&
          request.operation != _HistoryOperation.prepareReplacement &&
          request.operation != _HistoryOperation.reconcileReplacement &&
          request.operation != _HistoryOperation.inspectReplacement &&
          request.operation != _HistoryOperation.validateGeneration,
    );
  }

  Future<T> _serialize<T>(
    Future<T> Function() operation, {
    bool changesVisibility = false,
    T? Function()? reject,
  }) {
    Future<T> runExclusive() =>
        runZoned(operation, zoneValues: {_activeArea: area});
    // Listeners may enqueue a fresh read. Notify them outside the guarded
    // operation's zone so they do not inherit its reentrancy marker.
    final next = _tail.then((_) {
      final rejected = reject?.call();
      if (rejected != null) return Future.value(rejected);
      return changesVisibility
          ? _trackAiHistoryChanges(runExclusive)
          : runExclusive();
    });
    // An exceptional operation must release the queue for subsequent requests.
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<Object?> _execute(
    AiHistoryWriter writer,
    _HistoryRequest request,
  ) async {
    switch (request.operation) {
      case _HistoryOperation.read:
        return writer.store.readSnapshot(marker: await writer.markers.read());
      case _HistoryOperation.validateGeneration:
      case _HistoryOperation.prepare:
        final validating =
            request.operation == _HistoryOperation.validateGeneration;
        final ticket = request.ticket;
        Object? rejected() => validating ? false : null;
        if (_needsRecovery) return rejected();
        final snapshot = await writer.store.readSnapshot(
          marker: await writer.markers.read(),
        );
        final key = request.key ?? ticket!.key;
        if (await _deletionHolds(writer.store, key)) return rejected();
        if (snapshot.inspection.status != AiHistoryStatus.managed ||
            snapshot.classifyKey(key.date, key.type) !=
                AiHistoryKeyStatus.missing) {
          return rejected();
        }
        final enforce =
            writer.store.generationClock != null ||
            snapshot.hasGenerationBoundary;
        final proof =
            !enforce || writer.store.generationClock == null
                ? null
                : await _eligibleInput(writer.store, snapshot, key);
        if (enforce && proof == null) return rejected();
        if (validating) {
          return ticket!.managementId == snapshot.inspection.managementId &&
              ticket._area == area &&
              ticket._matchesInput(proof) &&
              (!enforce || ticket._policyRevision == _generationRevision);
        }
        return AiHistoryGenerationTicket._(
          area,
          key,
          snapshot.inspection.managementId!,
          snapshot.inspection.generation!,
          proof?.id,
          _generationRevision,
          proof?.period,
          proof?.period == null ? null : Set.unmodifiable(proof!.dates),
        );
      case _HistoryOperation.prepareReplacement:
        if (_needsRecovery || !ownerWriter.store.allowGeneratedWrites)
          return null;
        try {
          final key = request.key!;
          final marker = await writer.markers.read();
          final snapshot = await writer.store.readSnapshot(marker: marker);
          final row = _uniqueReplacementRow(snapshot, key);
          if (row == null || await _deletionHolds(writer.store, key))
            return null;
          if (!_sameMarker(_verifiedMarker, marker)) {
            _forgetReplacementContinuity();
            _verifiedMarker = marker;
          }
          final ticket = AiHistoryReplacementTicket._(
            area,
            _ownerId,
            _operationId(),
            key,
            snapshot.inspection.managementId!,
            snapshot.inspection.generation!,
            _replacementFingerprint(row),
          );
          _replacements[key] = ticket.operationId;
          return ticket;
        } on Exception {
          return null;
        }
      case _HistoryOperation.reconcileReplacement:
        return _reconcileReplacement(writer, request.replacement!);
      case _HistoryOperation.inspectReplacement:
        return _inspectReplacement(writer, request.replacement!);
      case _HistoryOperation.recover:
        _generationRevision++;
        final journal = await _pendingReplacement(writer);
        final outcome = await _AiHistoryRecovery(writer).recover();
        // Startup may only verify that there is no journal while other keys
        // are generating. Recovery that might have changed history expires tickets.
        if (outcome != AiHistoryCommitStatus.noPendingOperation) {
          _forgetReplacementContinuity();
        }
        switch (outcome) {
          case AiHistoryCommitStatus.committed:
          case AiHistoryCommitStatus.failedBeforeReplacement:
            _needsRecovery = false;
          case AiHistoryCommitStatus.recoveryRequired:
          case AiHistoryCommitStatus.committedPendingCleanup:
            _needsRecovery = true;
          case AiHistoryCommitStatus.noPendingOperation:
          case AiHistoryCommitStatus.blocked:
            break;
        }
        if (journal != null &&
            (outcome == AiHistoryCommitStatus.committed ||
                outcome == AiHistoryCommitStatus.committedPendingCleanup)) {
          _rememberReplacement(journal, outcome);
        }
        return outcome;
      case _HistoryOperation.initialize:
      case _HistoryOperation.mutate:
        if (request.ticket?._inputId != null &&
            request.ticket!._policyRevision != _generationRevision) {
          return AiHistoryCommitStatus.blocked;
        }
        if (_needsRecovery) return AiHistoryCommitStatus.blocked;
        final authorization = AiConsentRequest.current;
        if ((request.ticket != null || request.replacement != null) &&
            (authorization == null || authorization.stop != null)) {
          return AiHistoryCommitStatus.blocked;
        }
        final mutation = request.mutation;
        if (!ownerWriter.store.allowGeneratedWrites) {
          if (mutation is _ReplaceAiHistoryComment)
            return AiHistoryCommitStatus.blocked;
          if (mutation is AppendAiHistoryRow &&
              (request.ticket?._inputId == null ||
                  ownerWriter.generationConsent == null ||
                  authorization == null ||
                  !authorization.belongsTo(ownerWriter.generationConsent) ||
                  !identical(
                    _materialRequests[request.ticket!],
                    authorization,
                  ))) {
            return AiHistoryCommitStatus.blocked;
          }
        }
        switch (mutation) {
          case AppendAiHistoryRow(:final row):
            if (!ownerWriter.store.allowGeneratedWrites) {
              _materialRequests[request.ticket!] = null;
            }
            final key = normalizeAiHistoryKey(
              row['date'] ?? '',
              row['type'] ?? '',
            );
            if (key == null) return AiHistoryCommitStatus.blocked;
            _touchReplacement(key);
            if (await _deletionHolds(writer.store, key)) {
              return AiHistoryCommitStatus.blocked;
            }
          case DeleteAiHistoryKey(:final date, :final type):
            _touchReplacement(normalizeAiHistoryKey(date, type));
          case DeleteAiHistoryKeys(:final keys):
            for (final key in keys) {
              _touchReplacement(normalizeAiHistoryKey(key.date, key.type));
            }
          case _ReplaceAiHistoryComment():
            final ticket = request.replacement;
            if (ticket == null ||
                ticket._area != area ||
                ticket._ownerId != _ownerId ||
                _replacements[ticket.key] != ticket.operationId) {
              return AiHistoryCommitStatus.blocked;
            }
            // Check the caller's reservation first, then consume it even if
            // validation or persistence subsequently fails.
            _touchReplacement(ticket.key);
            if (await _deletionHolds(writer.store, ticket.key)) {
              return AiHistoryCommitStatus.blocked;
            }
          case _InstallGenerationBoundary():
          case null:
            _forgetReplacementContinuity();
        }
        _generationRevision++;
        _HistoryJournal? replacementJournal;
        String? replacementFingerprint;
        final outcome = await writer._commit(
          mutation,
          ticket: request.ticket,
          replacement: request.replacement,
          deletionView: request.deletionView,
          area: area,
          onVerified: (previous, next, journal, fingerprint) {
            if (!_sameMarker(_verifiedMarker, previous)) {
              _forgetReplacementContinuity();
            }
            _verifiedMarker = next;
            replacementJournal = journal;
            replacementFingerprint = fingerprint;
          },
        );
        final journal = replacementJournal;
        if (journal != null &&
            (outcome == AiHistoryCommitStatus.committed ||
                outcome == AiHistoryCommitStatus.committedPendingCleanup)) {
          _rememberReplacement(
            journal,
            outcome,
            fingerprint: replacementFingerprint,
          );
        }
        _needsRecovery =
            outcome == AiHistoryCommitStatus.recoveryRequired ||
            outcome == AiHistoryCommitStatus.committedPendingCleanup;
        return outcome;
    }
  }

  Future<AiHistoryReplacementEvidence> _inspectReplacement(
    AiHistoryWriter writer,
    AiHistoryReplacementTicket ticket,
  ) async {
    const unknown = (commit: null, current: false);
    if (ticket._area != area) return unknown;
    final proof = _replacementProofs[ticket.operationId];
    final journal = _replacementReceipts[ticket.operationId];
    final hasReceipt =
        proof != null &&
        journal?.next.marker?.managementId == ticket.managementId &&
        journal!.old.marker!.generation >= ticket.generation;
    final currentCommit = await _reconcileReplacement(writer, ticket);
    final exact =
        currentCommit == AiHistoryCommitStatus.committed ||
        currentCommit == AiHistoryCommitStatus.committedPendingCleanup;
    final commit = exact ? currentCommit : (hasReceipt ? proof.commit : null);
    if (commit == null) return unknown;
    final unavailable = (commit: commit, current: false);
    try {
      final key = ticket.key;
      if (hasReceipt &&
          (proof.revision < _resetRevision ||
              proof.revision < (_keyRevisions[key] ?? 0))) {
        return unavailable;
      }
      if (!hasReceipt &&
          (_resetRevision != 0 || _keyRevisions.containsKey(key))) {
        return unavailable;
      }
      if (await _deletionHolds(writer.store, key)) return unavailable;

      final marker = await writer.markers.read();
      final snapshot = await writer.store.readSnapshot(
        marker: marker,
        managedOnly: true,
      );
      final row = _uniqueReplacementRow(snapshot, key);
      if (row == null ||
          snapshot.inspection.managementId != ticket.managementId) {
        return unavailable;
      }
      if (exact) {
        // Recheck after reading the row so the exact proof cannot go stale.
        if (await _reconcileReplacement(writer, ticket) != currentCommit) {
          return unavailable;
        }
      } else if (!hasReceipt ||
          !_sameMarker(marker, _verifiedMarker) ||
          proof.fingerprint == null ||
          proof.fingerprint != _replacementFingerprint(row)) {
        return unavailable;
      }
      return (commit: commit, current: true);
    } on Exception {
      return unavailable;
    } on StateError {
      return unavailable;
    }
  }

  Future<_HistoryJournal?> _pendingReplacement(AiHistoryWriter writer) async {
    try {
      final bytes = _readableBytes(
        await writer.store._readFile(AiHistoryStore.pendingFile),
      );
      if (bytes == null) return null;
      final journal = _HistoryJournal.parse(bytes);
      return journal.replacesComment ? journal : null;
    } on Exception {
      return null;
    }
  }

  Future<AiHistoryCommitStatus> _reconcileReplacement(
    AiHistoryWriter writer,
    AiHistoryReplacementTicket ticket,
  ) async {
    if (ticket._area != area) return AiHistoryCommitStatus.blocked;
    try {
      final pending = await writer.store._readFile(AiHistoryStore.pendingFile);
      final pendingBytes = _readableBytes(pending);
      final journal =
          pendingBytes == null
              ? _replacementReceipts[ticket.operationId]
              : _HistoryJournal.parse(pendingBytes);
      if (journal == null ||
          !journal.replacesComment ||
          journal.id != ticket.operationId ||
          journal.next.marker?.managementId != ticket.managementId ||
          journal.old.marker!.generation < ticket.generation) {
        return AiHistoryCommitStatus.recoveryRequired;
      }

      final marker = await writer.markers.read();
      final csv = _readableBytes(
        await writer.store._readFile(AiHistoryStore.mainFile),
      );
      final state = _readableBytes(
        await writer.store._readFile(AiHistoryStore.stateFile),
      );
      if (!_sameMarker(marker, journal.next.marker) ||
          !_matchesArtifact(journal.next.csv, csv) ||
          !_matchesArtifact(journal.next.state, state)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }
      _HistoryVersion.fromState(marker!, csv!, state!);
      if (!await _AiHistoryRecovery(
        writer,
      )._stillCurrent(pendingBytes, csv, state, marker)) {
        return AiHistoryCommitStatus.recoveryRequired;
      }
      return pendingBytes == null
          ? AiHistoryCommitStatus.committed
          : AiHistoryCommitStatus.committedPendingCleanup;
    } on Exception {
      return AiHistoryCommitStatus.recoveryRequired;
    }
  }
}
