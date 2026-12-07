import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/l10n/strings.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';

import 'support/ai_consent_fixture.dart';
import 'support/reflection_test_support.dart';

final class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? current;
  bool failWrites = false;
  bool failReadback = false;
  bool _failNextRead = false;
  @override
  Future<AiHistoryMarker?> read() async {
    if (_failNextRead) {
      _failNextRead = false;
      throw const FileSystemException('synthetic marker readback failure');
    }
    return current;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async {
    if (failWrites) throw const FileSystemException('synthetic marker failure');
    current = marker;
    _failNextRead = failReadback;
  }
}

class _Fixture {
  _Fixture({this.fresh = false})
    : dir = Directory.systemTemp.createTempSync('e4e2-policy-') {
    addTearDown(() => dir.deleteSync(recursive: true));
  }
  final Directory dir;
  final bool fresh;
  final markers = _Markers();
  DateTime now = DateTime(2024, 1, 31);
  int calls = 0;

  AiHistoryStore get store => AiHistoryStore(
    dir,
    generationClock: () => now,
    verifiedFreshInstallation: fresh,
  );
  AiHistoryWriter get writer => AiHistoryWriter(store, markers);
  DailyAiDeletionService get daily => DailyAiDeletionService(writer);
  File file(String name) => File('${dir.path}/$name');
  List<int> records(Iterable<String> days) => ManagedAppData.encodeDaily([
    CsvLoader.header,
    for (final day in days)
      [day, ...List<String>.filled(16, '1'), 'synthetic memo'],
  ]);

  Future<AiHistoryGenerationService> service({
    Future<AiHistoryDraftOutcome?> Function(AiHistoryKey)? generate,
  }) async => AiHistoryGenerationService(writer, (key) async {
    calls++;
    return generate == null
        ? const AiHistoryDraft('synthetic reflection')
        : generate(key);
  }, consent: await testAiConsent());

  Future<void> native(String date) async {
    final result = await daily.saveDaily(
      (old) {
        final rows =
            old.isEmpty ? [CsvLoader.header] : ManagedAppData.decodeDaily(old);
        return ManagedAppData.encodeDaily([
          rows.first,
          ...rows.skip(1).where((row) => row.first != date),
          [date, ...List<String>.filled(16, '1'), 'synthetic memo'],
        ]);
      },
      createIfMissing: true,
      nativeInputDate: date,
    );
    expect(result.committed, isTrue);
  }

  Map<String, dynamic> get state =>
      jsonDecode(file(AiHistoryStore.stateFile).readAsStringSync())
          as Map<String, dynamic>;
}

void main() {
  test(
    'missing legacy keys remain held while preserved rows can be read',
    () async {
      final f = _Fixture();
      const history = 'date,type,comment\n2024/01/28,daily,existing synthetic';
      for (final name in [
        AiHistoryStore.mainFile,
        AiHistoryStore.backupFile,
        AiHistoryStore.previousBackupFile,
      ]) {
        f.file(name).writeAsStringSync(history);
      }
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      for (final day in [29, 30, 31]) {
        await f.native('2024/01/$day');
        expect(
          (await service.ensureDaily(DateTime(2024, 1, day))).newlyCommitted,
          isFalse,
        );
      }
      expect(
        (await service.ensureDaily(DateTime(2024, 1, 28))).comment,
        'existing synthetic',
      );
      expect(f.file(AiHistoryStore.mainFile).readAsStringSync(), history);
      expect(f.calls, 0);
    },
  );

  test(
    'post-boundary daily and full weekly and monthly periods are generated',
    () async {
      final f = _Fixture();
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      f.now = DateTime(2024, 3, 1);
      await f.native('2024/02/01');
      await f.native('2024/02/05');
      expect(
        (await service.ensureWeekly(DateTime(2024, 2, 4))).newlyCommitted,
        isFalse,
      );
      expect(
        (await service.ensureMonthly(DateTime(2024, 1, 31))).newlyCommitted,
        isFalse,
      );
      expect(
        (await service.ensureDaily(DateTime(2024, 2, 5))).newlyCommitted,
        isTrue,
      );
      expect(
        (await service.ensureWeekly(DateTime(2024, 2, 11))).newlyCommitted,
        isTrue,
      );
      expect(
        (await service.ensureMonthly(DateTime(2024, 2, 29))).newlyCommitted,
        isTrue,
      );
      expect(f.calls, 3);
      final restart = await f.service();
      f.now = DateTime(2024, 1, 10);
      await restart.start();
      expect(f.state['generationPolicy']['day'], '2024/01/31');
      expect(f.state['schemaVersion'], 2);
    },
  );

  test(
    'explicitly verified fresh installations permit the first native day',
    () async {
      final f = _Fixture(fresh: true);
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      expect(f.state['generationPolicy']['fresh'], isTrue);
      await f.native('2024/01/31');
      expect(
        (await service.ensureDaily(DateTime(2024, 1, 31))).newlyCommitted,
        isTrue,
      );
    },
  );

  test(
    'future-dated backup holds generation without modifying the backup',
    () async {
      final f = _Fixture();
      final history = 'date,type,comment\n2024/01/01,daily,synthetic current';
      final backup = 'date,type,comment\n2030/01/01,daily,synthetic future';
      f.file(AiHistoryStore.mainFile).writeAsStringSync(history);
      f.file(AiHistoryStore.backupFile).writeAsStringSync(backup);
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      expect(f.state['generationPolicy']['day'], '2030/01/01');
      expect(f.state['generationPolicy']['futureConflict'], isTrue);
      f.now = DateTime(2030, 2, 1);
      await f.native('2030/02/01');
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.file(AiHistoryStore.backupFile).readAsStringSync(), backup);
      expect(f.calls, 0);
    },
  );

  test(
    'identical imported bytes invalidate evidence and in-flight generation',
    () async {
      final f = _Fixture();
      final entered = Completer<void>();
      final reply = Completer<AiHistoryDraft>();
      final service = await f.service(
        generate: (_) {
          entered.complete();
          return reply.future;
        },
      );
      await service.start();
      f.now = DateTime(2024, 2, 1);
      await f.native('2024/02/01');
      final operation = service.ensureDaily(f.now);
      await entered.future;
      final prior = f.file(DailyAiDeletionService.dailyFile).readAsBytesSync();
      expect((await f.daily.saveDaily((_) => prior)).committed, isTrue);
      reply.complete(const AiHistoryDraft('synthetic late response'));
      final result = await operation;
      expect(result.status, AiHistoryGenerationStatus.generationHeld);
      expect(result.comment, isNull);
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 1);
    },
  );

  test('managed deletion cannot be cleared by a newer native save', () async {
    final f = _Fixture();
    final service = await f.service();
    await service.start();
    f.now = DateTime(2024, 2, 1);
    await f.native('2024/02/01');
    expect((await service.ensureDaily(f.now)).isSaved, isTrue);
    expect(
      await f.writer.commitMutation(
        const DeleteAiHistoryKey(date: '2024/02/01', type: 'daily'),
      ),
      AiHistoryCommitStatus.committed,
    );
    await f.native('2024/02/01');
    expect((await service.ensureDaily(f.now)).isSaved, isFalse);
    expect(f.calls, 1);
  });

  test(
    'old managed metadata migrates without losing deletion records',
    () async {
      final f = _Fixture();
      final legacyWriter = AiHistoryWriter(AiHistoryStore(f.dir), f.markers);
      await legacyWriter.initialize();
      await legacyWriter.commitMutation(
        const DeleteAiHistoryKey(date: '2024/01/01', type: 'daily'),
      );
      expect(f.state.containsKey('generationPolicy'), isFalse);
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      expect(f.state['generationPolicy']['day'], '2024/01/31');
      expect(
        (await f.writer.readSnapshot()).classifyKey('2024/01/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
    },
  );

  test(
    'boundary tampering blocks generation without preventing normal daily saves',
    () async {
      final f = _Fixture();
      final service = await f.service();
      await service.start();
      final data = f.state;
      data['generationPolicy']['day'] = '2020/01/01';
      f.file(AiHistoryStore.stateFile).writeAsStringSync(jsonEncode(data));
      f.now = DateTime(2024, 2, 1);
      await f.native('2024/02/01');
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 0);
    },
  );
  test(
    'same-content daily restore does not restore or reuse AI evidence',
    () async {
      final f = _Fixture();
      final service = await f.service();
      await service.start();
      f.now = DateTime(2024, 2, 1);
      await f.native('2024/02/01');
      expect(
        await f.writer.generationEligibility('2024/02/01', 'daily'),
        AiGenerationEligibility.allowed,
      );
      final daily = f.daily;
      final point = (await daily.listRestorePoints()).first;
      expect(
        await daily.restoreDaily((await daily.prepareDailyRestore(point))!),
        DailyRestoreStatus.committed,
      );
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 0);
    },
  );

  test(
    'management-marker write interruption leaves a recoverable journal',
    () async {
      final f = _Fixture();
      f.markers.failWrites = true;
      final interrupted = await f.service();
      expect(await interrupted.start(), AiHistoryCommitStatus.recoveryRequired);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isTrue);
      expect((await interrupted.ensureDaily(f.now)).newlyCommitted, isFalse);
      f.markers.failWrites = false;
      final restarted = await f.service();
      expect(await restarted.start(), AiHistoryCommitStatus.committed);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isFalse);
      expect(f.calls, 0);
    },
  );

  test(
    'retry checks the same permit after an intervening identical save',
    () async {
      final f = _Fixture();
      final entered = Completer<void>();
      final release = Completer<void>();
      var sends = 0;
      final service = await f.service(
        generate: (_) async {
          final result = await http.runWithClient(
            () => AiCommunication.period('https://example.invalid/ai', {
              'kind': 'weekly',
            }, formatComment: (x) => x),
            () => MockClient((_) async {
              sends++;
              if (sends == 1) {
                entered.complete();
                await release.future;
              }
              throw http.ClientException('synthetic send failure');
            }),
          );
          return switch (result) {
            AiCommunicationFailure() => AiHistoryDraftFailure(result),
            AiCommunicationSuccess(:final comment) => AiHistoryDraft(comment),
          };
        },
      );
      await service.start();
      f.now = DateTime(2024, 2, 12);
      await f.native('2024/02/05');
      final pending = service.ensureWeekly(DateTime(2024, 2, 11));
      await entered.future;
      await f.native('2024/02/05');
      release.complete();
      final outcome = await pending;
      expect(outcome.status, AiHistoryGenerationStatus.generationHeld);
      expect(outcome.comment, isNull);
      expect(sends, 1);
      expect((await f.writer.readSnapshot()).rows, isEmpty);
    },
  );

  test(
    'unconfirmed evidence and rolled-back metadata cannot authorize generation',
    () async {
      final f = _Fixture();
      final service = await f.service();
      await service.start();
      f.now = DateTime(2024, 2, 1);
      await f.native('2024/02/01');
      final marker = f.file('ai_comment_log_input_evidence_pending');
      marker.writeAsStringSync('synthetic pending');
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      marker.deleteSync();
      final original = f.state;
      expect(
        await f.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/02/01', type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
      f.file(AiHistoryStore.stateFile).writeAsStringSync(jsonEncode(original));
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 0);
    },
  );
  for (final language in ['ja', 'en']) {
    for (final saved in [false, true]) {
      testWidgets(
        'zero eligible backfill shows $language correct notice without consent or cost (saved=$saved)',
        (tester) async {
          final f = _Fixture();
          final calls = mockDocumentsDirectory(
            tester,
            reflectionTestDirectory(),
          );
          f
              .file(DailyAiDeletionService.dailyFile)
              .writeAsBytesSync(f.records(['2024/01/30']));
          if (saved) {
            f
                .file(AiHistoryStore.mainFile)
                .writeAsStringSync(
                  'date,type,comment\n2024/01/30,daily,synthetic saved reflection',
                );
          }
          await tester.runAsync(() async {
            final data = await ManagedAppData.forTesting(
              directory: f.dir,
              markers: f.markers,
              now: () => f.now,
              isPro: () => true,
              pickCsv: () async => null,
              shareCsv: (_) async {},
              generate: (_) async => fail('generation must not run'),
            );
            expect(await data.start(), isTrue);
            if (saved) {
              final view = await data.reader.read();
              expect(
                view.savedComment('2024/01/30', 'daily'),
                'synthetic saved reflection',
              );
            }

            await tester.pumpWidget(
              ManagedAppScope(
                data: data,
                child: MaterialApp(
                  locale: Locale(language),
                  localizationsDelegates:
                      AppLocalizations.localizationsDelegates,
                  supportedLocales: AppLocalizations.supportedLocales,
                  home: const AiCommentHistoryScreen(),
                ),
              ),
            );
          });
          final context = tester.element(find.byType(AiCommentHistoryScreen));
          final ui = AppLocalizations.of(context);
          final strings = S.of(context);
          final backfill = find.text(strings.backfill);
          await pumpUntilVisible(tester, backfill);
          final savedDate = find.text('2024/01/30');
          if (saved) await pumpUntilVisible(tester, savedDate);
          await tester.runAsync(() => tester.tap(backfill));
          await pumpUntilVisible(
            tester,
            find.text(saved ? ui.aiNoBackfillCandidates : ui.aiPreviousTitle),
          );
          if (saved) {
            expect(find.text(ui.aiPreviousTitle), findsNothing);
            await pumpUntilVisible(tester, savedDate);
          }
          expect(find.text(ui.aiConsentTitle), findsNothing);
          expect(find.text(strings.backfillBody), findsNothing);
          expect(calls, isEmpty);
        },
      );
    }
  }
  test(
    'an archived restore point prevents classifying the area as fresh',
    () async {
      final f = _Fixture(fresh: true);
      f
          .file('.daily-before-restore-synthetic.csv')
          .writeAsBytesSync(f.records(['2024/01/20']));
      final service = await f.service();
      expect(await service.start(), AiHistoryCommitStatus.committed);
      expect(f.state['generationPolicy']['fresh'], isFalse);
      await f.native('2024/01/31');
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 0);
    },
  );
  test(
    'readback failure after publishing the marker cannot authorize a send',
    () async {
      final f = _Fixture();
      f.markers.failReadback = true;
      final initial = await f.service();
      expect(await initial.start(), AiHistoryCommitStatus.recoveryRequired);
      expect((await initial.ensureDaily(f.now)).isSaved, isFalse);
      expect(f.calls, 0);
      f.markers.failReadback = false;
      expect(
        await (await f.service()).start(),
        AiHistoryCommitStatus.committed,
      );
      expect(f.state['generationPolicy']['day'], '2024/01/31');
    },
  );

  test(
    'withdrawal during permitted generation suppresses its delayed response',
    () async {
      final f = _Fixture();
      final owner = await testAiConsent();
      final entered = Completer<void>();
      final response = Completer<AiHistoryDraft>();
      final service = AiHistoryGenerationService(f.writer, (_) {
        entered.complete();
        return response.future;
      }, consent: owner);
      await service.start();
      f.now = DateTime(2024, 2, 1);
      await f.native('2024/02/01');
      final result = service.ensureDaily(f.now);
      await entered.future;
      await owner.withdraw();
      response.complete(const AiHistoryDraft('synthetic delayed comment'));
      expect((await result).consentStop, AiRequestStop.expired);
      expect((await f.writer.readSnapshot()).rows, isEmpty);
    },
  );
  test(
    'invalid proof path pauses AI while preserving normal daily writes',
    () async {
      final f = _Fixture();
      final service = await f.service();
      await service.start();
      f.now = DateTime(2024, 2, 1);
      final outside = Directory.systemTemp.createTempSync('e4e2-proof-decoy-');
      addTearDown(() => outside.deleteSync(recursive: true));
      final decoy = File('${outside.path}/synthetic.txt')
        ..writeAsStringSync('synthetic');
      Link(
        f.file('ai_comment_log_input_evidence.json').path,
      ).createSync(decoy.path);
      await f.native('2024/02/01');
      expect(
        f.file(DailyAiDeletionService.dailyFile).readAsStringSync(),
        contains('2024/02/01'),
      );
      expect((await service.ensureDaily(f.now)).newlyCommitted, isFalse);
      expect(f.calls, 0);
      expect(decoy.readAsStringSync(), 'synthetic');
    },
  );
}
