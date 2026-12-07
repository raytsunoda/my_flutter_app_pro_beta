import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';

class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? marker;
  bool failNextWrite = false;

  @override
  Future<AiHistoryMarker?> read() async => marker;

  @override
  Future<void> write(AiHistoryMarker value) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw const FileSystemException('synthetic lost marker write');
    }
    marker = value;
  }
}

typedef _Commit =
    Future<AiHistoryCommitStatus> Function(
      AiHistoryGenerationTicket ticket,
      AppendAiHistoryRow row,
    );

class _TestWriter extends AiHistoryWriter {
  _TestWriter(super.store, super.markers);

  _Commit? interceptCommit;

  @override
  Future<AiHistoryCommitStatus> commitGenerated(
    AiHistoryGenerationTicket ticket,
    AppendAiHistoryRow row,
  ) => interceptCommit?.call(ticket, row) ?? super.commitGenerated(ticket, row);

  Future<AiHistoryCommitStatus> writeNormally(
    AiHistoryGenerationTicket ticket,
    AppendAiHistoryRow row,
  ) => super.commitGenerated(ticket, row);
}

class _Fixture {
  _Fixture() {
    directory = Directory.systemTemp.createTempSync('managed-generation-');
    addTearDown(() => directory.deleteSync(recursive: true));
    writer = _TestWriter(AiHistoryStore(directory), markers);
    service = AiHistoryGenerationService(writer, generate);
  }

  late final Directory directory;
  final markers = _Markers();
  late final _TestWriter writer;
  late final AiHistoryGenerationService service;
  final calls = <AiHistoryKey>[];
  AiHistoryGenerate? onGenerate;

  File file(String name) => File('${directory.path}/$name');

  Future<AiHistoryDraftOutcome?> generate(AiHistoryKey key) async {
    calls.add(key);
    final fake = onGenerate;
    return fake == null ? const AiHistoryDraft('Synthetic text') : fake(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('boot initializes before generating the previous month', () async {
    final f = _Fixture();
    expect(f.directory.listSync(), isEmpty);
    final result = await f.service.ensurePreviousMonth(DateTime(2024, 3, 1));
    expect(result.status, AiHistoryGenerationStatus.committed);
    expect(f.calls, [(date: '2024/02/29', type: 'monthly')]);
    expect((await f.writer.readSnapshot()).inspection.generation, 2);
  });

  test(
    'daily AI follows a successful independent entry write, preserving its bytes',
    () async {
      final f = _Fixture();
      final daily = f.file('HappinessLevelDB1_v2.csv');
      const entry = '日付,memo\n2024/02/01,合成記録\n';
      await daily.writeAsString(entry);
      final mtime = await daily.lastModified();
      f.onGenerate = (_) async {
        expect(await daily.readAsString(), entry);
        throw const SocketException('synthetic offline');
      };
      final result = await f.service.afterDailyEntrySaved(DateTime(2024, 2, 1));
      expect(result.status, AiHistoryGenerationStatus.generationUnavailable);
      expect(result.comment, isNull);
      expect(await daily.readAsString(), entry);
      expect(await daily.lastModified(), mtime);
      expect((await f.writer.readSnapshot()).rows, isEmpty);
    },
  );

  test(
    'history weekly and manual backfill count newly committed keys only',
    () async {
      final f = _Fixture();
      final once = await f.service.ensureWeekly(DateTime(2024, 2, 7));
      expect(once.newlyCommitted, isTrue);
      expect(
        await f.service.backfill('weekly', [
          DateTime(2024, 2, 4),
          DateTime(2024, 2, 11),
          DateTime(2024, 2, 12),
        ]),
        1,
      );
      expect(f.calls, [
        (date: '2024/02/04', type: 'weekly'),
        (date: '2024/02/11', type: 'weekly'),
      ]);
    },
  );

  test(
    'same key shares generation across service instances, unrelated writes continue',
    () async {
      final f = _Fixture();
      final second = AiHistoryGenerationService(f.writer, f.generate);
      expect(await f.service.start(), AiHistoryCommitStatus.committed);
      expect(await second.start(), AiHistoryCommitStatus.committed);
      final entered = Completer<void>();
      final release = Completer<AiHistoryDraft>();
      f.onGenerate = (_) {
        entered.complete();
        return release.future;
      };
      final a = f.service.ensureDaily(DateTime(2024, 2, 1));
      await entered.future;
      final b = second.ensureDaily(DateTime(2024, 2, 1));
      expect(
        await f.writer.commitMutation(
          AppendAiHistoryRow({
            'date': '2024/02/02',
            'type': 'daily',
            'comment': 'unrelated',
          }),
        ),
        AiHistoryCommitStatus.committed,
      );
      release.complete(const AiHistoryDraft('Synthetic text'));
      final results = await Future.wait([a, b]);
      expect(results.where((value) => value.newlyCommitted), hasLength(1));
      expect(
        results.map((value) => value.comment),
        everyElement('Synthetic text'),
      );
      expect(f.calls, hasLength(1));
      expect((await f.writer.readSnapshot()).rows, hasLength(2));
    },
  );

  test('B counts as saved and retry never sends generation twice', () async {
    final f = _Fixture();
    f.writer.interceptCommit = (ticket, row) async {
      expect(
        await f.writer.writeNormally(ticket, row),
        AiHistoryCommitStatus.committed,
      );
      return AiHistoryCommitStatus.committedPendingCleanup;
    };
    final result = await f.service.ensureDaily(DateTime(2024, 2, 1));
    expect(result.status, AiHistoryGenerationStatus.committedPendingCleanup);
    expect(result.newlyCommitted, isTrue);
    expect(result.comment, 'Synthetic text');
    expect(
      (await f.service.ensureDaily(DateTime(2024, 2, 1))).status,
      AiHistoryGenerationStatus.existing,
    );
    expect(f.calls, hasLength(1));
  });

  for (final status in [
    AiHistoryCommitStatus.failedBeforeReplacement,
    AiHistoryCommitStatus.recoveryRequired,
  ]) {
    test('$status does not expose generated text as a saved comment', () async {
      final f = _Fixture();
      f.writer.interceptCommit = (_, _) async => status;
      final result = await f.service.ensureDaily(DateTime(2024, 2, 1));
      expect(
        result.status,
        status == AiHistoryCommitStatus.failedBeforeReplacement
            ? AiHistoryGenerationStatus.failedBeforeReplacement
            : AiHistoryGenerationStatus.recoveryRequired,
      );
      expect(result.comment, isNull);
      expect(result.newlyCommitted, isFalse);
      expect((await f.writer.readSnapshot()).rows, isEmpty);
      if (status == AiHistoryCommitStatus.recoveryRequired) {
        final next = await f.service.ensureDaily(DateTime(2024, 2, 2));
        expect(next.status, AiHistoryGenerationStatus.recoveryRequired);
        expect(f.calls, hasLength(1));
      }
    });
  }

  for (final actuallyCommitted in [true, false]) {
    test(
      'lost reply with committed=$actuallyCommitted requires reconciliation',
      () async {
        final f = _Fixture();
        f.writer.interceptCommit = (ticket, row) async {
          if (actuallyCommitted) {
            expect(
              await f.writer.writeNormally(ticket, row),
              AiHistoryCommitStatus.committed,
            );
          }
          throw TimeoutException('synthetic lost reply');
        };
        final first = await f.service.ensureDaily(DateTime(2024, 2, 1));
        expect(first.status, AiHistoryGenerationStatus.responseUnknown);
        expect(first.comment, isNull);
        final second = await f.service.ensureDaily(DateTime(2024, 2, 1));
        expect(
          second.status,
          actuallyCommitted
              ? AiHistoryGenerationStatus.existing
              : AiHistoryGenerationStatus.responseUnknown,
        );
        expect(second.newlyCommitted, isFalse);
        expect(f.calls, hasLength(1));
      },
    );
  }

  test('a deleted or already saved key cannot trigger generation', () async {
    final f = _Fixture();
    final csv = f.file(AiHistoryStore.mainFile);
    await csv.writeAsString('date,type,comment\n2024/2/1,DAILY,\n');
    expect(await f.service.start(), AiHistoryCommitStatus.committed);
    expect(
      await f.writer.commitMutation(
        const DeleteAiHistoryKey(date: '2024/02/02', type: 'daily'),
      ),
      AiHistoryCommitStatus.committed,
    );
    expect(
      (await f.service.ensureDaily(DateTime(2024, 2, 1))).status,
      AiHistoryGenerationStatus.existing,
    );
    expect(
      (await f.service.ensureDaily(DateTime(2024, 2, 2))).status,
      AiHistoryGenerationStatus.notEligible,
    );
    expect(f.calls, isEmpty);
    f.onGenerate =
        (_) async => const AiHistoryDraft('合成「通信」', score: '8', memo: '合成');
    expect(
      (await f.service.ensureDaily(DateTime(2024, 2, 3))).status,
      AiHistoryGenerationStatus.committed,
    );
    expect(
      await csv.readAsString(),
      'date,type,comment\n2024/2/1,DAILY,\n2024/02/03,daily,合成「通信」',
    );
  });

  test(
    'an incompatible legacy file is preserved and held for review',
    () async {
      final f = _Fixture();
      final csv = f.file(AiHistoryStore.mainFile);
      const content = 'date,type,comment\n2024/2/30,daily,synthetic,extra';
      await csv.writeAsString(content);
      final modified = await csv.lastModified();
      final result = await f.service.ensurePreviousMonth(DateTime(2024, 3, 1));
      expect(result.status, AiHistoryGenerationStatus.recoveryRequired);
      expect(f.calls, isEmpty);
      expect(await csv.readAsString(), content);
      expect(await csv.lastModified(), modified);
      expect(f.file(AiHistoryStore.stateFile).existsSync(), isFalse);
    },
  );

  test('startup processes a pending journal before generating', () async {
    final f = _Fixture();
    await f
        .file(AiHistoryStore.pendingFile)
        .writeAsString('broken synthetic journal');
    expect(await f.service.start(), AiHistoryCommitStatus.recoveryRequired);
    expect(
      (await f.service.ensurePreviousMonth(DateTime(2024, 3, 1))).status,
      AiHistoryGenerationStatus.recoveryRequired,
    );
    expect(f.calls, isEmpty);
    expect(f.file(AiHistoryStore.mainFile).existsSync(), isFalse);
    expect(
      await f.file(AiHistoryStore.pendingFile).readAsString(),
      'broken synthetic journal',
    );
  });

  test(
    'fresh startup completes a valid interrupted month without another request',
    () async {
      final f = _Fixture();
      expect(await f.service.start(), AiHistoryCommitStatus.committed);
      f.markers.failNextWrite = true;
      final beforeRestart = await f.service.ensurePreviousMonth(
        DateTime(2024, 3, 1),
      );
      expect(beforeRestart.status, AiHistoryGenerationStatus.recoveryRequired);
      expect(beforeRestart.comment, isNull);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isTrue);

      final writer = AiHistoryWriter(AiHistoryStore(f.directory), f.markers);
      final restarted = AiHistoryGenerationService(writer, f.generate);
      final recovered = await restarted.ensurePreviousMonth(
        DateTime(2024, 3, 1),
      );
      expect(recovered.status, AiHistoryGenerationStatus.existing);
      expect(recovered.comment, 'Synthetic text');
      expect(f.calls, hasLength(1));
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isFalse);
      expect((await writer.readSnapshot()).rows, hasLength(1));
    },
  );
}
