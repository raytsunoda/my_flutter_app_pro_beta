import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'support/ai_consent_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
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
  Future<AiHistoryCommitStatus> Function(AiHistoryReplacementTicket, String)?
  interceptReplacement;

  Future<AiHistoryReplacementEvidence> Function(AiHistoryReplacementTicket)?
  interceptInspection;

  @override
  Future<AiHistoryReplacementEvidence> inspectReplacement(
    AiHistoryReplacementTicket ticket,
  ) => interceptInspection?.call(ticket) ?? inspectNormally(ticket);

  Future<AiHistoryReplacementEvidence> inspectNormally(
    AiHistoryReplacementTicket ticket,
  ) => super.inspectReplacement(ticket);

  @override
  Future<AiHistoryCommitStatus> commitReplacement(
    AiHistoryReplacementTicket ticket,
    String comment,
  ) =>
      interceptReplacement?.call(ticket, comment) ??
      writeReplacementNormally(ticket, comment);

  Future<AiHistoryCommitStatus> writeReplacementNormally(
    AiHistoryReplacementTicket ticket,
    String comment,
  ) {
    if (AiConsentRequest.current != null) {
      return super.commitReplacement(ticket, comment);
    }
    return AiConsentRequest.capture(_consent).run(
      () => super.commitReplacement(ticket, comment),
    );
  }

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

late AiConsentService _consent;

class _Fixture {
  _Fixture() {
    directory = Directory.systemTemp.createTempSync('managed-generation-');
    addTearDown(() => directory.deleteSync(recursive: true));
    writer = _TestWriter(AiHistoryStore(directory), markers);
    service = AiHistoryGenerationService(writer, generate, consent: _consent);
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
  setUp(() async { _consent = await testAiConsent(); });
  TestWidgetsFlutterBinding.ensureInitialized();
  _regenerationTests();
  _regenerationIntegrationTests();
  _replacementFreshnessTests();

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
      final second = AiHistoryGenerationService(f.writer, f.generate, consent: _consent);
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
      final restarted = AiHistoryGenerationService(writer, f.generate, consent: _consent);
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

const _regenDate = '2024/02/01';
const _warningText = '⚠ 通信とエラーについての合成コメント';
const _regenUrl = 'https://synthetic.invalid/comment';
const _baseHistory =
    'date,type,comment,extra\n2024/02/01,daily,old daily,x\n'
    '2024/02/04,weekly,old weekly,y\n2024/02/29,monthly,old monthly,z';

Future<void> _managedRegen(_Fixture f, {String csv = _baseHistory}) async {
  f.file(AiHistoryStore.mainFile).writeAsStringSync(csv);
  expect(await f.writer.initialize(), AiHistoryCommitStatus.committed);
}

Map<String, String> _regenFiles(Directory directory) => {
  for (final entry in directory.listSync(recursive: true))
    entry.path:
        entry is File
            ? '${base64Encode(entry.readAsBytesSync())}:${entry.lastModifiedSync()}'
            : entry.runtimeType.toString(),
};

Future<AiCommunicationResult> _fakeResponse(http.Response response) =>
    http.runWithClient(
      () => AiCommunication.daily(_regenUrl, const {}, formatComment: (s) => s),
      () => MockClient((_) async => response),
    );

Future<AiCommunicationResult> _success([String comment = _warningText]) =>
    _fakeResponse(
      http.Response(
        jsonEncode({'comment': comment}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );

void _regenerationTests() {
  for (final (date, kind) in [
    (_regenDate, 'daily'),
    ('2024/02/04', 'weekly'),
    ('2024/02/29', 'monthly'),
  ]) {
    test(
      '$kind explicit regeneration keeps its old row while waiting',
      () async {
        final f = _Fixture();
        final decoy = _Fixture();
        decoy.file('ordinary.csv').writeAsStringSync('synthetic decoy');
        final outside = _regenFiles(decoy.directory);
        final daily = f.file(DailyAiDeletionService.dailyFile);
        daily.writeAsStringSync('synthetic daily');
        final dailyModified = daily.lastModifiedSync();
        await _managedRegen(f);
        final entered = Completer<void>();
        final release = Completer<void>();
        final before = _regenFiles(f.directory);
        final operation = f.service.regenerate(
          date,
          kind,
          generate: (key) async {
            expect(key, (date: date, type: kind));
            entered.complete();
            await release.future;
            return _success();
          },
        );
        await entered.future;
        expect(_regenFiles(f.directory), before);
        expect(
          (await f.writer.readSnapshot()).rows.singleWhere(
            (row) => row['type'] == kind,
          )['comment'],
          'old $kind',
        );
        release.complete();
        final result = await operation;
        expect(result.status, AiHistoryGenerationStatus.committed);
        expect(result.newlyCommitted, isTrue);
        expect(result.comment, _warningText);
        expect(
          (await f.writer.readSnapshot()).rows.singleWhere(
            (row) => row['type'] == kind,
          )['comment'],
          _warningText,
        );
        expect(f.calls, isEmpty);
        expect(daily.readAsStringSync(), 'synthetic daily');
        expect(daily.lastModifiedSync(), dailyModified);
        expect(_regenFiles(decoy.directory), outside);
      },
    );
  }

  for (final failure in <AiCommunicationFailure>[
    const AiCommunicationTimeout(),
    const AiCommunicationHttpError(429),
    const AiCommunicationNetworkError(),
    const AiCommunicationInvalidResponse(),
    const AiCommunicationEmptyComment(),
  ]) {
    test(
      'regeneration propagates ${failure.runtimeType} without writing',
      () async {
        final f = _Fixture();
        await _managedRegen(f);
        final before = _regenFiles(f.directory);
        final result = await f.service.regenerate(
          _regenDate,
          'daily',
          generate: (_) async => failure,
        );
        expect(result.status, AiHistoryGenerationStatus.communicationFailed);
        expect(result.communicationFailure, same(failure));
        expect(result.comment, isNull);
        expect(result.newlyCommitted, isFalse);
        expect(_regenFiles(f.directory), before);
      },
    );
  }

  for (final body in [
    '{"error":"upstream_timeout"}',
    '<html>synthetic gateway</html>',
  ]) {
    test('regeneration keeps old history after 504 with $body', () async {
      final f = _Fixture();
      await _managedRegen(f);
      final before = _regenFiles(f.directory);
      final result = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => _fakeResponse(http.Response(body, 504)),
      );
      expect(
        result.communicationFailure,
        isA<AiCommunicationHttpError>().having(
          (error) => error.statusCode,
          'HTTP status',
          504,
        ),
      );
      expect(result.isSaved, isFalse);
      expect(_regenFiles(f.directory), before);
    });
  }

  test(
    'joined regeneration sends and commits once; backfill retains its own meaning',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      final entered = Completer<void>();
      final release = Completer<void>();
      var sends = 0;
      var commits = 0;
      f.writer.interceptReplacement = (ticket, text) {
        commits++;
        return f.writer.writeReplacementNormally(ticket, text);
      };
      Future<AiCommunicationResult> generate(AiHistoryKey _) async {
        sends++;
        entered.complete();
        await release.future;
        return _success();
      }

      final first = f.service.regenerate(
        _regenDate,
        'daily',
        generate: generate,
      );
      await entered.future;
      final another = AiHistoryGenerationService(f.writer, f.generate, consent: _consent);
      final joined = another.regenerate(
        _regenDate,
        'DAILY',
        generate: generate,
      );
      expect(await f.service.backfill('daily', [DateTime(2024, 2, 1)]), 0);
      expect(
        await f.service.ensureDaily(DateTime(2024, 2, 1)),
        isA<AiHistoryGenerationResult>().having(
          (r) => r.comment,
          'old comment',
          'old daily',
        ),
      );
      // Unrelated missing-key work can generate and commit while replacement waits.
      expect(
        (await f.service.ensureDaily(DateTime(2024, 2, 2))).newlyCommitted,
        isTrue,
      );
      release.complete();
      final results = await Future.wait([first, joined]);
      expect(results.where((r) => r.newlyCommitted), hasLength(1));
      expect(results.every((r) => r.comment == _warningText), isTrue);
      expect(sends, 1);
      expect(commits, 1);
      expect(f.calls, [(date: '2024/02/02', type: 'daily')]);
    },
  );

  for (final operation in ['update', 'same text update', 'delete']) {
    test(
      '$operation of the target rejects a delayed regeneration result',
      () async {
        final f = _Fixture();
        await _managedRegen(f);
        final entered = Completer<void>();
        final release = Completer<void>();
        final regeneration = f.service.regenerate(
          _regenDate,
          'daily',
          generate: (_) async {
            entered.complete();
            await release.future;
            return _success();
          },
        );
        await entered.future;
        final expected =
            operation == 'same text update' ? 'old daily' : 'newer';
        if (operation == 'delete') {
          expect(
            await f.writer.commitMutation(
              const DeleteAiHistoryKey(date: _regenDate, type: 'daily'),
            ),
            AiHistoryCommitStatus.committed,
          );
        } else {
          final ticket =
              (await f.writer.prepareReplacement(_regenDate, 'daily'))!;
          expect(
            await f.writer.commitFixtureReplacement(ticket, expected),
            AiHistoryCommitStatus.committed,
          );
        }
        final latest = _regenFiles(f.directory);
        release.complete();
        final outcome = await regeneration;
        expect(outcome.status, AiHistoryGenerationStatus.conflict);
        expect(outcome.comment, isNull);
        expect(outcome.newlyCommitted, isFalse);
        expect(_regenFiles(f.directory), latest);
      },
    );
  }

  test('failed replacement never exposes the unpublished comment', () async {
    final f = _Fixture();
    await _managedRegen(f);
    final before = _regenFiles(f.directory);
    f.writer.interceptReplacement =
        (_, _) async => AiHistoryCommitStatus.failedBeforeReplacement;
    final result = await f.service.regenerate(
      _regenDate,
      'daily',
      generate: (_) => _success(),
    );
    expect(result.status, AiHistoryGenerationStatus.failedBeforeReplacement);
    expect(result.comment, isNull);
    expect(result.newlyCommitted, isFalse);
    expect(_regenFiles(f.directory), before);
  });

  test('confirmed replacement remains saved when cleanup is pending', () async {
    final f = _Fixture();
    await _managedRegen(f);
    f.writer.interceptReplacement = (ticket, text) async {
      expect(
        await f.writer.writeReplacementNormally(ticket, text),
        AiHistoryCommitStatus.committed,
      );
      return AiHistoryCommitStatus.committedPendingCleanup;
    };
    final result = await f.service.regenerate(
      _regenDate,
      'daily',
      generate: (_) => _success(),
    );
    expect(result.status, AiHistoryGenerationStatus.committedPendingCleanup);
    expect(result.isSaved, isTrue);
    expect(result.comment, _warningText);
    expect(result.newlyCommitted, isTrue);
  });

  for (final committed in [true, false]) {
    test(
      'lost confirmation with actual commit=$committed is reconciled by operation proof',
      () async {
        final f = _Fixture();
        await _managedRegen(f);
        var sends = 0;
        var commits = 0;
        f.writer.interceptReplacement = (ticket, text) async {
          commits++;
          if (committed) {
            expect(
              await f.writer.writeReplacementNormally(ticket, text),
              AiHistoryCommitStatus.committed,
            );
          }
          throw TimeoutException('synthetic lost reply');
        };
        final before = _regenFiles(f.directory);
        final result = await f.service.regenerate(
          _regenDate,
          'daily',
          generate: (_) {
            sends++;
            return _success(committed ? _warningText : 'old daily');
          },
        );
        expect(
          result.status,
          committed
              ? AiHistoryGenerationStatus.committed
              : AiHistoryGenerationStatus.responseUnknown,
        );
        expect(result.comment, committed ? _warningText : isNull);
        expect(result.newlyCommitted, committed);
        if (!committed) {
          expect(_regenFiles(f.directory), before);
          final repeated = await AiHistoryGenerationService(
            f.writer,
            f.generate, consent: _consent).regenerate(
            _regenDate,
            'daily',
            generate: (_) => fail('must not regenerate a pending operation'),
          );
          expect(repeated.status, AiHistoryGenerationStatus.responseUnknown);
          expect(repeated.comment, isNull);
        }
        expect(sends, 1);
        expect(commits, 1);
      },
    );
  }

  test(
    'an initially unknown replacement can be confirmed once without resending',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      late AiHistoryReplacementTicket submitted;
      late String submittedText;
      f.writer.interceptReplacement = (ticket, text) async {
        submitted = ticket;
        submittedText = text;
        throw TimeoutException('synthetic reply lost before confirmation');
      };
      final first = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => _success(),
      );
      expect(first.status, AiHistoryGenerationStatus.responseUnknown);
      expect(first.newlyCommitted, isFalse);
      expect(
        await f.writer.writeReplacementNormally(submitted, submittedText),
        AiHistoryCommitStatus.committed,
      );
      final confirmed = await AiHistoryGenerationService(
        f.writer,
        f.generate, consent: _consent).regenerate(
        _regenDate,
        'daily',
        generate: (_) => fail('confirmation must not send'),
      );
      expect(confirmed.status, AiHistoryGenerationStatus.committed);
      expect(confirmed.comment, _warningText);
      expect(confirmed.newlyCommitted, isTrue);
    },
  );

  for (final scenario in [
    'fresh',
    'legacy',
    'missing',
    'duplicate',
    'held',
    'deleted',
    'damaged',
  ]) {
    test(
      '$scenario history does not enter the regeneration callback',
      () async {
        final f = _Fixture();
        if (scenario == 'legacy') {
          f.file(AiHistoryStore.mainFile).writeAsStringSync(_baseHistory);
        } else if (scenario != 'fresh') {
          await _managedRegen(
            f,
            csv:
                scenario == 'duplicate'
                    ? '$_baseHistory\n2024-02-01,DAILY,another,a'
                    : _baseHistory,
          );
        }
        if (scenario == 'held') {
          f
              .file(DailyAiDeletionService.markerFile)
              .writeAsStringSync('fixture unmatched marker');
        }
        if (scenario == 'deleted') {
          expect(
            await f.writer.commitMutation(
              const DeleteAiHistoryKey(date: _regenDate, type: 'daily'),
            ),
            AiHistoryCommitStatus.committed,
          );
        }
        if (scenario == 'damaged') {
          f
              .file(AiHistoryStore.stateFile)
              .writeAsStringSync('broken synthetic state');
        }
        final before = _regenFiles(f.directory);
        final result = await f.service.regenerate(
          scenario == 'missing' ? '2024/02/03' : _regenDate,
          'daily',
          generate: (_) => fail('unexpected communication'),
        );
        expect(
          result.status,
          scenario == 'damaged'
              ? AiHistoryGenerationStatus.recoveryRequired
              : AiHistoryGenerationStatus.notEligible,
        );
        expect(result.comment, isNull);
        expect(_regenFiles(f.directory), before);
      },
    );
  }
}

void _regenerationIntegrationTests() {
  for (final delete in [false, true]) {
    test(
      'a delayed success reply does not expose a superseded comment (delete=$delete)',
      () async {
        final f = _Fixture();
        await _managedRegen(f);
        final saved = Completer<void>();
        final releaseReply = Completer<void>();
        f.writer.interceptReplacement = (ticket, comment) async {
          final outcome = await f.writer.writeReplacementNormally(
            ticket,
            comment,
          );
          expect(outcome, AiHistoryCommitStatus.committed);
          saved.complete();
          await releaseReply.future;
          return outcome;
        };
        final first = f.service.regenerate(
          _regenDate,
          'daily',
          generate: (_) => _success('first replacement'),
        );
        await saved.future;
        try {
          if (delete) {
            expect(
              await f.writer.commitMutation(
                const DeleteAiHistoryKey(date: _regenDate, type: 'daily'),
              ),
              AiHistoryCommitStatus.committed,
            );
          } else {
            final ticket =
                (await f.writer.prepareReplacement(_regenDate, 'daily'))!;
            expect(
              await f.writer.writeReplacementNormally(
                ticket,
                'newer replacement',
              ),
              AiHistoryCommitStatus.committed,
            );
          }
        } finally {
          releaseReply.complete();
        }
        final result = await first;
        final snapshot = await f.writer.readSnapshot();
        expect(
          snapshot.classifyKey(_regenDate, 'daily'),
          delete ? AiHistoryKeyStatus.deleted : AiHistoryKeyStatus.saved,
        );
        expect(
          snapshot.rows
              .where((row) => row['type'] == 'daily')
              .map((row) => row['comment']),
          delete ? isEmpty : ['newer replacement'],
        );
        expect(
          result.comment,
          isNot('first replacement'),
          reason:
              'A historical commit reply must not present stale text as the current row',
        );
      },
    );
  }

  test(
    'another operation saving the same text cannot confirm the lost operation',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      f.writer.interceptReplacement = (ticket, comment) async {
        final another =
            (await f.writer.prepareReplacement(_regenDate, 'daily'))!;
        expect(another.operationId, isNot(ticket.operationId));
        expect(
          await f.writer.writeReplacementNormally(another, comment),
          AiHistoryCommitStatus.committed,
        );
        throw TimeoutException('synthetic lost reply');
      };
      final outcome = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => _success(),
      );
      expect(outcome.status, AiHistoryGenerationStatus.responseUnknown);
      expect(outcome.comment, isNull);
      expect(outcome.newlyCommitted, isFalse);
      final before = _regenFiles(f.directory);
      final repeated = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => fail('must reconcile without sending again'),
      );
      expect(repeated.status, AiHistoryGenerationStatus.responseUnknown);
      expect(_regenFiles(f.directory), before);
    },
  );

  test(
    'interrupted marker publication recovers and confirms once without resending',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      final initialGeneration =
          (await f.writer.readSnapshot()).inspection.generation!;
      f.markers.failNextWrite = true;
      final first = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => _success(),
      );
      expect(first.status, AiHistoryGenerationStatus.responseUnknown);
      expect(first.comment, isNull);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isTrue);
      expect(
        await f.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.committed,
      );
      final afterRecovery = _regenFiles(f.directory);
      expect(
        await f.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.noPendingOperation,
      );
      final confirmed = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => fail('confirmation must not resend'),
      );
      expect(confirmed.status, AiHistoryGenerationStatus.committed);
      expect(confirmed.newlyCommitted, isTrue);
      expect(confirmed.comment, _warningText);
      expect(
        (await f.writer.readSnapshot()).inspection.generation,
        initialGeneration + 1,
      );
      expect(_regenFiles(f.directory), afterRecovery);
    },
  );

  test(
    'linked deletion completes during communication without resurrecting its AI comment',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      final deletion = DailyAiDeletionService(f.writer);
      final header = [
        '日付',
        for (var col = 1; col < 18; col++) 'col$col',
      ].join(',');
      final row = [_regenDate, ...List.filled(17, '0')].join(',');
      final other = ['2024/02/02', ...List.filled(17, '1')].join(',');
      f
          .file(DailyAiDeletionService.dailyFile)
          .writeAsStringSync('$header\n$row\n$other\n');
      final entered = Completer<void>();
      final release = Completer<void>();
      final regeneration = f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) async {
          entered.complete();
          await release.future;
          return _success();
        },
      );
      await entered.future;
      try {
        final plan = (await deletion.planDeletion(dates: {_regenDate}))!;
        final result = await deletion.commitDeletion(plan);
        expect(result.daily, DailyDeletionStatus.committed);
        expect(result.ai, LinkedAiDeletionStatus.committed);
      } finally {
        release.complete();
      }
      final before = _regenFiles(f.directory);
      final result = await regeneration;
      expect(result.status, AiHistoryGenerationStatus.conflict);
      expect(result.comment, isNull);
      expect(
        (await f.writer.readSnapshot()).classifyKey(_regenDate, 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        f.file(DailyAiDeletionService.dailyFile).readAsStringSync(),
        '$header\n$other\n',
      );
      expect(_regenFiles(f.directory), before);
    },
  );

  test(
    'a generation exception releases the in-flight entry for a new explicit request',
    () async {
      final f = _Fixture();
      await _managedRegen(f);
      final before = _regenFiles(f.directory);
      final first = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) async => throw const SocketException('synthetic'),
      );
      expect(first.status, AiHistoryGenerationStatus.generationUnavailable);
      expect(_regenFiles(f.directory), before);
      final second = await f.service.regenerate(
        _regenDate,
        'daily',
        generate: (_) => _success(),
      );
      expect(second.status, AiHistoryGenerationStatus.committed);
      expect(second.newlyCommitted, isTrue);
    },
  );
}

void _replacementFreshnessTests() {
  for (final change in [
    'same text',
    'unrelated',
    'deletion hold',
    'unreadable marker',
    'cleanup reply',
    'lost reply',
  ]) {
    test(
      'historical replacement confirmation stays distinct from current body: $change',
      () async {
        final f = _Fixture();
        await _managedRegen(f);
        final committed = Completer<void>();
        final release = Completer<void>();
        f.writer.interceptReplacement = (ticket, text) async {
          final result = await f.writer.writeReplacementNormally(ticket, text);
          expect(result, AiHistoryCommitStatus.committed);
          committed.complete();
          await release.future;
          if (change == 'lost reply')
            throw TimeoutException('synthetic lost reply');
          return change == 'cleanup reply'
              ? AiHistoryCommitStatus.committedPendingCleanup
              : result;
        };
        final opening = f.service.regenerate(
          _regenDate,
          'daily',
          generate: (_) => _success(),
        );
        await committed.future;
        try {
          switch (change) {
            case 'same text':
              final newer =
                  (await f.writer.prepareReplacement(_regenDate, 'daily'))!;
              expect(
                await f.writer.writeReplacementNormally(newer, _warningText),
                AiHistoryCommitStatus.committed,
              );
            case 'unrelated':
              expect(
                await f.writer.commitMutation(
                  AppendAiHistoryRow({
                    'date': '2024/02/05',
                    'type': 'daily',
                    'comment': 'synthetic other',
                  }),
                ),
                AiHistoryCommitStatus.committed,
              );
            case 'deletion hold':
              f
                  .file(DailyAiDeletionService.markerFile)
                  .writeAsStringSync('synthetic unmatched marker');
            case 'unreadable marker':
              f.markers.marker = null;
            case 'cleanup reply':
            case 'lost reply':
              expect(
                await f.writer.commitMutation(
                  const DeleteAiHistoryKey(date: _regenDate, type: 'daily'),
                ),
                AiHistoryCommitStatus.committed,
              );
          }
        } finally {
          release.complete();
        }
        final result = await opening;
        expect(
          result.status,
          change == 'cleanup reply'
              ? AiHistoryGenerationStatus.committedPendingCleanup
              : AiHistoryGenerationStatus.committed,
        );
        expect(result.newlyCommitted, isTrue);
        expect(
          result.replacementBody,
          change == 'unrelated'
              ? AiHistoryReplacementBody.current
              : AiHistoryReplacementBody.unavailable,
        );
        expect(result.comment, change == 'unrelated' ? _warningText : isNull);
      },
    );
  }

  test('a joined request rechecks the body after the original reply', () async {
    final f = _Fixture();
    await _managedRegen(f);
    final inspectionStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final joinedChecking = Completer<void>();
    final releaseJoined = Completer<void>();
    var inspections = 0;
    f.writer.interceptInspection = (ticket) async {
      if (++inspections == 1) {
        inspectionStarted.complete();
        await releaseFirst.future;
      } else {
        joinedChecking.complete();
        await releaseJoined.future;
      }
      return f.writer.inspectNormally(ticket);
    };
    final first = f.service.regenerate(
      _regenDate,
      'daily',
      generate: (_) => _success(),
    );
    await inspectionStarted.future;
    final joined = f.service.regenerate(
      _regenDate,
      'daily',
      generate: (_) => fail('joined request must not regenerate'),
    );
    // Let both requests use the same in-flight result before returning it.
    await f.writer.readSnapshot();
    releaseFirst.complete();
    expect((await first).replacementBody, AiHistoryReplacementBody.current);
    await joinedChecking.future.timeout(const Duration(seconds: 5));
    try {
      expect(
        await f.writer.commitMutation(
          const DeleteAiHistoryKey(date: _regenDate, type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
    } finally {
      releaseJoined.complete();
    }
    final result = await joined;
    expect(result.status, AiHistoryGenerationStatus.committed);
    expect(result.newlyCommitted, isFalse);
    expect(result.replacementBody, AiHistoryReplacementBody.unavailable);
    expect(result.comment, isNull);
  });
}
