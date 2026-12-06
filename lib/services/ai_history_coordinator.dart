part of 'ai_history_store.dart';

/// Identifies an eligible target before the caller starts generation.
/// This is an observation, not a reservation that excludes other operations.
final class AiHistoryGenerationTicket {
  const AiHistoryGenerationTicket._(
    this._area,
    this.key,
    this.managementId,
    this.generation,
  );

  final String _area;
  final AiHistoryKey key;
  final String managementId;
  final int generation;
}

enum _HistoryOperation { initialize, recover, mutate, read, prepare }

final class _HistoryRequest {
  const _HistoryRequest(this.operation, {this.mutation, this.ticket, this.key});

  final _HistoryOperation operation;
  final AiHistoryMutation? mutation;
  final AiHistoryGenerationTicket? ticket;
  final AiHistoryKey? key;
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
    return _serialize(
      () => _execute(writer, request),
      changesVisibility:
          request.operation != _HistoryOperation.read &&
          request.operation != _HistoryOperation.prepare,
    );
  }

  Future<T> _serialize<T>(
    Future<T> Function() operation, {
    bool changesVisibility = false,
  }) {
    Future<T> runExclusive() =>
        runZoned(operation, zoneValues: {_activeArea: area});
    // Listeners may enqueue a fresh read. Notify them outside the guarded
    // operation's zone so they do not inherit its reentrancy marker.
    final next = _tail.then(
      (_) =>
          changesVisibility
              ? _trackAiHistoryChanges(runExclusive)
              : runExclusive(),
    );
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
      case _HistoryOperation.prepare:
        if (_needsRecovery) return null;
        final snapshot = await writer.store.readSnapshot(
          marker: await writer.markers.read(),
        );
        final key = request.key!;
        if (await _deletionHolds(writer.store, key)) return null;
        if (snapshot.inspection.status != AiHistoryStatus.managed ||
            snapshot.classifyKey(key.date, key.type) !=
                AiHistoryKeyStatus.missing) {
          return null;
        }
        return AiHistoryGenerationTicket._(
          area,
          key,
          snapshot.inspection.managementId!,
          snapshot.inspection.generation!,
        );
      case _HistoryOperation.recover:
        final outcome = await _AiHistoryRecovery(writer).recover();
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
        return outcome;
      case _HistoryOperation.initialize:
      case _HistoryOperation.mutate:
        if (_needsRecovery) return AiHistoryCommitStatus.blocked;
        final mutation = request.mutation;
        if (mutation case AppendAiHistoryRow(:final row)) {
          final key = normalizeAiHistoryKey(
            row['date'] ?? '',
            row['type'] ?? '',
          );
          if (key == null || await _deletionHolds(writer.store, key)) {
            return AiHistoryCommitStatus.blocked;
          }
        }
        final outcome = await writer._commit(
          mutation,
          ticket: request.ticket,
          area: area,
        );
        _needsRecovery =
            outcome == AiHistoryCommitStatus.recoveryRequired ||
            outcome == AiHistoryCommitStatus.committedPendingCleanup;
        return outcome;
    }
  }
}
