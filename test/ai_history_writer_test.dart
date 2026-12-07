import 'support/ai_consent_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _main = AiHistoryStore.mainFile;
const _state = AiHistoryStore.stateFile;
const _pending = AiHistoryStore.pendingFile;
const _backup = AiHistoryStore.backupFile;
const _previous = AiHistoryStore.previousBackupFile;
const _header = 'date,type,comment,score,memo,extra';
const _first = '2024/02/01,daily,first,003,memo,x';
const _kept =
    '2024-2-02, DAILY ,"quote ""and""\r\nsecond line",07,"memo, kept",extra';
const _legacy =
    '\uFEFF$_header\r\n$_first\n$_kept\r\n2024-2-1,daily,duplicate,6,,y';

class _MarkerMemory implements AiHistoryMarkerStore {
  AiHistoryMarker? value;
  int reads = 0;
  int writes = 0;
  int? mismatchAt;
  bool failSave = false;
  bool failReadAfterWrite = false;
  bool _failRead = false;
  Future<void> Function()? beforeWrite;
  Future<void> Function()? beforeRead;

  @override
  Future<AiHistoryMarker?> read() async {
    await beforeRead?.call();
    reads++;
    if (_failRead) {
      _failRead = false;
      throw const FileSystemException('fixture marker reload failure');
    }
    if (reads == mismatchAt) {
      return AiHistoryMarker(
        managementId: value!.managementId,
        generation: value!.generation + 1,
      );
    }
    return value;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async {
    await beforeWrite?.call();
    if (failSave) throw const FileSystemException('fixture marker failure');
    writes++;
    value = marker;
    _failRead = failReadAfterWrite;
  }
}

class _Fixture {
  _Fixture() : dir = Directory.systemTemp.createTempSync('ai-history-writer-') {
    addTearDown(() => dir.deleteSync(recursive: true));
  }

  final Directory dir;
  final markers = _MarkerMemory();
  AiHistoryStore get store => AiHistoryStore(dir);
  AiHistoryWriter get writer => AiHistoryWriter(store, markers);
  File file(String name) => File('${dir.path}/$name');

  void put(String name, String contents) {
    file(name)
      ..writeAsStringSync(contents)
      ..setLastModifiedSync(DateTime.utc(2001));
  }

  Future<void> initLegacy({bool backups = false}) async {
    put(_main, _legacy);
    if (backups) {
      put(_backup, '$_header\n$_first');
      put(_previous, '$_header\n2024/01/01,daily,older,06,,archive');
    }
    expect(await writer.initialize(), AiHistoryCommitStatus.committed);
  }

  Future<AiHistorySnapshot> read() async {
    final snapshot = await store.readSnapshot(marker: await markers.read());
    expect(snapshot.inspection.status, AiHistoryStatus.managed);
    return snapshot;
  }

  Map<String, dynamic> json(String name) =>
      jsonDecode(file(name).readAsStringSync()) as Map<String, dynamic>;
  Map<String, Object> files() => {
    for (final entry in dir.listSync().whereType<File>())
      entry.uri.pathSegments.last: {
        'bytes': entry.readAsBytesSync(),
        'modified': entry.lastModifiedSync(),
      },
  };
}

AppendAiHistoryRow _append(String date, [String type = 'daily']) =>
    AppendAiHistoryRow({
      'date': date,
      'type': type,
      'comment': 'Synthetic comment',
    });

enum _Fault {
  candidateCreate,
  candidateWrite,
  candidateFlush,
  verifyCandidate,
  journalWrite,
  journalRename,
  csvRename,
  stateRename,
  journalDelete,
  backupCreate,
  backupVerify,
  backupRename,
}

final class _NativeFiles extends IOOverrides {}

class _FaultFile implements File {
  _FaultFile(this.delegate, this.fault, this.inject);
  final File delegate;
  final _Fault fault;
  final void Function() inject;

  @override
  String get path => delegate.path;
  @override
  Uri get uri => delegate.uri;

  @override
  Future<bool> exists() => delegate.exists();

  bool get _backupStage => path.contains('/.ai-history-backup-');

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) {
    if ((fault == _Fault.candidateCreate && path.endsWith('-next.csv')) ||
        (fault == _Fault.backupCreate &&
            _backupStage &&
            path.endsWith('/history.csv'))) {
      inject();
      throw FileSystemException('fixture create failure', path);
    }
    return delegate.create(recursive: recursive, exclusive: exclusive);
  }

  @override
  Future<Uint8List> readAsBytes() async {
    final bytes = await delegate.readAsBytes();
    if ((fault == _Fault.verifyCandidate && path.endsWith('-next.csv')) ||
        (fault == _Fault.backupVerify &&
            _backupStage &&
            path.endsWith('/history.csv'))) {
      inject();
      return Uint8List.fromList([...bytes, 32]);
    }
    return bytes;
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    if ((fault == _Fault.journalWrite && path.endsWith('-pending.json')) ||
        (fault == _Fault.candidateWrite && path.endsWith('-next.csv'))) {
      inject();
      throw FileSystemException('fixture write failure', path);
    }
    if (fault == _Fault.candidateFlush && flush && path.endsWith('-next.csv')) {
      await delegate.writeAsBytes(bytes, mode: mode);
      inject();
      throw FileSystemException('fixture flush failure after write', path);
    }
    return delegate.writeAsBytes(bytes, mode: mode, flush: flush);
  }

  @override
  Future<File> rename(String destination) {
    if ((fault == _Fault.stateRename && destination.endsWith('/$_state')) ||
        (fault == _Fault.csvRename && destination.endsWith('/$_main')) ||
        (fault == _Fault.journalRename && destination.endsWith('/$_pending'))) {
      inject();
      throw FileSystemException('fixture state rename failure', path);
    }
    return delegate.rename(destination);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) {
    if (fault == _Fault.journalDelete && path.endsWith('/$_pending')) {
      inject();
      throw FileSystemException('fixture journal delete failure', path);
    }
    return delegate.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FaultDirectory implements Directory {
  _FaultDirectory(this.delegate, this.inject);

  final Directory delegate;
  final FutureOr<void> Function() inject;

  @override
  Future<String> resolveSymbolicLinks() => delegate.resolveSymbolicLinks();

  @override
  String get path => delegate.path;

  @override
  Future<Directory> createTemp([String? prefix]) async =>
      _FaultDirectory(await delegate.createTemp(prefix), inject);

  @override
  Future<Directory> rename(String destination) async {
    if (path.contains('/.ai-history-backup-')) {
      await inject();
    }
    return delegate.rename(destination);
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => delegate.list(recursive: recursive, followLinks: followLinks);

  @override
  Future<bool> exists() => delegate.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      delegate.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<AiHistoryCommitStatus> _faulted(
  _Fixture fixture,
  _Fault fault, {
  Future<AiHistoryCommitStatus> Function(AiHistoryWriter)? operation,
}) async {
  var hits = 0;
  final result = await IOOverrides.runZoned(
    () {
      final dir =
          fault == _Fault.backupRename
              ? _FaultDirectory(fixture.dir, () {
                hits++;
                throw const FileSystemException(
                  'fixture backup publish failure',
                );
              })
              : fixture.dir;
      final writer = AiHistoryWriter(AiHistoryStore(dir), fixture.markers);
      return operation?.call(writer) ??
          writer.commitMutation(_append('2024/02/03'));
    },
    createFile:
        (path) =>
            _FaultFile(_NativeFiles().createFile(path), fault, () => hits++),
    fseGetType:
        (path, followLinks) async =>
            _NativeFiles().fseGetTypeSync(path, followLinks),
  );
  expect(hits, 1, reason: '$fault produced $result');
  return result;
}

List<Directory> _bundles(_Fixture fixture) =>
    fixture.dir
        .listSync()
        .whereType<Directory>()
        .where((dir) => dir.path.contains('/ai_history_recovery_'))
        .toList();

void _expectBundle(_Fixture fixture, int generation) {
  final dir = _bundles(
    fixture,
  ).singleWhere((dir) => dir.path.endsWith('_$generation'));
  final bytes = File('${dir.path}/history.csv').readAsBytesSync();
  final metadata =
      jsonDecode(File('${dir.path}/state.json').readAsStringSync()) as Map;
  expect(metadata['generation'], generation);
  expect(metadata['csvSha256'], sha256.convert(bytes).toString());
  expect(metadata['csvByteLength'], bytes.length);
}

class _WriteBarrier {
  final reached = Completer<void>();
  final release = Completer<void>();

  void pauseNextMarkerWrite(_Fixture fixture) {
    fixture.markers.beforeWrite = () async {
      fixture.markers.beforeWrite = null;
      reached.complete();
      await release.future;
    };
  }
}

class _WorkerMarkers implements AiHistoryMarkerStore {
  @override
  Future<AiHistoryMarker?> read() => throw StateError('worker read marker');

  @override
  Future<void> write(AiHistoryMarker marker) =>
      throw StateError('worker wrote marker');
}

Future<void> _worker((String, SendPort) args) async {
  final (path, reply) = args;
  final writer = AiHistoryWriter(
    AiHistoryStore(Directory(path)),
    _WorkerMarkers(),
  );
  reply.send(await writer.bindWriteOwner());
  reply.send(await writer.commitMutation(_append('2024/02/03')));
  reply.send(await writer.commitMutation(_append('2024/02/04')));
}

Future<void> _workerWithoutOwner((String, SendPort) args) async {
  final (path, reply) = args;
  try {
    final writer = AiHistoryWriter(
      AiHistoryStore(Directory(path)),
      _WorkerMarkers(),
    );
    reply.send(await writer.initialize());
  } on StateError {
    reply.send('owner required');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _replacementTests();

  test(
    'fresh initialization creates only a consistent CSV and state and persists marker',
    () async {
      SharedPreferences.setMockInitialValues({});
      final fixture = _Fixture();
      final preferences = await SharedPreferences.getInstance();
      final markers = PreferencesAiHistoryMarkerStore(preferences);
      final writer = AiHistoryWriter(fixture.store, markers);
      expect(await writer.initialize(), AiHistoryCommitStatus.committed);
      final marker = await PreferencesAiHistoryMarkerStore(preferences).read();
      expect(marker, isNotNull);
      expect(marker!.generation, 1);
      expect(marker.managementId, fixture.json(_state)['managementId']);
      expect(fixture.files().keys, unorderedEquals([_main, _state]));
      final snapshot = await fixture.store.readSnapshot(marker: marker);
      expect(snapshot.inspection.status, AiHistoryStatus.managed);
      expect(snapshot.rows, isEmpty);
    },
  );

  test(
    'legacy initialization preserves bytes and recovery-only ambiguity',
    () async {
      final fixture =
          _Fixture()
            ..put(_main, _legacy)
            ..put(_backup, '$_header\n2024/01/01,daily,recovery only,1,,x')
            ..put(_previous, '$_header\n$_first');
      final before = fixture.files();
      expect(
        await fixture.writer.initialize(),
        AiHistoryCommitStatus.committed,
      );
      for (final entry in before.entries) {
        expect(fixture.files()[entry.key], entry.value);
      }
      expect(fixture.json(_state)['deletedKeys'], isEmpty);
      expect(
        (await fixture.read()).classifyKey('2024/01/01', 'daily'),
        AiHistoryKeyStatus.legacyBackupOnly,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/01/01')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/01/02')),
        AiHistoryCommitStatus.committed,
      );
      expect(
        (await fixture.read()).classifyKey('2024/01/01', 'daily'),
        AiHistoryKeyStatus.legacyBackupOnly,
      );
    },
  );

  test(
    'managed history cannot be reinitialized or written with wrong or missing witness',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      final before = fixture.files();
      expect(await fixture.writer.initialize(), AiHistoryCommitStatus.blocked);
      fixture.markers.value = const AiHistoryMarker(
        managementId: 'other',
        generation: 1,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      fixture.markers.value = null;
      expect(await fixture.writer.initialize(), AiHistoryCommitStatus.blocked);
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      expect(fixture.files(), before);
    },
  );

  test(
    'missing state with remembered marker never initializes a fresh history',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      fixture.file(_state).deleteSync();
      final before = fixture.files();
      expect(await fixture.writer.initialize(), AiHistoryCommitStatus.blocked);
      expect(fixture.files(), before);
    },
  );

  test(
    'continuous append retains old bytes, both recovery generations and all history types',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      final prefix = fixture.file(_main).readAsBytesSync();
      for (final (date, type) in [
        ('2024/02/03', 'daily'),
        ('2024/02/04', 'daily'),
        ('2024/02/04', 'weekly'),
        ('2024/02/29', 'monthly'),
      ]) {
        expect(
          await fixture.writer.commitMutation(_append(date, type)),
          AiHistoryCommitStatus.committed,
        );
        expect(
          (await fixture.read()).classifyKey(date, type),
          AiHistoryKeyStatus.saved,
        );
      }
      final rows = (await fixture.read()).rows;
      expect(
        rows.where((row) => row['comment'] == 'Synthetic comment'),
        hasLength(4),
      );
      expect(fixture.markers.value!.generation, 5);
      expect(fixture.file(_main).readAsBytesSync().take(prefix.length), prefix);
      final state = fixture.json(_state);
      final csv = fixture.file(_main).readAsBytesSync();
      expect(state['csvByteLength'], csv.length);
      expect(state['csvSha256'], sha256.convert(csv).toString());
      expect(state['generation'], fixture.markers.value!.generation);
      expect(fixture.files()[_backup], before[_backup]);
      expect(fixture.files()[_previous], before[_previous]);
      expect(fixture.files().keys, unorderedEquals(before.keys));
    },
  );

  test(
    'explicit deletion removes the exact key and preserves unrelated CSV bytes',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final back = fixture.files();
      expect(
        await fixture.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024-2-1', type: ' DAILY '),
        ),
        AiHistoryCommitStatus.committed,
      );
      expect(
        fixture.file(_main).readAsBytesSync(),
        utf8.encode('\uFEFF$_header\r\n$_kept\r\n'),
      );
      final snapshot = await fixture.read();
      expect(snapshot.rows.single['extra'], 'extra');
      expect(snapshot.rows.single['comment'], 'quote "and"\r\nsecond line');
      expect(
        snapshot.classifyKey('2024/02/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(fixture.json(_state)['deletedKeys'], [
        {'date': '2024/02/01', 'type': 'daily'},
      ]);
      expect(
        await fixture.writer.commitMutation(_append('2024/02/01')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/01', 'weekly')),
        AiHistoryCommitStatus.committed,
      );
      expect(
        (await fixture.read()).classifyKey('2024/02/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(fixture.files()[_backup], back[_backup]);
      expect(fixture.files()[_previous], back[_previous]);
    },
  );

  for (final fault in [_Fault.verifyCandidate, _Fault.journalWrite]) {
    test(
      'failure before publication preserves CSV, state and both backups: ${fault.name}',
      () async {
        final fixture = _Fixture();
        await fixture.initLegacy(backups: true);
        final before = fixture.files();
        expect(
          await _faulted(fixture, fault),
          AiHistoryCommitStatus.failedBeforeReplacement,
        );
        expect(fixture.files(), before);
        expect(fixture.markers.writes, 1);
      },
    );
  }

  test(
    'generation mismatch just before replacement leaves original files and journal',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      fixture.markers.mismatchAt = fixture.markers.reads + 4;
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.recoveryRequired,
      );
      for (final entry in before.entries) {
        expect(fixture.files()[entry.key], entry.value);
      }
      final journal = fixture.json(_pending);
      expect(journal['old']['marker']['generation'], 1);
      expect(journal['next']['marker']['generation'], 2);
      expect(fixture.markers.writes, 1);
    },
  );

  test(
    'partial replacement retains both verified candidates and blocks any next commit',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      expect(
        await _faulted(fixture, _Fault.stateRename),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(
        fixture.file(_main).readAsStringSync(),
        contains('Synthetic comment'),
      );
      for (final name in [_state, _backup, _previous]) {
        expect(fixture.files()[name], before[name]);
      }
      final journal = fixture.json(_pending);
      expect(journal['operation'], 'append');
      expect(journal['operationId'], isNotEmpty);
      for (final side in ['old', 'next']) {
        for (final kind in ['csv', 'state']) {
          final data = journal[side][kind] as Map<String, dynamic>;
          final bytes = fixture.file(data['file'] as String).readAsBytesSync();
          expect(bytes.length, data['byteLength']);
          expect(sha256.convert(bytes).toString(), data['sha256']);
        }
      }
      expect(
        (await fixture.store.inspectState(
          marker: fixture.markers.value,
        )).status,
        AiHistoryStatus.pendingOperation,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/04')),
        AiHistoryCommitStatus.blocked,
      );
    },
  );

  test(
    'failed initial marker persistence retains journal and does not alter legacy CSV',
    () async {
      final fixture = _Fixture()..put(_main, _legacy);
      final before = fixture.files();
      fixture.markers.failSave = true;
      expect(
        await fixture.writer.initialize(),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(fixture.files()[_main], before[_main]);
      expect(fixture.file(_state).existsSync(), isFalse);
      expect(fixture.json(_pending)['operation'], 'initialize');
      expect(await fixture.writer.initialize(), AiHistoryCommitStatus.blocked);
    },
  );
  test(
    'new files with an unconfirmed marker are not reported as committed',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      fixture.markers.failSave = true;

      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.recoveryRequired,
      );

      final state = fixture.json(_state);
      final csv = fixture.file(_main).readAsBytesSync();
      expect(state['generation'], 2);
      expect(state['csvSha256'], sha256.convert(csv).toString());
      expect(fixture.markers.value!.generation, 1);
      expect(fixture.json(_pending)['next']['marker']['generation'], 2);
      for (final name in [_backup, _previous]) {
        expect(fixture.files()[name], before[name]);
      }
      expect(
        (await fixture.store.inspectState(
          marker: fixture.markers.value,
        )).status,
        AiHistoryStatus.pendingOperation,
      );
    },
  );
  for (final fault in [
    _Fault.candidateCreate,
    _Fault.candidateWrite,
    _Fault.candidateFlush,
    _Fault.journalRename,
  ]) {
    test(
      'unpublished operation remains uncommitted after ${fault.name}',
      () async {
        final fixture = _Fixture();
        await fixture.initLegacy(backups: true);
        final before = fixture.files();
        expect(
          await _faulted(fixture, fault),
          AiHistoryCommitStatus.failedBeforeReplacement,
        );
        expect(
          await fixture.writer.recoverPendingCommit(),
          AiHistoryCommitStatus.noPendingOperation,
        );
        expect(fixture.files(), before);
        _expectBundle(fixture, 1);
      },
    );
  }

  test(
    'orphaned candidate without a published journal is left untouched',
    () async {
      final fixture =
          _Fixture()..put('.ai-history-orphan-next.csv', 'synthetic');
      final before = fixture.files();
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.noPendingOperation,
      );
      expect(fixture.files(), before);
    },
  );

  test(
    'published operation with every old component cancels without writing history',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      expect(
        await _faulted(fixture, _Fault.csvRename),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.failedBeforeReplacement,
      );
      expect(fixture.files(), before);
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.noPendingOperation,
      );
      expect(
        (await fixture.read()).classifyKey('2024/02/03', 'daily'),
        AiHistoryKeyStatus.missing,
      );
    },
  );

  test(
    'partial CSV replacement resumes after another recovery interruption',
    () async {
      final fixture =
          _Fixture()..put('HappinessLevelDB1_v2.csv', 'synthetic daily data');
      await fixture.initLegacy(backups: true);
      final before = fixture.files();
      expect(
        await _faulted(fixture, _Fault.stateRename),
        AiHistoryCommitStatus.recoveryRequired,
      );
      final csv = fixture.file(_main).readAsBytesSync();
      expect(
        await _faulted(
          fixture,
          _Fault.stateRename,
          operation: (writer) => writer.recoverPendingCommit(),
        ),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(fixture.file(_pending).existsSync(), isTrue);
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.committed,
      );
      expect(fixture.file(_main).readAsBytesSync(), csv);
      final snapshot = await fixture.read();
      expect(
        snapshot.rows.where((row) => row['comment'] == 'Synthetic comment'),
        hasLength(1),
      );
      expect(
        snapshot.rows.any(
          (row) => row['comment'] == 'quote "and"\r\nsecond line',
        ),
        isTrue,
      );
      expect(
        snapshot.rows.where(
          (row) =>
              normalizeAiHistoryKey(row['date']!, row['type']!)?.date ==
              '2024/02/01',
        ),
        hasLength(2),
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.noPendingOperation,
      );
      for (final name in [_backup, _previous, 'HappinessLevelDB1_v2.csv']) {
        expect(fixture.files()[name], before[name]);
      }
    },
  );

  test(
    'a committed deletion stays deleted through journal cleanup failure',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      expect(
        await _faulted(
          fixture,
          _Fault.journalDelete,
          operation:
              (writer) => writer.commitMutation(
                const DeleteAiHistoryKey(date: '2024/02/01', type: 'daily'),
              ),
        ),
        AiHistoryCommitStatus.committedPendingCleanup,
      );
      expect(
        (await fixture.store.readSnapshot(
          marker: fixture.markers.value,
        )).inspection.status,
        AiHistoryStatus.pendingOperation,
      );
      expect(fixture.file(_pending).existsSync(), isTrue);
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.noPendingOperation,
      );
      final snapshot = await fixture.read();
      expect(
        snapshot.classifyKey('2024/02/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(snapshot.rows.single['extra'], 'extra');
      expect(
        await fixture.writer.commitMutation(_append('2024/02/01')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/04')),
        AiHistoryCommitStatus.committed,
      );
    },
  );

  for (final reload in [false, true]) {
    test(
      'recovery after initial marker save or reload failure ($reload)',
      () async {
        final fixture = _Fixture()..put(_main, _legacy);
        final before = fixture.files();
        fixture.markers.failSave = !reload;
        fixture.markers.failReadAfterWrite = reload;
        expect(
          await fixture.writer.initialize(),
          AiHistoryCommitStatus.recoveryRequired,
        );
        fixture.markers.failSave = false;
        fixture.markers.failReadAfterWrite = false;
        expect(
          await fixture.writer.recoverPendingCommit(),
          reload
              ? AiHistoryCommitStatus.committed
              : AiHistoryCommitStatus.failedBeforeReplacement,
        );
        expect(fixture.files()[_main], before[_main]);
        if (reload) {
          _expectBundle(fixture, 1);
        } else {
          expect(fixture.file(_state).existsSync(), isFalse);
        }
        expect(
          await fixture.writer.recoverPendingCommit(),
          AiHistoryCommitStatus.noPendingOperation,
        );
      },
    );
  }

  for (final reload in [false, true]) {
    test(
      'recovery reconciles marker after both live files were replaced ($reload)',
      () async {
        final fixture = _Fixture();
        await fixture.initLegacy();
        fixture.markers.failSave = !reload;
        fixture.markers.failReadAfterWrite = reload;
        expect(
          await fixture.writer.commitMutation(_append('2024/02/03')),
          AiHistoryCommitStatus.recoveryRequired,
        );
        final main = fixture.file(_main).readAsBytesSync();
        fixture.markers.failSave = false;
        fixture.markers.failReadAfterWrite = false;
        expect(
          await fixture.writer.recoverPendingCommit(),
          AiHistoryCommitStatus.committed,
        );
        expect(fixture.file(_main).readAsBytesSync(), main);
        expect((await fixture.read()).inspection.generation, 2);
      },
    );
  }

  for (final fault in [
    _Fault.backupCreate,
    _Fault.backupVerify,
    _Fault.backupRename,
  ]) {
    test(
      'backup failure is post-commit and retry does not reapply mutation: ${fault.name}',
      () async {
        final fixture = _Fixture();
        await fixture.initLegacy(backups: true);
        final before = fixture.files();
        expect(
          await _faulted(fixture, fault),
          AiHistoryCommitStatus.committedPendingCleanup,
        );
        final main = fixture.files()[_main];
        final state = fixture.files()[_state];
        expect(fixture.markers.value!.generation, 2);
        _expectBundle(fixture, 1);
        expect(
          await fixture.writer.recoverPendingCommit(),
          AiHistoryCommitStatus.committed,
        );
        expect(
          await fixture.writer.recoverPendingCommit(),
          AiHistoryCommitStatus.noPendingOperation,
        );
        _expectBundle(fixture, 1);
        _expectBundle(fixture, 2);
        expect(fixture.files()[_main], main);
        expect(fixture.files()[_state], state);
        expect(fixture.files()[_backup], before[_backup]);
        expect(fixture.files()[_previous], before[_previous]);
        expect(
          (await fixture.read()).classifyKey('2024/01/01', 'daily'),
          AiHistoryKeyStatus.legacyBackupOnly,
        );
      },
    );
  }

  for (final corruption in [
    'journal',
    'candidate',
    'missing candidate',
    'state',
    'main',
  ]) {
    test('unverifiable recovery preserves all files: $corruption', () async {
      final fixture = _Fixture();
      await fixture.initLegacy(backups: true);
      expect(
        await _faulted(fixture, _Fault.stateRename),
        AiHistoryCommitStatus.recoveryRequired,
      );
      final journal = fixture.json(_pending);
      switch (corruption) {
        case 'journal':
          fixture.put(_pending, '{');
        case 'candidate':
          fixture.put(
            journal['next']['state']['file'] as String,
            'invalid candidate',
          );
        case 'missing candidate':
          fixture.file(journal['next']['state']['file'] as String).deleteSync();
        case 'state':
          fixture.put(_state, 'corrupt state');
        case 'main':
          fixture.put(_main, 'unrecognized CSV');
      }
      final before = fixture.files();
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(
        await fixture.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/04')),
        AiHistoryCommitStatus.blocked,
      );
      expect(fixture.files(), before);
    });
  }

  test(
    'first save produces a recovery generation and empty commits retain the last nonempty one',
    () async {
      final fixture = _Fixture()..put(_backup, '$_header\n');
      expect(await fixture.writer.initialize(), AiHistoryCommitStatus.blocked);
      fixture.file(_backup).deleteSync();
      expect(
        await fixture.writer.initialize(),
        AiHistoryCommitStatus.committed,
      );
      _expectBundle(fixture, 1);
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.committed,
      );
      _expectBundle(fixture, 2);
      expect(
        await fixture.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/02/03', type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await fixture.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/02/04', type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
      expect((await fixture.read()).rows, isEmpty);
      _expectBundle(fixture, 2);
      _expectBundle(fixture, 3);
      _expectBundle(fixture, 4);
      expect(_bundles(fixture), hasLength(3));
    },
  );

  test(
    'two writers and a directory alias cannot duplicate a normalized key',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      final alias = Link('${fixture.dir.path}/alias')
        ..createSync(fixture.dir.path);
      final other = AiHistoryWriter(
        AiHistoryStore(Directory(alias.path)),
        fixture.markers,
      );
      final outcomes = await Future.wait([
        fixture.writer.commitMutation(_append('2024/02/03')),
        other.commitMutation(_append('2024-2-3', ' DAILY ')),
      ]);
      expect(
        outcomes,
        unorderedEquals([
          AiHistoryCommitStatus.committed,
          AiHistoryCommitStatus.blocked,
        ]),
      );
      final rows = (await fixture.read()).rows;
      expect(rows.where((row) => row['date'] == '2024/02/03'), hasLength(1));
      expect(rows.where((row) => row['comment'] == 'duplicate'), hasLength(1));
    },
  );

  test('different keys both commit against the latest generation', () async {
    final fixture = _Fixture();
    await fixture.initLegacy(backups: true);
    fixture.put('HappinessLevelDB1_v2.csv', 'synthetic daily data');
    final before = fixture.files();
    expect(
      await Future.wait([
        fixture.writer.commitMutation(_append('2024/02/03')),
        fixture.writer.commitMutation(_append('2024/02/04', 'monthly')),
      ]),
      everyElement(AiHistoryCommitStatus.committed),
    );
    final snapshot = await fixture.read();
    expect(snapshot.inspection.generation, 3);
    expect(snapshot.rows, hasLength(5));
    for (final name in [_backup, _previous, 'HappinessLevelDB1_v2.csv']) {
      expect(fixture.files()[name], before[name]);
    }
  });

  for (final deleteFirst in [true, false]) {
    for (final sameKey in [true, false]) {
      test(
        'append/delete order: deleteFirst=$deleteFirst sameKey=$sameKey',
        () async {
          final fixture = _Fixture();
          await fixture.initLegacy();
          final barrier = _WriteBarrier()..pauseNextMarkerWrite(fixture);
          final append = _append('2024/02/03');
          final delete = DeleteAiHistoryKey(
            date: sameKey ? '2024/02/03' : '2024/02/01',
            type: 'daily',
          );
          final first = fixture.writer.commitMutation(
            deleteFirst ? delete : append,
          );
          await barrier.reached.future;
          final second = fixture.writer.commitMutation(
            deleteFirst ? append : delete,
          );
          barrier.release.complete();
          expect(await first, AiHistoryCommitStatus.committed);
          expect(
            await second,
            deleteFirst && sameKey
                ? AiHistoryCommitStatus.blocked
                : AiHistoryCommitStatus.committed,
          );
          final snapshot = await fixture.read();
          expect(
            snapshot.classifyKey(delete.date, delete.type),
            AiHistoryKeyStatus.deleted,
          );
          if (!sameKey) {
            expect(
              snapshot.classifyKey('2024/02/03', 'daily'),
              AiHistoryKeyStatus.saved,
            );
          }
        },
      );
    }
  }

  test(
    'delayed result cannot resurrect a key deleted while generation waited',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      final writer = fixture.writer;
      final ticket = (await writer.prepareGeneration('2024-2-3', ' DAILY '))!;
      final response = Completer<AppendAiHistoryRow>();
      final save = response.future.then(
        (row) => writer.commitFixtureGenerated(ticket, row),
      );
      expect(
        await fixture.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/02/03', type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
      response.complete(_append('2024/02/03'));
      expect(await save, AiHistoryCommitStatus.blocked);
      expect(await writer.prepareGeneration('2024/02/03', 'daily'), isNull);
    },
  );

  test(
    'out-of-order results accept unrelated keys and keep the first saved result',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      final writer = fixture.writer;
      final first = (await writer.prepareGeneration('2024/02/03', 'daily'))!;
      final second = (await writer.prepareGeneration('2024/02/03', 'daily'))!;
      final other = (await writer.prepareGeneration('2024/02/04', 'daily'))!;
      expect(
        await writer.commitFixtureGenerated(other, _append('2024/02/04')),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await writer.commitFixtureGenerated(
          second,
          AppendAiHistoryRow({
            'date': '2024/02/03',
            'type': 'daily',
            'comment': 'Arrived first',
          }),
        ),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await writer.commitFixtureGenerated(first, _append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      expect((await fixture.read()).rows.last['comment'], 'Arrived first');
    },
  );

  test(
    'generation ticket rejects another history lineage or target key',
    () async {
      final fixture = _Fixture();
      final other = _Fixture();
      await fixture.initLegacy();
      await other.initLegacy();
      final ticket =
          (await fixture.writer.prepareGeneration('2024/02/03', 'daily'))!;
      expect(
        await other.writer.commitFixtureGenerated(ticket, _append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.commitFixtureGenerated(ticket, _append('2024/02/04')),
        AiHistoryCommitStatus.blocked,
      );
    },
  );

  test('initialization races create one initial generation', () async {
    final fixture = _Fixture();
    final barrier = _WriteBarrier()..pauseNextMarkerWrite(fixture);
    final first = fixture.writer.initialize();
    await barrier.reached.future;
    final second = fixture.writer.initialize();
    barrier.release.complete();
    expect(await first, AiHistoryCommitStatus.committed);
    expect(await second, AiHistoryCommitStatus.blocked);
    expect(fixture.markers.writes, 1);
    _expectBundle(fixture, 1);
  });

  test(
    'ordered reads wait for deletion and direct reads withhold pending rows',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      final old = await fixture.writer.readSnapshot();
      final barrier = _WriteBarrier()..pauseNextMarkerWrite(fixture);
      final deletion = fixture.writer.commitMutation(
        const DeleteAiHistoryKey(date: '2024/02/01', type: 'daily'),
      );
      await barrier.reached.future;
      final direct = await fixture.store.readSnapshot(
        marker: fixture.markers.value,
      );
      expect(direct.inspection.status, AiHistoryStatus.pendingOperation);
      expect(direct.rows, isEmpty);
      final read = fixture.writer.readSnapshot();
      barrier.release.complete();
      expect(await deletion, AiHistoryCommitStatus.committed);
      final next = await read;
      expect(next.inspection.managementId, old.inspection.managementId);
      expect(next.inspection.generation, old.inspection.generation! + 1);
      expect(
        next.classifyKey('2024/02/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
    },
  );

  test(
    'a queued exception and a reentrant request do not deadlock the queue',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      fixture.markers.beforeRead = () async {
        fixture.markers.beforeRead = null;
        await fixture.writer.readSnapshot();
      };
      await expectLater(fixture.writer.readSnapshot(), throwsStateError);
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.committed,
      );
    },
  );

  test('partial recovery and following commits share a queue', () async {
    final fixture = _Fixture();
    await fixture.initLegacy();
    expect(
      await _faulted(fixture, _Fault.stateRename),
      AiHistoryCommitStatus.recoveryRequired,
    );
    expect(
      await fixture.writer.commitMutation(_append('2024/02/04')),
      AiHistoryCommitStatus.blocked,
    );
    final barrier = _WriteBarrier()..pauseNextMarkerWrite(fixture);
    final recovery = fixture.writer.recoverPendingCommit();
    await barrier.reached.future;
    final append = fixture.writer.commitMutation(_append('2024/02/04'));
    barrier.release.complete();
    expect(await recovery, AiHistoryCommitStatus.committed);
    expect(await append, AiHistoryCommitStatus.committed);
    expect(
      await fixture.writer.commitMutation(_append('2024/02/05')),
      AiHistoryCommitStatus.committed,
    );
    expect((await fixture.read()).rows, hasLength(6));
  });

  test('post-commit backup retry never reapplies a queued duplicate', () async {
    final fixture = _Fixture();
    await fixture.initLegacy();
    expect(
      await _faulted(fixture, _Fault.backupRename),
      AiHistoryCommitStatus.committedPendingCleanup,
    );
    expect(
      await fixture.writer.commitMutation(_append('2024/02/04')),
      AiHistoryCommitStatus.blocked,
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final delayedDirectory = _FaultDirectory(fixture.dir, () async {
      entered.complete();
      await release.future;
    });
    final recovery =
        AiHistoryWriter(
          AiHistoryStore(delayedDirectory),
          fixture.markers,
        ).recoverPendingCommit();
    await entered.future;
    final duplicate = fixture.writer.commitMutation(_append('2024/02/03'));
    final distinct = fixture.writer.commitMutation(_append('2024/02/04'));
    release.complete();
    expect(await recovery, AiHistoryCommitStatus.committed);
    expect(await duplicate, AiHistoryCommitStatus.blocked);
    expect(await distinct, AiHistoryCommitStatus.committed);
    _expectBundle(fixture, 3);
  });

  test(
    'a directly constructed Writer in a spawned isolate routes to the owner',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      expect(await fixture.writer.bindWriteOwner(), isTrue);
      final barrier = _WriteBarrier()..pauseNextMarkerWrite(fixture);
      final local = fixture.writer.commitMutation(_append('2024/02/03'));
      await barrier.reached.future;
      final port = ReceivePort();
      addTearDown(port.close);
      final events = StreamIterator<Object?>(port);
      addTearDown(events.cancel);
      final isolate = await Isolate.spawn(
        _worker,
        (fixture.dir.path, port.sendPort),
        onError: port.sendPort,
        onExit: port.sendPort,
      );
      addTearDown(isolate.kill);
      expect(await events.moveNext(), isTrue);
      expect(events.current, isFalse);
      barrier.release.complete();
      expect(await local, AiHistoryCommitStatus.committed);
      expect(await events.moveNext(), isTrue);
      expect(events.current, AiHistoryCommitStatus.blocked);
      expect(await events.moveNext(), isTrue);
      expect(events.current, AiHistoryCommitStatus.committed);
      expect(
        (await fixture.read()).rows.where((row) => row['date'] == '2024/02/03'),
        hasLength(1),
      );
    },
  );

  test(
    'a replacement lineage invalidates an earlier ticket in the same area',
    () async {
      final fixture = _Fixture();
      final replacement = _Fixture();
      await fixture.initLegacy();
      await replacement.initLegacy();
      final ticket =
          (await fixture.writer.prepareGeneration('2024/02/03', 'daily'))!;
      // Simulate a future restore selecting a different management lineage.
      for (final name in [_main, _state]) {
        replacement.file(name).copySync(fixture.file(name).path);
      }
      fixture.markers.value = replacement.markers.value;
      expect(
        await fixture.writer.commitFixtureGenerated(ticket, _append('2024/02/03')),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await fixture.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.committed,
      );
    },
  );

  test(
    'a failed recovery with an unknown state blocks concurrent writes',
    () async {
      final fixture = _Fixture();
      await fixture.initLegacy();
      fixture.put(_pending, 'broken journal');
      final before = fixture.files();
      final start = Completer<void>();
      final release = Completer<void>();
      fixture.markers.beforeRead = () async {
        fixture.markers.beforeRead = null;
        start.complete();
        await release.future;
      };
      final read = fixture.writer.readSnapshot();
      await start.future;
      final recovery = fixture.writer.recoverPendingCommit();
      final write = fixture.writer.commitMutation(_append('2024/02/03'));
      release.complete();
      expect((await read).inspection.status, AiHistoryStatus.pendingOperation);
      expect(await recovery, AiHistoryCommitStatus.recoveryRequired);
      expect(await write, AiHistoryCommitStatus.blocked);
      expect(fixture.files(), before);
    },
  );

  test('a worker cannot become the initial owner', () async {
    final fixture = _Fixture();
    final port = ReceivePort();
    addTearDown(port.close);
    final isolate = await Isolate.spawn(_workerWithoutOwner, (
      fixture.dir.path,
      port.sendPort,
    ), onError: port.sendPort);
    addTearDown(isolate.kill);
    expect(await port.first, 'owner required');
    expect(fixture.dir.listSync(), isEmpty);
    expect(await fixture.writer.initialize(), AiHistoryCommitStatus.committed);
  });
}

Future<AiHistoryReplacementTicket> _ticket(
  _Fixture f, [
  String type = 'daily',
]) async => (await f.writer.prepareReplacement('2024/02/01', type))!;

Future<void> _replacementFixture(_Fixture f) async {
  f.put(
    _main,
    '\uFEFF$_header\r\n$_first\n$_kept\r\n'
    '2024/02/01,weekly,weekly old,21,,w\n'
    '2024/02/01,monthly,monthly old,31,,m',
  );
  f.put(_backup, '$_header\n$_first');
  f.put(_previous, '$_header\n2024/01/01,daily,older,06,,archive');
  f.put(DailyAiDeletionService.dailyFile, 'synthetic daily bytes');
  expect(await f.writer.initialize(), AiHistoryCommitStatus.committed);
}

void _replacementTests() {
  for (final (type, source, changed) in [
    ('daily', _first, '2024/02/01,daily,"再生成 ""合成""\r\n次の行",003,memo,x'),
    (
      'weekly',
      '2024/02/01,weekly,weekly old,21,,w',
      '2024/02/01,weekly,"再生成 ""合成""\r\n次の行",21,,w',
    ),
    (
      'monthly',
      '2024/02/01,monthly,monthly old,31,,m',
      '2024/02/01,monthly,"再生成 ""合成""\r\n次の行",31,,m',
    ),
  ]) {
    test(
      '$type replaces one comment field without reserializing CSV',
      () async {
        final f = _Fixture();
        await _replacementFixture(f);
        final before = f.files();
        final original = f.file(_main).readAsStringSync();
        final ticket = await _ticket(f, type);
        expect(f.files(), before);
        expect(
          await f.writer.commitFixtureReplacement(ticket, '再生成 "合成"\r\n次の行'),
          AiHistoryCommitStatus.committed,
        );
        // readAsString strips a BOM; compare bytes as well.
        expect(
          f.file(_main).readAsBytesSync(),
          utf8.encode('\uFEFF${original.replaceFirst(source, changed)}'),
        );
        expect(f.files()[_backup], before[_backup]);
        expect(f.files()[_previous], before[_previous]);
        expect(
          f.files()[DailyAiDeletionService.dailyFile],
          before[DailyAiDeletionService.dailyFile],
        );
        expect(
          await f.writer.reconcileReplacement(ticket),
          AiHistoryCommitStatus.committed,
        );
        final after = f.files();
        expect(
          await f.writer.commitFixtureReplacement(ticket, 'stale'),
          AiHistoryCommitStatus.blocked,
        );
        expect(f.files(), after);
      },
    );
  }

  for (final invalid in ['', ' \n ', 'bad\u0000value']) {
    test(
      'invalid replacement leaves history untouched (length=${invalid.length})',
      () async {
        final f = _Fixture();
        await _replacementFixture(f);
        final ticket = await _ticket(f);
        final before = f.files();
        expect(
          await f.writer.commitFixtureReplacement(ticket, invalid),
          AiHistoryCommitStatus.blocked,
        );
        expect(f.files(), before);
        expect(
          await f.writer.commitFixtureReplacement(ticket, 'cannot reuse'),
          AiHistoryCommitStatus.blocked,
        );
      },
    );
  }

  test(
    'unrelated writes retain a ticket; touching the target with the same text invalidates it',
    () async {
      final f = _Fixture();
      await _replacementFixture(f);
      final initial = await _ticket(f);
      expect(
        await f.writer.commitMutation(_append('2024/02/03')),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await f.writer.commitFixtureReplacement(initial, 'first'),
        AiHistoryCommitStatus.committed,
      );
      final stale = await _ticket(f);
      final current = await _ticket(f);
      expect(
        await f.writer.commitFixtureReplacement(current, 'first'),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await f.writer.commitFixtureReplacement(stale, 'late result'),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await f.writer.reconcileReplacement(stale),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(
        await f.writer.reconcileReplacement(current),
        AiHistoryCommitStatus.committed,
      );
    },
  );

  test(
    'a target deletion rejects the delayed result and a new append',
    () async {
      final f = _Fixture();
      await _replacementFixture(f);
      final ticket = await _ticket(f);
      expect(
        await f.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024-2-1', type: 'DAILY'),
        ),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await f.writer.commitMutation(_append('2024/02/01')),
        AiHistoryCommitStatus.blocked,
      );
      final before = f.files();
      expect(
        await f.writer.commitFixtureReplacement(ticket, 'late result'),
        AiHistoryCommitStatus.blocked,
      );
      expect(await f.writer.prepareReplacement('2024/02/01', 'daily'), isNull);
      expect(f.files(), before);
    },
  );

  test(
    'duplicate, legacy backup-only, held and damaged history cannot issue tickets',
    () async {
      final f = _Fixture();
      await f.initLegacy(backups: true);
      final before = f.files();
      expect(await f.writer.prepareReplacement('2024/02/01', 'daily'), isNull);
      expect(await f.writer.prepareReplacement('2024/01/01', 'daily'), isNull);
      expect(f.files(), before);
      final ticket =
          (await f.writer.prepareReplacement('2024/02/02', 'daily'))!;
      f.put(DailyAiDeletionService.markerFile, 'synthetic unmatched marker');
      final held = f.files();
      expect(await f.writer.prepareReplacement('2024/02/02', 'daily'), isNull);
      expect(
        await f.writer.commitFixtureReplacement(ticket, 'blocked'),
        AiHistoryCommitStatus.blocked,
      );
      expect(f.files(), held);
      f.file(DailyAiDeletionService.markerFile).deleteSync();
      f.put(_state, 'synthetic malformed state');
      final damaged = f.files();
      expect(await f.writer.prepareReplacement('2024/02/02', 'daily'), isNull);
      expect(f.files(), damaged);
    },
  );

  test('different area and a new coordinator reject old tickets', () async {
    final f = _Fixture();
    final other = _Fixture();
    await _replacementFixture(f);
    await _replacementFixture(other);
    final ticket = await _ticket(f);
    final before = f.files();
    final otherBefore = other.files();
    expect(
      await other.writer.commitFixtureReplacement(ticket, 'wrong area'),
      AiHistoryCommitStatus.blocked,
    );
    expect(other.files(), otherBefore);
    final path = f.dir.resolveSymbolicLinksSync();
    expect(
      IsolateNameServer.removePortNameMapping('ai-history-writer:$path'),
      isTrue,
    );
    expect(
      await f.writer.commitFixtureReplacement(ticket, 'old owner'),
      AiHistoryCommitStatus.blocked,
    );
    expect(f.files(), before);
  });

  for (final (fault, outcome, recovered, committed) in [
    (
      _Fault.candidateWrite,
      AiHistoryCommitStatus.failedBeforeReplacement,
      AiHistoryCommitStatus.noPendingOperation,
      false,
    ),
    (
      _Fault.csvRename,
      AiHistoryCommitStatus.recoveryRequired,
      AiHistoryCommitStatus.failedBeforeReplacement,
      false,
    ),
    (
      _Fault.stateRename,
      AiHistoryCommitStatus.recoveryRequired,
      AiHistoryCommitStatus.committed,
      true,
    ),
    (
      _Fault.backupRename,
      AiHistoryCommitStatus.committedPendingCleanup,
      AiHistoryCommitStatus.committed,
      true,
    ),
    (
      _Fault.journalDelete,
      AiHistoryCommitStatus.committedPendingCleanup,
      AiHistoryCommitStatus.committed,
      true,
    ),
  ]) {
    test(
      'replacement $fault retains verification and recovers without replay',
      () async {
        final f = _Fixture();
        await _replacementFixture(f);
        final ticket = await _ticket(f);
        final unrelated = await _ticket(f, 'weekly');
        final before = f.files();
        expect(
          await _faulted(
            f,
            fault,
            operation:
                (writer) => writer.commitFixtureReplacement(ticket, 'candidate'),
          ),
          outcome,
        );
        final interrupted = f.files();
        expect(
          await f.writer.reconcileReplacement(ticket),
          outcome == AiHistoryCommitStatus.committedPendingCleanup
              ? outcome
              : AiHistoryCommitStatus.recoveryRequired,
        );
        expect(f.files(), interrupted);
        if (outcome == AiHistoryCommitStatus.failedBeforeReplacement) {
          expect(interrupted, before);
        } else {
          final journal = f.json(_pending);
          expect(journal['operationId'], ticket.operationId);
          expect(journal['operation'], 'replaceComment');
        }
        expect(await f.writer.recoverPendingCommit(), recovered);
        expect(
          await f.writer.reconcileReplacement(ticket),
          committed
              ? AiHistoryCommitStatus.committed
              : AiHistoryCommitStatus.recoveryRequired,
        );
        expect(
          await f.writer.commitFixtureReplacement(unrelated, 'other target'),
          recovered == AiHistoryCommitStatus.noPendingOperation
              ? AiHistoryCommitStatus.committed
              : AiHistoryCommitStatus.blocked,
        );
        expect(
          (await f.read()).rows.first['comment'],
          committed ? 'candidate' : 'first',
        );
        expect(f.files()[_backup], before[_backup]);
        expect(f.files()[_previous], before[_previous]);
        expect(
          f.files()[DailyAiDeletionService.dailyFile],
          before[DailyAiDeletionService.dailyFile],
        );
      },
    );
  }

  test(
    'a restarted coordinator can prove a commit from the matching pending journal',
    () async {
      final f = _Fixture();
      await _replacementFixture(f);
      final ticket = await _ticket(f);
      expect(
        await _faulted(
          f,
          _Fault.journalDelete,
          operation: (writer) => writer.commitFixtureReplacement(ticket, 'candidate'),
        ),
        AiHistoryCommitStatus.committedPendingCleanup,
      );
      final path = f.dir.resolveSymbolicLinksSync();
      expect(
        IsolateNameServer.removePortNameMapping('ai-history-writer:$path'),
        isTrue,
      );
      final before = f.files();
      expect(
        await f.writer.reconcileReplacement(ticket),
        AiHistoryCommitStatus.committedPendingCleanup,
      );
      expect(f.files(), before);
      expect(
        await f.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.committed,
      );
      expect(
        await f.writer.reconcileReplacement(ticket),
        AiHistoryCommitStatus.committed,
      );
    },
  );

  test(
    'a timed-out caller can reconcile its exact operation without resubmitting',
    () async {
      final f = _Fixture();
      await _replacementFixture(f);
      final ticket = await _ticket(f);
      final barrier = _WriteBarrier()..pauseNextMarkerWrite(f);
      final commit = f.writer.commitFixtureReplacement(ticket, 'reply lost');
      await barrier.reached.future;
      try {
        await expectLater(
          commit.timeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
      } finally {
        barrier.release.complete();
      }
      // The read gets in line behind the initial submission.
      expect(
        await f.writer.reconcileReplacement(ticket),
        AiHistoryCommitStatus.committed,
      );
      final before = f.files();
      expect(
        await f.writer.commitFixtureReplacement(ticket, 'duplicate'),
        AiHistoryCommitStatus.blocked,
      );
      expect(f.files(), before);
      final path = f.dir.resolveSymbolicLinksSync();
      expect(
        IsolateNameServer.removePortNameMapping('ai-history-writer:$path'),
        isTrue,
      );
      expect(
        await f.writer.reconcileReplacement(ticket),
        AiHistoryCommitStatus.recoveryRequired,
      );
      expect(f.files(), before);
    },
  );
}
