import 'support/ai_consent_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';

const header =
    '日付,c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15,c16,memo\r\n';
const first =
    '2024/02/01,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,"private-synthetic\r\nline"\r\n';
const second = '2024/02/02,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,keep\n';
const initial = '\uFEFF$header$first$second';

class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? marker;
  bool failWrite = false;
  @override
  Future<AiHistoryMarker?> read() async => marker;
  @override
  Future<void> write(AiHistoryMarker value) async {
    if (failWrite) throw const FileSystemException('synthetic marker failure');
    marker = value;
  }
}

class _Fixture {
  _Fixture() {
    dir = Directory.systemTemp.createTempSync('linked-deletion-');
    addTearDown(() => dir.deleteSync(recursive: true));
  }
  late final Directory dir;
  final markers = _Markers();
  AiHistoryWriter get writer => AiHistoryWriter(AiHistoryStore(dir), markers);
  DailyAiDeletionService get service => DailyAiDeletionService(writer);
  File file(String name) => File('${dir.path}/$name');
  File get daily => file(DailyAiDeletionService.dailyFile);
  File get intent => file(DailyAiDeletionService.intentFile);
  File get witness => file(DailyAiDeletionService.markerFile);

  Future<void> init() async {
    daily.writeAsStringSync(initial);
    file(AiHistoryStore.mainFile).writeAsStringSync(
      '\uFEFFdate,type,comment,extra\r\n2024-2-1,daily,"synthetic\r\ntext",x\r\n'
      '2024/02/01,DAILY,duplicate,y\n2024/02/02,weekly,keep,z\r\n',
    );
    file(AiHistoryStore.backupFile).writeAsStringSync(
      'date,type,comment\n2024/02/01,monthly,legacy only\n2024/01/01,daily,original archive\n',
    );
    expect(await writer.initialize(), AiHistoryCommitStatus.committed);
  }

  Future<DailyDeletionPlan> planFirst() async =>
      (await service.planDeletion(dates: {'2024-2-1'}))!;
}

final class _OriginalIo extends IOOverrides {}

/// Inject after/before a specific rename or removal. Other I/O is real on temp files.
class _FaultFile implements File {
  _FaultFile(this.file, this.fault);
  final File file;
  final _Fault fault;

  @override
  String get path => file.path;
  @override
  Uri get uri => file.uri;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      file.create(recursive: recursive, exclusive: exclusive);
  @override
  Future<Uint8List> readAsBytes() async {
    final bytes = await file.readAsBytes();
    fault.at('read', path, false);
    return fault.corruptRead && path.contains(fault.match)
        ? Uint8List.fromList([0])
        : bytes;
  }

  @override
  Future<DateTime> lastModified() => file.lastModified();
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    fault.at('write', path, false);
    final result = await file.writeAsBytes(bytes, mode: mode, flush: flush);
    fault.at('write', path, true);
    return result;
  }

  @override
  Future<File> rename(String newPath) async {
    fault.at('rename', newPath, false);
    final result = await file.rename(newPath);
    fault.at('rename', newPath, true);
    return result;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    fault.at('delete', path, false);
    final result = await file.delete(recursive: recursive);
    fault.at('delete', path, true);
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fault {
  _Fault(
    this.operation,
    this.match, {
    this.after = false,
    this.occurrence = 1,
    this.corruptRead = false,
  });
  final bool corruptRead;
  final String operation;
  final String match;
  final bool after;
  final int occurrence;
  int hits = 0;

  void at(String op, String path, bool applied) {
    if (op == operation &&
        path.contains(match) &&
        applied == after &&
        ++hits == occurrence) {
      throw const FileSystemException('synthetic deletion interruption');
    }
  }
}

Future<T> _inject<T>(_Fault fault, Future<T> Function() operation) =>
    IOOverrides.runZoned(
      operation,
      createFile: (path) => _FaultFile(_OriginalIo().createFile(path), fault),
      fseGetType:
          (path, follow) async => _OriginalIo().fseGetTypeSync(path, follow),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final change in ['input', 'identical', 'import', 'restore', 'source']) {
    test('confirmed restore is rejected after $change', () async {
      final f = _Fixture();
      await f.init();
      final service = f.service;
      await service.updateDaily((_) => utf8.encode(initial));
      await service.updateDaily((_) => utf8.encode('$header$second'));
      final point = (await service.listRestorePoints()).last;
      final request = (await service.prepareDailyRestore(point))!;
      switch (change) {
        case 'input':
          expect(
            await service.updateDaily((_) => utf8.encode(initial)),
            isTrue,
          );
        case 'identical':
          expect(await service.updateDaily((bytes) => bytes), isTrue);
        case 'import':
          expect(
            await service.updateDaily((_) => utf8.encode('$header$first')),
            isTrue,
          );
        case 'restore':
          final latest = (await service.listRestorePoints()).first;
          final other = (await service.prepareDailyRestore(latest))!;
          expect((await service.restoreDaily(other)).committed, isTrue);
        case 'source':
          f.file(point.name).writeAsStringSync('$header$first');
      }
      final current = f.daily.readAsBytesSync();
      expect(await service.restoreDaily(request), DailyRestoreStatus.reconfirm);
      expect(f.daily.readAsBytesSync(), current);
    });
  }

  for (final scenario in [
    'success',
    'archive write',
    'archive read',
    'archive verification',
    'before replace',
    'after replace',
    'backup failure',
  ]) {
    test('restore preserves the only current version: $scenario', () async {
      final f = _Fixture();
      await f.init();
      final service = f.service;
      expect(await service.updateDaily((_) => utf8.encode(initial)), isTrue);
      final backupWillFail = scenario == 'backup failure';
      if (backupWillFail) {
        expect(
          await service.updateDaily((_) => utf8.encode('$header$second')),
          isTrue,
        );
      }
      final source = f.file(
        backupWillFail
            ? DailyAiDeletionService.previousDailyBackup
            : DailyAiDeletionService.dailyBackup,
      );
      final sourceBytes = source.readAsBytesSync();
      final latest = utf8.encode('$header$first');
      final save = await _inject(
        _Fault(
          'rename',
          backupWillFail
              ? DailyAiDeletionService.previousDailyBackup
              : DailyAiDeletionService.dailyBackup,
        ),
        () => service.saveDaily((_) => latest),
      );
      expect(save.committed && save.backupPending, isTrue);
      final point = (await service.listRestorePoints()).singleWhere(
        (point) => f.file(point.name).path == source.path,
      );
      final request = (await service.prepareDailyRestore(point))!;
      final modified = f.daily.lastModifiedSync();
      final fault = switch (scenario) {
        'archive write' => _Fault('write', '.daily-before-restore-'),
        'archive read' => _Fault('read', '.daily-before-restore-'),
        'archive verification' => _Fault(
          'none',
          '.daily-before-restore-',
          corruptRead: true,
        ),
        'before replace' => _Fault('rename', DailyAiDeletionService.dailyFile),
        'after replace' => _Fault(
          'rename',
          DailyAiDeletionService.dailyFile,
          after: true,
        ),
        'backup failure' => _Fault(
          'rename',
          DailyAiDeletionService.dailyBackup,
        ),
        _ => null,
      };
      final status =
          fault == null
              ? await service.restoreDaily(request)
              : await _inject(fault, () => service.restoreDaily(request));
      final expected = switch (scenario) {
        'success' || 'after replace' => DailyRestoreStatus.committed,
        'archive write' ||
        'archive read' ||
        'archive verification' => DailyRestoreStatus.preservationFailed,
        'before replace' => DailyRestoreStatus.replacementFailed,
        _ => DailyRestoreStatus.committedBackupPending,
      };
      expect(status, expected);
      expect(
        f.daily.readAsBytesSync(),
        status.committed ? sourceBytes : latest,
      );
      if (!status.committed) expect(f.daily.lastModifiedSync(), modified);
      if (!backupWillFail) expect(source.readAsBytesSync(), sourceBytes);
      if (status.committed || scenario == 'before replace') {
        final points = await service.listRestorePoints();
        expect(
          points
              .where((p) => p.name.startsWith('.daily-before-restore-'))
              .single
              .bytes,
          latest,
        );
      }
    });
  }

  test(
    'single and batch share deletion, with one generation for a batch and no generation on retry',
    () async {
      final f = _Fixture();
      await f.init();
      expect(
        await f.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/02/02', type: 'weekly'),
        ),
        AiHistoryCommitStatus.committed,
      );
      final mutations = DeleteAiHistoryKeys([
        (date: '2024/2/1', type: ' DAILY '),
        (date: '2024-02-01', type: 'daily'),
        (date: '2024/02/01', type: 'monthly'),
      ]);
      expect(
        await f.writer.commitMutation(mutations),
        AiHistoryCommitStatus.committed,
      );
      final snap = await f.writer.readSnapshot();
      expect(snap.inspection.generation, 3);
      expect(snap.rows, isEmpty);
      expect(
        snap.classifyKey('2024/02/01', 'monthly'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        snap.classifyKey('2024/01/01', 'daily'),
        AiHistoryKeyStatus.legacyBackupOnly,
      );
      expect(
        f.file(AiHistoryStore.mainFile).readAsBytesSync(),
        utf8.encode('\uFEFFdate,type,comment,extra\r\n'),
      );
      expect(
        await f.writer.commitMutation(mutations),
        AiHistoryCommitStatus.committed,
      );
      expect((await f.writer.readSnapshot()).inspection.generation, 3);
    },
  );

  test('invalid key rejects the entire batch', () async {
    final f = _Fixture();
    await f.init();
    expect(
      await f.writer.commitMutation(
        DeleteAiHistoryKeys([
          (date: '2024/02/01', type: 'daily'),
          (date: 'bad', type: 'weekly'),
        ]),
      ),
      AiHistoryCommitStatus.blocked,
    );
    expect((await f.writer.readSnapshot()).rows, hasLength(3));
  });

  test(
    'selected dates preserve unrelated bytes, extra columns and old backup',
    () async {
      final f = _Fixture();
      await f.init();
      final backup = f.file(AiHistoryStore.backupFile).readAsBytesSync();
      final result = await f.service.commitDeletion(await f.planFirst());
      expect(result.daily, DailyDeletionStatus.committed);
      expect(result.ai, LinkedAiDeletionStatus.committed);
      expect(f.daily.readAsBytesSync(), utf8.encode('\uFEFF$header$second'));
      expect(
        f.file(AiHistoryStore.mainFile).readAsBytesSync(),
        utf8.encode(
          '\uFEFFdate,type,comment,extra\r\n2024/02/02,weekly,keep,z\r\n',
        ),
      );
      expect(f.file(AiHistoryStore.backupFile).readAsBytesSync(), backup);
      expect(f.intent.readAsStringSync(), isNot(contains('private-synthetic')));
      final snap = await f.writer.readSnapshot();
      expect(
        snap.classifyKey('2024/02/01', 'monthly'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        snap.classifyKey('2024/02/02', 'weekly'),
        AiHistoryKeyStatus.saved,
      );
    },
  );

  test(
    'all known dates remove all daily rows without touching unrelated AI keys',
    () async {
      final f = _Fixture();
      await f.init();
      const other = '2024/01/01';
      expect(
        await f.writer.commitMutation(
          AppendAiHistoryRow({
            'date': other,
            'type': 'weekly',
            'comment': 'unrelated',
          }),
        ),
        AiHistoryCommitStatus.committed,
      );
      final plan = (await f.service.planDeletion())!;
      final result = await f.service.commitDeletion(plan);
      expect(result.ai, LinkedAiDeletionStatus.committed);
      expect(result.dates, {'2024/02/01', '2024/02/02'});
      expect(f.daily.readAsBytesSync(), utf8.encode('\uFEFF$header'));
      expect((await f.writer.readSnapshot()).rows.single['date'], other);
    },
  );

  test('a new row after all-delete confirmation requires a new plan', () async {
    final f = _Fixture();
    await f.init();
    final plan = (await f.service.planDeletion())!;
    final extra = second.replaceFirst('02/02', '02/03');
    expect(
      await f.service.updateDaily((bytes) => [...bytes, ...extra.codeUnits]),
      isTrue,
    );
    expect(
      (await f.service.commitDeletion(plan)).daily,
      DailyDeletionStatus.unchanged,
    );
    expect(f.daily.readAsBytesSync(), utf8.encode('$initial$extra'));
    expect(f.intent.existsSync(), isFalse);
  });

  test(
    'byte-identical daily update invalidates a stale confirmation',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      expect(await f.service.updateDaily((bytes) => bytes), isTrue);
      expect(
        (await f.service.commitDeletion(plan)).daily,
        DailyDeletionStatus.unchanged,
      );
      expect(f.daily.readAsBytesSync(), utf8.encode(initial));
    },
  );

  for (final boundary in [
    ('write', '.daily-delete-', 1, false, DailyDeletionStatus.unchanged),
    (
      'rename',
      DailyAiDeletionService.intentFile,
      1,
      true,
      DailyDeletionStatus.unchanged,
    ),
    (
      'rename',
      DailyAiDeletionService.markerFile,
      1,
      true,
      DailyDeletionStatus.unchanged,
    ),
    (
      'rename',
      DailyAiDeletionService.intentFile,
      2,
      true,
      DailyDeletionStatus.unknown,
    ),
    (
      'rename',
      DailyAiDeletionService.dailyFile,
      1,
      false,
      DailyDeletionStatus.unknown,
    ),
    (
      'rename',
      DailyAiDeletionService.dailyFile,
      1,
      true,
      DailyDeletionStatus.unknown,
    ),
    (
      'rename',
      DailyAiDeletionService.intentFile,
      3,
      true,
      DailyDeletionStatus.committed,
    ),
  ]) {
    test(
      'interruption at ${boundary.$1} ${boundary.$2} #${boundary.$3} after=${boundary.$4}',
      () async {
        final f = _Fixture();
        await f.init();
        final plan = await f.planFirst();
        final fault = _Fault(
          boundary.$1,
          boundary.$2,
          after: boundary.$4,
          occurrence: boundary.$3,
        );
        final result = await _inject(
          fault,
          () => f.service.commitDeletion(plan),
        );
        expect(fault.hits, greaterThanOrEqualTo(boundary.$3));
        expect(result.daily, boundary.$5);
        final restarted = f.service;
        final state = await restarted.reconcileAfterRestart();
        if (state.daily == DailyDeletionStatus.committed) {
          expect(state.ai, LinkedAiDeletionStatus.pending);
          expect(
            (await restarted.retryAiOnly()).ai,
            LinkedAiDeletionStatus.committed,
          );
          expect(
            f.daily.readAsBytesSync(),
            utf8.encode('\uFEFF$header$second'),
          );
        } else {
          final hadIntent = boundary.$1 != 'write';
          expect(
            state.cancellation,
            hadIntent
                ? DailyDeletionCancellation.available
                : DailyDeletionCancellation.none,
          );
          expect(f.daily.readAsBytesSync(), utf8.encode(initial));
          if (hadIntent) {
            expect(await restarted.updateDaily((bytes) => bytes), isFalse);
            expect(
              (await restarted.cancelUncommittedDeletion()).cancellation,
              DailyDeletionCancellation.cancelled,
            );
            expect(f.daily.readAsBytesSync(), utf8.encode(initial));
          }
          expect(await restarted.updateDaily((bytes) => bytes), isTrue);
          expect(f.witness.existsSync(), isFalse);
          expect((await f.writer.readSnapshot()).rows, hasLength(3));
        }
      },
    );
  }

  test(
    'a cancelled linked deletion does not revive a replacement ticket',
    () async {
      final f = _Fixture();
      await f.init();
      final ticket =
          (await f.writer.prepareReplacement('2024/02/02', 'weekly'))!;
      final plan = (await f.service.planDeletion(dates: {'2024/02/02'}))!;
      final fault = _Fault('rename', DailyAiDeletionService.dailyFile);
      await _inject(fault, () => f.service.commitDeletion(plan));
      expect(fault.hits, 1);
      expect(await f.writer.prepareReplacement('2024/02/02', 'weekly'), isNull);
      expect(
        (await f.service.cancelUncommittedDeletion()).cancellation,
        DailyDeletionCancellation.cancelled,
      );
      expect(
        await f.writer.commitFixtureReplacement(ticket, 'old draft'),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        await f.writer.prepareReplacement('2024/02/02', 'weekly'),
        isNotNull,
      );
      expect(f.daily.readAsBytesSync(), utf8.encode(initial));
    },
  );

  for (final after in [false, true]) {
    test(
      'cancellation interrupted at terminal publication after=$after',
      () async {
        final f = _Fixture();
        await f.init();
        final plan = await f.planFirst();
        await _inject(
          _Fault('rename', DailyAiDeletionService.dailyFile),
          () => f.service.commitDeletion(plan),
        );
        final before = f.daily.readAsBytesSync();
        final modified = f.daily.lastModifiedSync();
        final state = await _inject(
          _Fault('rename', DailyAiDeletionService.intentFile, after: after),
          f.service.cancelUncommittedDeletion,
        );
        expect(
          state.cancellation,
          after
              ? DailyDeletionCancellation.cleanupPending
              : DailyDeletionCancellation.available,
        );
        expect(await f.service.updateDaily((bytes) => bytes), isFalse);
        expect(
          (await f.service.cancelUncommittedDeletion()).cancellation,
          DailyDeletionCancellation.cancelled,
        );
        expect(
          (await f.service.cancelUncommittedDeletion()).cancellation,
          DailyDeletionCancellation.cancelled,
        );
        expect(f.witness.existsSync(), isFalse);
        expect(f.daily.readAsBytesSync(), before);
        expect(f.daily.lastModifiedSync(), modified);
        expect(await f.service.updateDaily((bytes) => bytes), isTrue);
      },
    );
  }

  test(
    'an unrelated history marker blocks cancellation even with the old CSV',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      await _inject(
        _Fault('rename', DailyAiDeletionService.dailyFile),
        () => f.service.commitDeletion(plan),
      );
      f.markers.marker = const AiHistoryMarker(
        managementId: '0123456789abcdef0123456789abcdef',
        generation: 1,
      );
      expect(
        (await f.service.reconcileAfterRestart()).daily,
        DailyDeletionStatus.unknown,
      );
      expect(
        (await f.service.cancelUncommittedDeletion()).daily,
        DailyDeletionStatus.unknown,
      );
      expect(await f.service.updateDaily((bytes) => bytes), isFalse);
      expect(f.witness.existsSync(), isTrue);
      expect(f.daily.readAsBytesSync(), utf8.encode(initial));
    },
  );

  test(
    'daily replacement interrupted after rename fences updates until durable confirmation',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      await _inject(
        _Fault('rename', DailyAiDeletionService.dailyFile, after: true),
        () => f.service.commitDeletion(plan),
      );
      expect(await f.service.updateDaily((bytes) => bytes), isFalse);
      expect(
        (await f.service.reconcileAfterRestart()).daily,
        DailyDeletionStatus.committed,
      );
      // Re-enter exactly the same bytes, including the old selected record.
      expect(await f.service.updateDaily((_) => utf8.encode(initial)), isTrue);
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect(f.daily.readAsBytesSync(), utf8.encode(initial));
      expect(
        (await f.writer.readSnapshot()).classifyKey('2024/02/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
    },
  );

  test(
    'AI post-commit marker failure recovers without running the batch twice',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      f.markers.failWrite = true;
      final result = await f.service.commitDeletion(plan);
      expect(result.daily, DailyDeletionStatus.committed);
      expect(result.ai, LinkedAiDeletionStatus.unknown);
      f.markers.failWrite = false;
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      final generation = (await f.writer.readSnapshot()).inspection.generation;
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect((await f.writer.readSnapshot()).inspection.generation, generation);
    },
  );

  test(
    'backup journal cleanup failure is B and retries only post-processing',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      final fault = _Fault('delete', AiHistoryStore.pendingFile);
      final result = await _inject(fault, () => f.service.commitDeletion(plan));
      expect(fault.hits, 1);
      expect(result.daily, DailyDeletionStatus.committed);
      expect(result.ai, LinkedAiDeletionStatus.committedPendingCleanup);
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect((await f.writer.readSnapshot()).inspection.generation, 2);
    },
  );

  test(
    'failure clearing the intent marker does not resubmit the AI mutation',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      final result = await _inject(
        _Fault('delete', DailyAiDeletionService.markerFile),
        () => f.service.commitDeletion(plan),
      );
      expect(result.ai, LinkedAiDeletionStatus.committedPendingCleanup);
      expect(await f.service.planDeletion(), isNull);
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect((await f.writer.readSnapshot()).inspection.generation, 2);
    },
  );

  for (final damage in [
    'ledger missing',
    'marker missing',
    'mismatch',
    'broken ledger',
  ]) {
    test('ambiguous intent blocks further operations: $damage', () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      await _inject(
        _Fault('rename', DailyAiDeletionService.dailyFile, after: true),
        () => f.service.commitDeletion(plan),
      );
      switch (damage) {
        case 'ledger missing':
          f.intent.deleteSync();
        case 'marker missing':
          f.witness.deleteSync();
        case 'mismatch':
          f.witness.writeAsStringSync('wrong id');
        case 'broken ledger':
          f.intent.writeAsStringSync('broken');
      }
      expect(
        (await f.service.reconcileAfterRestart()).daily,
        DailyDeletionStatus.unknown,
      );
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.unknown,
      );
      expect(
        (await f.service.cancelUncommittedDeletion()).cancellation,
        DailyDeletionCancellation.none,
      );
      expect(await f.service.planDeletion(), isNull);
      expect(await f.service.updateDaily((bytes) => bytes), isFalse);
      expect(await f.writer.prepareGeneration('2024/05/01', 'daily'), isNull);
      expect(f.daily.readAsBytesSync(), utf8.encode('\uFEFF$header$second'));
    });
  }

  test(
    'pending operation cannot be replaced by concurrent or repeated confirmation',
    () async {
      final f = _Fixture();
      await f.init();
      final firstPlan = await f.planFirst();
      final secondPlan = (await f.service.planDeletion(dates: {'2024/02/02'}))!;
      final pending = await _inject(
        _Fault('rename', AiHistoryStore.pendingFile),
        () => f.service.commitDeletion(firstPlan),
      );
      expect(pending.daily, DailyDeletionStatus.committed);
      expect(pending.ai, LinkedAiDeletionStatus.pending);
      final ledger = f.intent.readAsBytesSync();
      final results = await Future.wait([
        f.service.commitDeletion(firstPlan),
        f.service.commitDeletion(secondPlan),
      ]);
      expect(results.map((r) => r.dates), everyElement({'2024/02/01'}));
      expect(f.intent.readAsBytesSync(), ledger);
      expect(await f.service.planDeletion(), isNull);
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      final fresh = (await f.service.planDeletion(dates: {'2024/02/02'}))!;
      expect(
        (await f.service.commitDeletion(fresh)).ai,
        LinkedAiDeletionStatus.committed,
      );
    },
  );

  test(
    'delayed generation is blocked for pending dates, other keys and safe cancellation work',
    () async {
      final f = _Fixture();
      await f.init();
      final entered = Completer<void>();
      final release = Completer<AiHistoryDraft>();
      final generator = AiHistoryGenerationService(f.writer, (_) {
        entered.complete();
        return release.future;
      }, consent: await testAiConsent());
      final delayed = generator.ensureWeekly(DateTime(2024, 2, 1));
      // The weekly method normalizes to the previous Sunday, so use a direct
      // ticket for the exact selected date to exercise the coordinator fence.
      await entered.future;
      final ticket =
          (await f.writer.prepareGeneration('2024/02/01', 'weekly'))!;
      final plan = await f.planFirst();
      await _inject(
        _Fault('rename', DailyAiDeletionService.markerFile, after: true),
        () => f.service.commitDeletion(plan),
      );
      expect(await f.writer.prepareGeneration('2024/02/01', 'weekly'), isNull);
      final append = AppendAiHistoryRow({
        'date': '2024/02/01',
        'type': 'weekly',
        'comment': 'synthetic late',
      });
      expect(
        await f.writer.commitFixtureGenerated(ticket, append),
        AiHistoryCommitStatus.blocked,
      );
      release.complete(const AiHistoryDraft('synthetic unrelated'));
      expect((await delayed).newlyCommitted, isTrue);
      expect(
        (await f.service.cancelUncommittedDeletion()).daily,
        DailyDeletionStatus.unchanged,
      );
      expect(
        await f.writer.prepareGeneration('2024/02/01', 'weekly'),
        isNotNull,
      );
    },
  );

  test(
    'verified daily deletion can be followed by re-entry with edited content',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      final result = await _inject(
        _Fault('rename', AiHistoryStore.pendingFile),
        () => f.service.commitDeletion(plan),
      );
      expect(result.ai, LinkedAiDeletionStatus.pending);
      final newContent = initial.replaceFirst(
        'private-synthetic',
        'edited re-entry',
      );
      expect(
        await f.service.updateDaily((_) => utf8.encode(newContent)),
        isTrue,
      );
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect(f.daily.readAsBytesSync(), utf8.encode(newContent));
    },
  );

  test(
    'backup publish failure is B and does not repeat the AI batch',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      final fault = _Fault('write', '/.ai-history-backup-');
      final result = await _inject(fault, () => f.service.commitDeletion(plan));
      expect(fault.hits, greaterThanOrEqualTo(1));
      expect(result.daily, DailyDeletionStatus.committed);
      expect(result.ai, LinkedAiDeletionStatus.committedPendingCleanup);
      expect((await f.service.inspectPendingDeletion()).canRetryAi, isTrue);
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect((await f.writer.readSnapshot()).inspection.generation, 2);
    },
  );

  test(
    'a failed new candidate does not report the previous terminal result',
    () async {
      final f = _Fixture();
      await f.init();
      expect(
        (await f.service.commitDeletion(await f.planFirst())).ai,
        LinkedAiDeletionStatus.committed,
      );
      final plan = (await f.service.planDeletion())!;
      final result = await _inject(
        _Fault('write', '.daily-delete-'),
        () => f.service.commitDeletion(plan),
      );
      expect(result.daily, DailyDeletionStatus.unchanged);
      expect(result.ai, LinkedAiDeletionStatus.notStarted);
      expect(f.daily.readAsBytesSync(), utf8.encode('﻿$header$second'));
    },
  );

  test(
    'an old ticket cannot restore a key after all deletion steps commit',
    () async {
      final f = _Fixture();
      await f.init();
      final ticket =
          (await f.writer.prepareGeneration('2024/02/01', 'weekly'))!;
      expect(
        (await f.service.commitDeletion(await f.planFirst())).ai,
        LinkedAiDeletionStatus.committed,
      );
      expect(
        await f.writer.commitFixtureGenerated(
          ticket,
          AppendAiHistoryRow({
            'date': '2024/02/01',
            'type': 'weekly',
            'comment': 'late synthetic',
          }),
        ),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        (await f.writer.readSnapshot()).classifyKey('2024/02/01', 'weekly'),
        AiHistoryKeyStatus.deleted,
      );
    },
  );

  test(
    'daily commit with damaged AI journal stays unknown after restart',
    () async {
      final f = _Fixture();
      await f.init();
      final plan = await f.planFirst();
      final partial = await _inject(
        _Fault('rename', AiHistoryStore.pendingFile),
        () => f.service.commitDeletion(plan),
      );
      expect(partial.ai, LinkedAiDeletionStatus.pending);
      final journal = f.file(AiHistoryStore.pendingFile)
        ..writeAsStringSync('broken');
      final main = f.file(AiHistoryStore.mainFile).readAsBytesSync();
      final observed = await f.service.inspectPendingDeletion();
      expect(observed.daily, DailyDeletionStatus.committed);
      expect(observed.ai, LinkedAiDeletionStatus.unknown);
      expect(observed.canRetryAi, isFalse);
      expect(
        (await f.service.reconcileAfterRestart()).ai,
        LinkedAiDeletionStatus.unknown,
      );
      expect(
        (await f.service.retryAiOnly()).ai,
        LinkedAiDeletionStatus.unknown,
      );
      expect(journal.readAsStringSync(), 'broken');
      expect(f.file(AiHistoryStore.mainFile).readAsBytesSync(), main);
    },
  );

  for (final after in [false, true]) {
    test(
      'terminal intent publish failure (after rename=$after) does not repeat AI deletion',
      () async {
        final f = _Fixture();
        await f.init();
        final plan = await f.planFirst();
        final fault = _Fault(
          'rename',
          DailyAiDeletionService.intentFile,
          occurrence: 4,
          after: after,
        );
        final result = await _inject(
          fault,
          () => f.service.commitDeletion(plan),
        );
        expect(fault.hits, 4);
        expect(result.daily, DailyDeletionStatus.committed);
        expect(result.ai, LinkedAiDeletionStatus.committedPendingCleanup);
        final restarted = f.service;
        final checked = await restarted.reconcileAfterRestart();
        expect(checked.daily, DailyDeletionStatus.committed);
        expect(
          (await restarted.retryAiOnly()).ai,
          LinkedAiDeletionStatus.committed,
        );
        expect((await f.writer.readSnapshot()).inspection.generation, 2);
        expect(f.daily.readAsBytesSync(), utf8.encode('﻿$header$second'));
      },
    );
  }
}
