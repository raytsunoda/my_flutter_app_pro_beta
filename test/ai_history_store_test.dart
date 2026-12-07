import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';

const _header =
    'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo';
const _legacy = '$_header\n2024/02/29,daily,original,03,,,,,,memo\n';
const _backupOnly = '$_header\n2024/03/03,weekly,backup only,4,,,,,,memo\n';
const _previousOnly =
    '$_header\n2024/02/29,monthly,previous only,4,,,,,,memo\n';
const _marker = AiHistoryMarker(managementId: 'fixture-A', generation: 2);
const _main = AiHistoryStore.mainFile;
const _backup = AiHistoryStore.backupFile;
const _previous = AiHistoryStore.previousBackupFile;
const _state = AiHistoryStore.stateFile;
const _pending = AiHistoryStore.pendingFile;

class _Fixture {
  _Fixture()
    : directory = Directory.systemTemp.createTempSync('ai-history-store-') {
    addTearDown(() => directory.deleteSync(recursive: true));
  }

  final Directory directory;
  AiHistoryStore get store => AiHistoryStore(directory);

  File file(String name) => File('${directory.path}/$name');

  void write(String name, String text) {
    file(name)
      ..writeAsStringSync(text)
      ..setLastModifiedSync(DateTime.utc(2000));
  }

  void makeUnreadable(String name) =>
      Directory('${directory.path}/$name').createSync();

  void managed({
    String csv = _legacy,
    Map<String, Object?> options = const {},
  }) {
    write(_main, csv);
    final bytes = utf8.encode(csv);
    write(
      _state,
      jsonEncode({
        'schemaVersion': 1,
        'managementId': _marker.managementId,
        'generation': _marker.generation,
        'csvByteLength': bytes.length,
        'csvSha256': sha256.convert(bytes).toString(),
        'deletedKeys': [],
        ...options,
      }),
    );
  }

  Map<String, Object> diskSnapshot() => {
    for (final entry in directory.listSync(recursive: true))
      entry.path: switch (entry) {
        File file => {
          'bytes': file.readAsBytesSync(),
          'modified': file.lastModifiedSync(),
        },
        _ => entry.statSync().type,
      },
  };

  Future<AiHistorySnapshot> read({AiHistoryMarker? marker}) async {
    final before = diskSnapshot();
    final result = await store.readSnapshot(marker: marker);
    final inspection = await store.inspectState(marker: marker);
    expect(inspection.status, result.inspection.status);
    expect(inspection.generation, result.inspection.generation);
    expect(diskSnapshot(), before);
    return result;
  }
}

final class _NativeFiles extends IOOverrides {}

class _ChangingStateRead implements File {
  _ChangingStateRead(this.original);

  final File original;
  var reads = 0;

  @override
  Future<Uint8List> readAsBytes() async {
    final bytes = await original.readAsBytes();
    return ++reads == 2 ? Uint8List.fromList([...bytes, 32]) : bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('new user is detected without creating any files', () async {
    final snapshot = await _Fixture().read();
    expect(snapshot.inspection.status, AiHistoryStatus.newUser);
    expect(snapshot.rows, isEmpty);
    expect(
      snapshot.classifyKey('2024/02/29', 'daily'),
      AiHistoryKeyStatus.missing,
    );
    expect(
      snapshot.classifyKey('2023/02/29', 'daily'),
      AiHistoryKeyStatus.blocked,
    );
  });

  test('legacy main and both backup-only keys are distinguished', () async {
    final fixture =
        _Fixture()
          ..write(_main, _legacy)
          ..write(_backup, _backupOnly)
          ..write(_previous, _previousOnly);
    final snapshot = await fixture.read();
    expect(snapshot.inspection.status, AiHistoryStatus.legacy);
    expect(snapshot.inspection.backup, AiHistorySourceStatus.valid);
    expect(snapshot.inspection.previousBackup, AiHistorySourceStatus.valid);
    expect(snapshot.rows.single['comment'], 'original');
    expect(
      snapshot.classifyKey('2024-2-29', ' DAILY '),
      AiHistoryKeyStatus.saved,
    );
    expect(
      snapshot.classifyKey('2024/03/03', 'weekly'),
      AiHistoryKeyStatus.legacyBackupOnly,
    );
    expect(
      snapshot.classifyKey('2024/02/29', 'monthly'),
      AiHistoryKeyStatus.legacyBackupOnly,
    );
    expect(
      snapshot.classifyKey('2024/03/03', 'daily'),
      AiHistoryKeyStatus.missing,
    );
  });

  for (final unreadable in [false, true]) {
    test(
      'unusable recovery source blocks unresolved legacy keys ($unreadable)',
      () async {
        final fixture = _Fixture()..write(_main, _legacy);
        if (unreadable) {
          fixture.makeUnreadable(_backup);
        } else {
          fixture.write(_backup, 'invalid header');
        }
        final snapshot = await fixture.read();
        expect(snapshot.inspection.status, AiHistoryStatus.legacy);
        expect(
          snapshot.inspection.backup,
          unreadable
              ? AiHistorySourceStatus.unreadable
              : AiHistorySourceStatus.corrupt,
        );
        expect(
          snapshot.classifyKey('2024/02/29', 'daily'),
          AiHistoryKeyStatus.saved,
        );
        expect(
          snapshot.classifyKey('2024/03/03', 'daily'),
          AiHistoryKeyStatus.blocked,
        );
      },
    );
  }

  test('missing main with backups is a recovery condition', () async {
    final fixture =
        _Fixture()
          ..write(_backup, _backupOnly)
          ..write(_previous, _previousOnly);
    final snapshot = await fixture.read();
    expect(snapshot.inspection.status, AiHistoryStatus.mainMissing);
    expect(snapshot.inspection.backup, AiHistorySourceStatus.valid);
    expect(snapshot.inspection.previousBackup, AiHistorySourceStatus.valid);
    expect(snapshot.rows, isEmpty);
    expect(
      snapshot.classifyKey('2024/03/03', 'weekly'),
      AiHistoryKeyStatus.blocked,
    );
  });

  for (final (label, csv) in [
    ('empty', ''),
    ('invalid header', 'date,type,text\n2024/02/29,daily,text'),
    ('unclosed quote', '$_header\n2024/02/29,daily,"unterminated'),
    ('invalid date', '$_header\n2024/02/30,daily,invalid date'),
    ('invalid type', '$_header\n2024/02/29,unknown,invalid type'),
  ]) {
    test('main validation rejects $label', () async {
      final snapshot = await (_Fixture()..write(_main, csv)).read();
      expect(snapshot.inspection.status, AiHistoryStatus.mainCorrupt);
      expect(
        snapshot.classifyKey('2024/02/29', 'daily'),
        AiHistoryKeyStatus.blocked,
      );
    });
  }

  test('unreadable main and state are distinguished', () async {
    final fixture = _Fixture()..makeUnreadable(_main);
    expect(
      (await fixture.read()).inspection.status,
      AiHistoryStatus.mainUnreadable,
    );
    fixture.makeUnreadable(_state);
    expect(
      (await fixture.read()).inspection.status,
      AiHistoryStatus.stateUnreadable,
    );
  });

  test(
    'managed deletion takes priority and recovery-only rows do not become active',
    () async {
      final fixture =
          _Fixture()
            ..managed(
              options: {
                'deletedKeys': [
                  {'date': '2024-2-29', 'type': ' DAILY '},
                  {'date': '2024/03/03', 'type': 'weekly'},
                ],
              },
            )
            ..write(_backup, _backupOnly)
            ..write(_previous, _previousOnly);
      final snapshot = await fixture.read(marker: _marker);
      expect(snapshot.inspection.status, AiHistoryStatus.managed);
      expect(snapshot.inspection.generation, 2);
      expect(snapshot.rows, isEmpty);
      expect(
        snapshot.classifyKey('2024/02/29', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        snapshot.classifyKey('2024/03/03', 'weekly'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        snapshot.classifyKey('2024/03/04', 'daily'),
        AiHistoryKeyStatus.missing,
      );
      expect(
        snapshot.classifyKey('2024/02/29', 'monthly'),
        AiHistoryKeyStatus.missing,
      );
    },
  );

  test('verified managed state does not require a readable backup', () async {
    final fixture =
        _Fixture()
          ..managed()
          ..makeUnreadable(_backup);
    final snapshot = await fixture.read(marker: _marker);
    expect(snapshot.inspection.status, AiHistoryStatus.managed);
    expect(snapshot.rows.single['score'], '03');
    expect(snapshot.inspection.backup, AiHistorySourceStatus.unreadable);
    expect(
      snapshot.classifyKey('2024/02/29', 'daily'),
      AiHistoryKeyStatus.saved,
    );
    expect(
      snapshot.classifyKey('2024/03/04', 'daily'),
      AiHistoryKeyStatus.missing,
    );
  });

  test('a marker without state prevents legacy fallback', () async {
    final snapshot = await (_Fixture()..write(_main, _legacy)).read(
      marker: _marker,
    );
    expect(snapshot.inspection.status, AiHistoryStatus.stateMissing);
    expect(snapshot.rows, isEmpty);
    expect(
      snapshot.classifyKey('2024/02/29', 'daily'),
      AiHistoryKeyStatus.blocked,
    );
  });

  test('malformed state JSON is distinct from corrupt CSV', () async {
    final fixture =
        _Fixture()
          ..write(_main, _legacy)
          ..write(_state, '{"schemaVersion":');
    expect(
      (await fixture.read(marker: _marker)).inspection.status,
      AiHistoryStatus.stateCorrupt,
    );
  });

  for (final (options, status) in <(Map<String, Object?>, AiHistoryStatus)>[
    ({'schemaVersion': 3}, AiHistoryStatus.unsupportedSchema),
    ({'schemaVersion': 2}, AiHistoryStatus.stateCorrupt),
    ({'schemaVersion': '1'}, AiHistoryStatus.stateCorrupt),
    ({'generation': 0}, AiHistoryStatus.stateCorrupt),
    ({'generation': 3}, AiHistoryStatus.generationMismatch),
    ({'managementId': 'fixture-B'}, AiHistoryStatus.markerMismatch),
    ({'csvByteLength': 1}, AiHistoryStatus.csvLengthMismatch),
    ({'csvSha256': 'a' * 64}, AiHistoryStatus.csvDigestMismatch),
    ({'csvSha256': 'invalid'}, AiHistoryStatus.stateCorrupt),
    (
      {
        'deletedKeys': [
          {'date': '2024/02/30', 'type': 'daily'},
        ],
      },
      AiHistoryStatus.stateCorrupt,
    ),
    (
      {
        'deletedKeys': [
          {'date': '2024/02/29', 'type': 'daily'},
          {'date': '2024-2-29', 'type': 'DAILY'},
        ],
      },
      AiHistoryStatus.stateCorrupt,
    ),
  ]) {
    test('metadata ${options.keys.single} yields ${status.name}', () async {
      final fixture = _Fixture()..managed(options: options);
      final snapshot = await fixture.read(marker: _marker);
      expect(snapshot.inspection.status, status);
      expect(snapshot.rows, isEmpty);
      expect(
        snapshot.classifyKey('2024/02/29', 'daily'),
        AiHistoryKeyStatus.blocked,
      );
    });
  }

  test('state without an independent marker is not accepted', () async {
    expect(
      (await (_Fixture()..managed()).read()).inspection.status,
      AiHistoryStatus.markerMismatch,
    );
  });

  test('a changed state between reads blocks the snapshot', () async {
    final fixture = _Fixture()..managed();
    final before = fixture.diskSnapshot();
    final stateFile = fixture.file(_state);
    final canonicalPath = stateFile.resolveSymbolicLinksSync();
    final changingState = _ChangingStateRead(stateFile);
    final snapshot = await IOOverrides.runZoned(
      () => fixture.store.readSnapshot(marker: _marker),
      createFile:
          (path) =>
              path == canonicalPath
                  ? changingState
                  : _NativeFiles().createFile(path),
    );
    expect(changingState.reads, 2);
    expect(snapshot.inspection.status, AiHistoryStatus.snapshotChanged);
    expect(snapshot.rows, isEmpty);
    expect(fixture.diskSnapshot(), before);
  });

  test('pending operation takes precedence and is left untouched', () async {
    final fixture =
        _Fixture()
          ..managed()
          ..write(_pending, '{"operationId":"synthetic"}');
    final snapshot = await fixture.read(marker: _marker);
    expect(snapshot.inspection.status, AiHistoryStatus.pendingOperation);
    expect(snapshot.rows, isEmpty);
    expect(
      snapshot.classifyKey('2024/02/29', 'daily'),
      AiHistoryKeyStatus.blocked,
    );
  });

  test(
    'managed main missing or corrupt is never replaced from backup',
    () async {
      final fixture =
          _Fixture()
            ..managed()
            ..write(_backup, _legacy);
      fixture.file(_main).deleteSync();
      expect(
        (await fixture.read(marker: _marker)).inspection.status,
        AiHistoryStatus.mainMissing,
      );
      fixture.write(_main, 'corrupt');
      expect(
        (await fixture.read(marker: _marker)).inspection.status,
        AiHistoryStatus.mainCorrupt,
      );
    },
  );

  for (final (label, headerEol, rowEol) in [
    ('LF', '\n', '\n'),
    ('CRLF', '\r\n', '\r\n'),
    ('mixed', '\r\n', '\n'),
  ]) {
    test(
      'BOM, multiline, escaped quotes, duplicates and extra columns ($label)',
      () async {
        final csv =
            '\uFEFF$_header,extension$headerEol'
            '2024/02/29,Daily,"first ""quoted""\r\nsecond line",03,60,18,a,b,c,"memo, preserved",extra$rowEol'
            '2024-2-29, DAILY ,duplicate,004,61,21,d,e,f,,last';
        final fixture = _Fixture()..managed(csv: csv);
        final snapshot = await fixture.read(marker: _marker);
        expect(snapshot.inspection.status, AiHistoryStatus.managed);
        expect(snapshot.rows, hasLength(2));
        expect(snapshot.rows.first['comment'], 'first "quoted"\r\nsecond line');
        expect(snapshot.rows.first['memo'], 'memo, preserved');
        expect(snapshot.rows.first['extension'], 'extra');
        expect(snapshot.rows.last['score'], '004');
        expect(snapshot.rows.last['date'], '2024-2-29');
        expect(snapshot.rows.last['type'], ' DAILY ');
        expect(
          snapshot.classifyKey('2024/02/29', 'daily'),
          AiHistoryKeyStatus.saved,
        );
        expect(
          () => snapshot.rows.first['memo'] = 'edit',
          throwsUnsupportedError,
        );
      },
    );
  }

  test(
    'normalization validates calendar dates and preserves legacy period dates',
    () {
      expect(normalizeAiHistoryKey(' 2024-2-29 ', ' WeeKly '), (
        date: '2024/02/29',
        type: 'weekly',
      ));
      expect(normalizeAiHistoryKey('2024/2/29', 'monthly'), (
        date: '2024/02/29',
        type: 'monthly',
      ));
      for (final date in [
        '2024/2-29',
        '2024/2/30',
        '2023-02-29',
        '2024/0/10',
        '0000/1/1',
      ]) {
        expect(normalizeAiHistoryKey(date, 'daily'), isNull);
      }
      expect(normalizeAiHistoryKey('2024/2/29', 'other'), isNull);
    },
  );
}
