import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AiConsentState { unset, granted, denied, withdrawn }

enum AiConsentAvailability {
  uninitialized,
  permitted,
  confirmationRequired,
  noConsent,
  stopped,
  versionMismatch,
  unverified,
}

enum AiConsentUseStatus {
  permitted,
  cancelled,
  blocked,
  superseded,
  saveFailed,
  unverified,
}

enum AiConsentChangeStatus { committed, superseded, saveFailed, unverified }

final class AiConsentRecord {
  const AiConsentRecord._(
    this.state,
    this.documentVersion,
    this.changedAt,
    this.changeId,
  );

  static const _schemaVersion = 1;
  final AiConsentState state;
  final int documentVersion;
  final DateTime changedAt;
  final String changeId;

  String _encode() => jsonEncode({
    'schemaVersion': _schemaVersion,
    'state': state.name,
    'documentVersion': documentVersion,
    'changedAt': changedAt.toIso8601String(),
    'changeId': changeId,
  });

  static AiConsentRecord _decode(String encoded) {
    final data = jsonDecode(encoded);
    if (data is! Map<String, dynamic> ||
        data.length != 5 ||
        data['schemaVersion'] is! int ||
        data['schemaVersion'] != _schemaVersion) {
      throw const FormatException('Invalid consent record');
    }
    final state = switch (data['state']) {
      'granted' => AiConsentState.granted,
      'denied' => AiConsentState.denied,
      'withdrawn' => AiConsentState.withdrawn,
      _ => throw const FormatException('Invalid consent state'),
    };
    final version = data['documentVersion'];
    final rawTime = data['changedAt'];
    final time = rawTime is String ? DateTime.tryParse(rawTime) : null;
    final id = data['changeId'];
    if (version is! int ||
        version < 1 ||
        time == null ||
        !time.isUtc ||
        time.toIso8601String() != rawTime ||
        id is! String ||
        !_changeIdPattern.hasMatch(id)) {
      throw const FormatException('Invalid consent fields');
    }
    return AiConsentRecord._(state, version, time, id);
  }
}

typedef AiConsentSnapshot =
    ({
      AiConsentRecord? record,
      AiConsentAvailability availability,
      bool verifiedStop,
    });

final class AiConsentChangeResult {
  const AiConsentChangeResult(this.status, this.snapshot);

  final AiConsentChangeStatus status;
  final AiConsentSnapshot snapshot;
}

final class AiConsentToken {
  const AiConsentToken._(this.documentVersion, this.changeId, this._lifetime);

  final int documentVersion;
  final String changeId;
  final Object _lifetime;
}

/// A read must fetch the stored value. Null means the key is absent.
/// Storage failures, including an unsuccessful backend write, must throw.
abstract interface class AiConsentStore {
  Future<String?> readRecord();
  Future<String?> readStopMarker();
  Future<void> writeRecord(String value);
  Future<void> writeStopMarker(String value);
  Future<void> clearStopMarker();
}

/// Explicit adapter for normal app settings. An isolated composition supplies
/// its own AiConsentStore and never resolves preferences through this service.
final class PreferencesAiConsentStore implements AiConsentStore {
  const PreferencesAiConsentStore(this._preferences);

  static const recordKey = 'ai_consent_record_v1';
  static const stopKey = 'ai_consent_stop_v1';
  final SharedPreferences _preferences;

  Future<String?> _read(String key) async {
    await _preferences.reload();
    return _preferences.getString(key);
  }

  Future<void> _write(String key, String value) async {
    if (!await _preferences.setString(key, value)) {
      throw const _ConsentStorageFailure();
    }
  }

  @override
  Future<String?> readRecord() => _read(recordKey);

  @override
  Future<String?> readStopMarker() => _read(stopKey);

  @override
  Future<void> writeRecord(String value) => _write(recordKey, value);

  @override
  Future<void> writeStopMarker(String value) => _write(stopKey, value);

  @override
  Future<void> clearStopMarker() async {
    if (!await _preferences.remove(stopKey)) {
      throw const _ConsentStorageFailure();
    }
  }
}

class _ConsentStorageFailure implements Exception {
  const _ConsentStorageFailure();
}

final _changeIdPattern = RegExp(r'^[0-9a-f]{32}$');

String _createChangeId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

/// One instance owns consent transitions for a single storage area.
final class AiConsentService {
  AiConsentService(PreferencesAiConsentStore store)
    : this._(store, currentDocumentVersion, DateTime.now);

  AiConsentService.forTesting(
    AiConsentStore store, {
    int documentVersion = currentDocumentVersion,
    DateTime Function() now = DateTime.now,
  }) : this._(_isolatedStore(store), documentVersion, now);

  static AiConsentStore _isolatedStore(AiConsentStore store) {
    if (store is PreferencesAiConsentStore) {
      throw ArgumentError('An isolated consent store is required');
    }
    return store;
  }

  AiConsentService._(this._store, this.documentVersion, this._now) {
    if (documentVersion < 1) throw ArgumentError.value(documentVersion);
  }

  /// Version of the user-facing disclosure, independent of API policy/schema.
  static const currentDocumentVersion = 1;

  final AiConsentStore _store;
  final int documentVersion;
  final DateTime Function() _now;
  Object _lifetime = Object();
  Future<void> _tail = Future.value();
  Future<void>? _initialization;
  int _revision = 0;
  int _confirmationRevision = 0;
  final _snapshots = ValueNotifier<AiConsentSnapshot>((
    record: null,
    availability: AiConsentAvailability.uninitialized,
    verifiedStop: false,
  ));

  ValueListenable<AiConsentSnapshot> get snapshots => _snapshots;
  AiConsentSnapshot get _snapshot => _snapshots.value;
  set _snapshot(AiConsentSnapshot value) => _snapshots.value = value;

  bool get usesIsolatedStore => _store is! PreferencesAiConsentStore;

  AiConsentSnapshot get snapshot => _snapshot;
  AiConsentState get state => _snapshot.record?.state ?? AiConsentState.unset;

  Future<void> initialize() =>
      _initialization ??= _enqueue(() async {
        // A late startup read cannot revive an earlier consent after any request.
        if (_revision != 0) return;
        final loaded = await _load();
        if (_revision == 0) _snapshot = loaded;
      });

  AiConsentToken? issueToken() {
    final record = _snapshot.record;
    if (_snapshot.availability != AiConsentAvailability.permitted ||
        record == null) {
      return null;
    }
    return AiConsentToken._(record.documentVersion, record.changeId, _lifetime);
  }

  bool isCurrent(AiConsentToken token) =>
      _snapshot.availability == AiConsentAvailability.permitted &&
      identical(token._lifetime, _lifetime) &&
      token.documentVersion == documentVersion &&
      token.changeId == _snapshot.record?.changeId;

  /// Only call after an explicit decision to start a new AI operation.
  /// Reading consent or restoring a service never grants session permission.
  Future<AiConsentUseStatus> confirmUse({required bool confirmed}) {
    if (!confirmed) {
      _confirmationRevision++;
      if (_snapshot.availability == AiConsentAvailability.permitted) {
        _invalidateRequests();
        _snapshot = (
          record: _snapshot.record,
          verifiedStop: false,
          availability: AiConsentAvailability.confirmationRequired,
        );
      }
      return Future.value(AiConsentUseStatus.cancelled);
    }
    final revision = _revision;
    final confirmation = _confirmationRevision;
    return _enqueue(() => _confirmUse(revision, confirmation));
  }

  Future<AiConsentUseStatus> _confirmUse(int revision, int confirmation) async {
    bool current() =>
        revision == _revision && confirmation == _confirmationRevision;
    if (!current()) return AiConsentUseStatus.superseded;
    if (_snapshot.availability == AiConsentAvailability.permitted) {
      return AiConsentUseStatus.permitted;
    }
    final record = _snapshot.record;
    if (record == null ||
        _snapshot.availability != AiConsentAvailability.confirmationRequired) {
      return AiConsentUseStatus.blocked;
    }
    final loaded = await _load();
    if (!current()) return AiConsentUseStatus.superseded;
    if (loaded.availability != AiConsentAvailability.confirmationRequired ||
        loaded.record?._encode() != record._encode()) {
      _snapshot = (
        record: record,
        verifiedStop: false,
        availability: AiConsentAvailability.unverified,
      );
      return AiConsentUseStatus.unverified;
    }

    // Leave this marker in place throughout the session and across termination.
    final marker = _sessionMarker(record);
    final failure = await _writeAndVerify(
      () => _store.writeStopMarker(marker),
      _store.readStopMarker,
      marker,
    );
    if (!current()) return AiConsentUseStatus.superseded;
    final recordMatches = await _matches(_store.readRecord, record._encode());
    if (!current()) return AiConsentUseStatus.superseded;
    if (failure != null || !recordMatches) {
      _snapshot = (
        record: record,
        verifiedStop: false,
        availability: AiConsentAvailability.unverified,
      );
      return failure == AiConsentChangeStatus.saveFailed
          ? AiConsentUseStatus.saveFailed
          : AiConsentUseStatus.unverified;
    }
    _snapshot = (
      record: record,
      availability: AiConsentAvailability.permitted,
      verifiedStop: false,
    );
    return AiConsentUseStatus.permitted;
  }

  static String _sessionMarker(AiConsentRecord record) =>
      'session:${record.changeId}';

  Future<AiConsentChangeResult> grant() => _change(AiConsentState.granted);

  Future<AiConsentChangeResult> deny() => _change(AiConsentState.denied);

  Future<AiConsentChangeResult> withdraw() => _change(AiConsentState.withdrawn);

  final _invalidations = <void Function()>{};

  void _invalidateRequests() {
    _lifetime = Object();
    final callbacks = _invalidations.toList();
    _invalidations.clear();
    for (final callback in callbacks) {
      try {
        callback();
      } catch (_) {
        // Transport cancellation is best effort; the old token is invalid.
      }
    }
  }

  Future<AiConsentChangeResult> _change(AiConsentState state) {
    final revision = ++_revision;
    _invalidateRequests();
    _snapshot = (
      record: _snapshot.record,
      verifiedStop: false,
      availability: AiConsentAvailability.stopped,
    );
    return _enqueue(() => _persist(state, revision));
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<AiConsentSnapshot> _load() async {
    try {
      final marker = await _store.readStopMarker();
      final raw = await _store.readRecord();
      final record = raw == null ? null : AiConsentRecord._decode(raw);
      if (marker != null &&
          !(record != null && marker == _sessionMarker(record))) {
        return (
          record: record,
          verifiedStop:
              record != null &&
              marker == record.changeId &&
              (record.state == AiConsentState.denied ||
                  record.state == AiConsentState.withdrawn),
          availability:
              _changeIdPattern.hasMatch(marker)
                  ? AiConsentAvailability.stopped
                  : AiConsentAvailability.unverified,
        );
      }
      return (
        record: record,
        verifiedStop: false,
        availability:
            record == null
                ? AiConsentAvailability.noConsent
                : record.documentVersion != documentVersion
                ? AiConsentAvailability.versionMismatch
                : record.state == AiConsentState.granted
                ? AiConsentAvailability.confirmationRequired
                : AiConsentAvailability.noConsent,
      );
    } catch (_) {
      return (
        record: null,
        availability: AiConsentAvailability.unverified,
        verifiedStop: false,
      );
    }
  }

  Future<AiConsentChangeResult> _persist(
    AiConsentState state,
    int revision,
  ) async {
    if (revision != _revision) return _superseded();
    final AiConsentRecord record;
    try {
      record = AiConsentRecord._(
        state,
        documentVersion,
        _now().toUtc(),
        _createChangeId(),
      );
    } catch (_) {
      return _result(AiConsentChangeStatus.saveFailed);
    }
    if (revision != _revision) return _superseded();
    final encoded = record._encode();
    final id = record.changeId;

    // Also guard grants: an interrupted or unverified grant must not be active.
    var failure = await _writeAndVerify(
      () => _store.writeStopMarker(id),
      _store.readStopMarker,
      id,
    );
    if (revision != _revision) return _superseded();
    if (failure != null) return _result(failure);

    failure = await _writeAndVerify(
      () => _store.writeRecord(encoded),
      _store.readRecord,
      encoded,
    );
    if (revision != _revision) return _superseded();
    if (failure != null) return _result(failure);

    if (state == AiConsentState.granted) {
      // Verify the same stop marker immediately before clearing it.
      if (!await _matches(_store.readStopMarker, id)) {
        return revision == _revision
            ? _result(AiConsentChangeStatus.unverified)
            : _superseded();
      }
      if (revision != _revision) return _superseded();
      failure = await _writeAndVerify(
        _store.clearStopMarker,
        _store.readStopMarker,
        null,
      );
      if (failure != null || revision != _revision) {
        // A backend may apply a write and then report an error. Restore the
        // barrier before allowing the next queued transition to run.
        await _writeAndVerify(
          () => _store.writeStopMarker(id),
          _store.readStopMarker,
          id,
        );
        return revision != _revision ? _superseded() : _result(failure!);
      }
      if (!await _matches(_store.readRecord, encoded)) {
        await _writeAndVerify(
          () => _store.writeStopMarker(id),
          _store.readStopMarker,
          id,
        );
        return revision != _revision
            ? _superseded()
            : _result(AiConsentChangeStatus.unverified);
      }
      if (revision != _revision) {
        await _writeAndVerify(
          () => _store.writeStopMarker(id),
          _store.readStopMarker,
          id,
        );
        return _superseded();
      }
    } else {
      final matches = await _matches(_store.readStopMarker, id);
      if (revision != _revision) return _superseded();
      if (!matches) return _result(AiConsentChangeStatus.unverified);
    }

    _snapshot = (
      record: record,
      verifiedStop: state != AiConsentState.granted,
      availability:
          state == AiConsentState.granted
              ? AiConsentAvailability.confirmationRequired
              : AiConsentAvailability.stopped,
    );
    return _result(AiConsentChangeStatus.committed);
  }

  Future<bool> _matches(
    Future<String?> Function() read,
    String? expected,
  ) async {
    try {
      return await read() == expected;
    } catch (_) {
      return false;
    }
  }

  Future<AiConsentChangeStatus?> _writeAndVerify(
    Future<void> Function() write,
    Future<String?> Function() read,
    String? expected,
  ) async {
    try {
      await write();
    } catch (_) {
      return AiConsentChangeStatus.saveFailed;
    }
    return await _matches(read, expected)
        ? null
        : AiConsentChangeStatus.unverified;
  }

  AiConsentChangeResult _result(AiConsentChangeStatus status) =>
      AiConsentChangeResult(status, _snapshot);

  AiConsentChangeResult _superseded() =>
      _result(AiConsentChangeStatus.superseded);
}

enum AiRequestStop {
  notConsented,
  confirmationRequired,
  stopped,
  unsafe,
  expired,
}

/// The same capability follows one request through material preparation,
/// retries and commit. No layer can refresh an expired request.
final class AiConsentRequest {
  AiConsentRequest._(this._owner, this._token, this.denial);

  final AiConsentService? _owner;
  final AiConsentToken? _token;
  final AiRequestStop? denial;

  static final _requestKey = Object();
  static final _legacyKey = Object();
  static final _managedKey = Object();
  static AiConsentService? _normal;

  /// Set once during normal app composition. Managed areas never use it.
  static void bindNormal(AiConsentService service) {
    if (_normal != null && !identical(_normal, service)) {
      throw StateError('Normal AI consent already bound');
    }
    _normal = service;
  }

  static AiConsentRequest? get current =>
      Zone.current[_requestKey] as AiConsentRequest?;

  static T withLegacyConsent<T>(AiConsentService service, T Function() run) =>
      runZoned(run, zoneValues: {_legacyKey: service});

  static AiConsentService? get legacyOwner =>
      inManagedRequest
          ? null
          : Zone.current[_legacyKey] as AiConsentService? ?? _normal;

  bool get isIsolated => _owner?.usesIsolatedStore == true;

  static bool get allowsLegacyFixture =>
      kDebugMode && (Zone.current[_legacyKey] as AiConsentService?)?.usesIsolatedStore == true;

  static bool get inManagedRequest => Zone.current[_managedKey] == true;

  static AiConsentRequest legacy() =>
      inManagedRequest ? capture(null) : current ?? capture(legacyOwner);

  static AiConsentRequest capture(AiConsentService? service) {
    final token = service?.issueToken();
    if (token != null) return AiConsentRequest._(service, token, null);
    final denial = switch (service?.snapshot.availability) {
      AiConsentAvailability.noConsent ||
      AiConsentAvailability.versionMismatch => AiRequestStop.notConsented,
      AiConsentAvailability.confirmationRequired =>
        AiRequestStop.confirmationRequired,
      AiConsentAvailability.stopped => AiRequestStop.stopped,
      _ => AiRequestStop.unsafe,
    };
    return AiConsentRequest._(service, null, denial);
  }

  bool belongsTo(AiConsentService? service) => identical(_owner, service);

  AiRequestStop? get stop =>
      denial ?? (_owner!.isCurrent(_token!) ? null : AiRequestStop.expired);

  // Tokens from the same owner and session can share a pending operation.
  Object get sharingKey => _token?._lifetime ?? this;

  T run<T>(T Function() action, {bool managed = false}) => runZoned(
    action,
    zoneValues: {_requestKey: this, if (managed) _managedKey: true},
  );

  void Function() onInvalidated(void Function() cancel) {
    if (stop != null) {
      cancel();
      return () {};
    }
    final listeners = _owner!._invalidations;
    listeners.add(cancel);
    return () => listeners.remove(cancel);
  }
}
