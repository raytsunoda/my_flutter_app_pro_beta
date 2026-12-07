import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';

import 'support/ai_consent_fixture.dart';

const _url = 'https://example.invalid/ai';
String _identity(String text) => text;

final class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? value;
  Future<void> Function()? beforeRead;
  Future<void> Function()? beforeWrite;

  @override
  Future<AiHistoryMarker?> read() async {
    await beforeRead?.call();
    return value;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async {
    await beforeWrite?.call();
    value = marker;
  }
}

void main() {
  for (final scenario in [
    'missing owner',
    'unset',
    'denied',
    'withdrawn',
    'version change',
    'corrupt',
    'confirmation required',
    'storage failure',
  ]) {
    test('HTTP client is never acquired with $scenario', () async {
      final store = TestAiConsentStore();
      var owner = AiConsentService.forTesting(store);
      switch (scenario) {
        case 'missing owner':
        case 'unset':
          break;
        case 'denied':
          await owner.deny();
        case 'withdrawn':
          await owner.withdraw();
        case 'version change':
          await owner.grant();
          owner = AiConsentService.forTesting(store, documentVersion: 2);
        case 'corrupt':
          store.record = 'invalid';
        case 'confirmation required':
          await owner.grant();
          owner = AiConsentService.forTesting(store);
        case 'storage failure':
          owner = AiConsentService.forTesting(_FailingStore());
          await owner.grant();
      }
      await owner.initialize();
      var clients = 0;
      final request = AiConsentRequest.capture(
        scenario == 'missing owner' ? null : owner,
      );
      await request.run(
        () => http.runWithClient(
          () async {
            for (final transport in [
              AiCommunication.daily,
              AiCommunication.period,
            ]) {
              expect(
                await transport(_url, {}, formatComment: _identity),
                isA<AiCommunicationConsentBlocked>(),
              );
            }
          },
          () {
            clients++;
            return MockClient((_) async => http.Response('unexpected', 500));
          },
        ),
      );
      expect(clients, 0);
    });
  }

  test(
    'withdrawal immediately before HTTP dispatch stops the request',
    () async {
      final owner = await testAiConsent();
      final request = AiConsentRequest.capture(owner);
      var sends = 0;
      final result = await request.run(
        () => http.runWithClient(
          () => AiCommunication.daily(_url, {}, formatComment: _identity),
          () {
            unawaited(owner.withdraw());
            return MockClient((_) async {
              sends++;
              return http.Response('unexpected', 500);
            });
          },
        ),
      );
      expect(result, isA<AiCommunicationConsentBlocked>());
      expect(sends, 0);
    },
  );

  testWidgets('withdrawal during retry delay prevents the next attempt', (
    tester,
  ) async {
    final owner = await testAiConsent();
    var sends = 0;
    final result = AiConsentRequest.capture(owner).run(
      () => http.runWithClient(
        () => AiCommunication.period(_url, {}, formatComment: _identity),
        () => MockClient((_) async {
          sends++;
          throw http.ClientException('synthetic');
        }),
      ),
    );
    await tester.pump();
    expect(sends, 1);
    await owner.withdraw();
    await tester.pump(const Duration(milliseconds: 400));
    expect(await result, isA<AiCommunicationConsentBlocked>());
    expect(sends, 1);
  });

  for (final duringCommit in [false, true]) {
    test(
      'managed commit is rejected after revocation at ${duringCommit ? 'journal' : 'HTTP'}',
      () async {
        final directory = Directory.systemTemp.createTempSync(
          'ai-consent-boundary-',
        );
        addTearDown(() => directory.deleteSync(recursive: true));
        final owner = await testAiConsent();
        final markers = _Markers();
        final writer = AiHistoryWriter(AiHistoryStore(directory), markers);
        final started = Completer<void>();
        final response = Completer<http.Response>();
        var sends = 0;
        final generation = AiHistoryGenerationService(writer, (_) async {
          final result = await http.runWithClient(
            () => AiCommunication.daily(_url, {}, formatComment: _identity),
            () => MockClient((_) {
              sends++;
              started.complete();
              return response.future;
            }),
          );
          return switch (result) {
            AiCommunicationSuccess(:final comment) => AiHistoryDraft(comment),
            AiCommunicationFailure() => AiHistoryDraftFailure(result),
          };
        }, consent: owner);
        await generation.start();
        final file = File('${directory.path}/${AiHistoryStore.mainFile}');
        final before = await file.readAsBytes();
        final pending = File('${directory.path}/${AiHistoryStore.pendingFile}');
        var reachedJournal = false;
        if (duringCommit) {
          markers.beforeRead = () async {
            if (reachedJournal || !pending.existsSync()) return;
            reachedJournal = true;
            await owner.withdraw();
          };
        }
        final result = generation.ensureDaily(DateTime(2024, 2, 10));
        await started.future;
        final joined = generation.ensureDaily(DateTime(2024, 2, 10));
        if (!duringCommit) {
          await owner.withdraw();
          await owner.grant();
          await owner.confirmUse(confirmed: true);
        }
        response.complete(http.Response('{"comment":"synthetic"}', 200));
        for (final outcome in await Future.wait([result, joined])) {
          expect(outcome.status, AiHistoryGenerationStatus.consentBlocked);
          expect(outcome.consentStop, AiRequestStop.expired);
          expect(outcome.comment, isNull);
          expect(outcome.newlyCommitted, isFalse);
        }
        expect(reachedJournal, duringCommit);
        expect(sends, 1);
        expect(await file.readAsBytes(), before);
        expect(await pending.exists(), isFalse);
      },
    );
  }
  for (final interrupt in [false, true]) {
    test(
      'withdrawal after CSV replacement preserves the new commit, recovery=$interrupt',
      () async {
        final area = Directory.systemTemp.createTempSync(
          'ai-consent-after-replace-',
        );
        addTearDown(() => area.deleteSync(recursive: true));
        final owner = await testAiConsent();
        final markers = _Markers();
        final writer = AiHistoryWriter(AiHistoryStore(area), markers);
        var generateCalls = 0;
        final service = AiHistoryGenerationService(writer, (_) async {
          generateCalls++;
          return const AiHistoryDraft('synthetic confirmed response');
        }, consent: owner);
        await service.start();
        final csv = File('${area.path}/${AiHistoryStore.mainFile}');
        final pending = File('${area.path}/${AiHistoryStore.pendingFile}');
        var phaseReached = false;
        markers.beforeWrite = () async {
          expect(
            await csv.readAsString(),
            contains('synthetic confirmed response'),
          );
          expect(await pending.exists(), isTrue);
          phaseReached = true;
          await owner.withdraw();
          if (interrupt)
            throw const FileSystemException('synthetic marker failure');
        };
        final invalidated = await service.ensureDaily(DateTime(2024, 2, 10));
        expect(phaseReached, isTrue);
        expect(invalidated.consentStop, AiRequestStop.expired);
        expect(invalidated.comment, isNull);
        expect(invalidated.newlyCommitted, isFalse);
        markers.beforeWrite = null;
        if (interrupt) {
          expect(
            await writer.recoverPendingCommit(),
            AiHistoryCommitStatus.committed,
          );
        }
        expect(await pending.exists(), isFalse);
        final result = await service.ensureDaily(DateTime(2024, 2, 10));
        expect(result.status, AiHistoryGenerationStatus.existing);
        expect(result.comment, 'synthetic confirmed response');
        expect(generateCalls, 1);
      },
    );
  }

  test(
    'direct generated writes need a live request and confirmed saves survive withdrawal',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'ai-consent-writer-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final owner = await testAiConsent();
      final writer = AiHistoryWriter(AiHistoryStore(directory), _Markers());
      final generation = AiHistoryGenerationService(
        writer,
        (_) async => const AiHistoryDraft('synthetic'),
        consent: owner,
      );
      await generation.start();
      const date = '2024/02/10';
      final ticket = (await writer.prepareGeneration(date, 'daily'))!;
      final row = AppendAiHistoryRow({
        'date': date,
        'type': 'daily',
        'comment': 'synthetic',
      });
      expect(
        await writer.commitGenerated(ticket, row),
        AiHistoryCommitStatus.blocked,
      );
      expect(
        (await generation.ensureDaily(DateTime(2024, 2, 10))).newlyCommitted,
        isTrue,
      );
      final replacement = (await writer.prepareReplacement(date, 'daily'))!;
      expect(
        await writer.commitReplacement(replacement, 'other'),
        AiHistoryCommitStatus.blocked,
      );
      await owner.withdraw();
      final saved = await generation.ensureDaily(DateTime(2024, 2, 10));
      expect(saved.status, AiHistoryGenerationStatus.existing);
      expect(saved.comment, 'synthetic');
      expect(saved.newlyCommitted, isFalse);
    },
  );

  test(
    'withdrawing during internal regeneration preserves the old comment',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'ai-consent-replacement-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final owner = await testAiConsent();
      final writer = AiHistoryWriter(AiHistoryStore(directory), _Markers());
      final generation = AiHistoryGenerationService(
        writer,
        (_) async => const AiHistoryDraft('previous'),
        consent: owner,
      );
      final day = DateTime(2024, 2, 10);
      expect((await generation.ensureDaily(day)).isSaved, isTrue);
      final entered = Completer<void>();
      final reply = Completer<http.Response>();
      final replacing = generation.regenerate(
        '2024/02/10',
        'daily',
        generate: (_) {
          return http.runWithClient(
            () => AiCommunication.daily(_url, {}, formatComment: _identity),
            () => MockClient((_) {
              entered.complete();
              return reply.future;
            }),
          );
        },
      );
      await entered.future;
      await owner.withdraw();
      reply.complete(http.Response('{"comment":"new"}', 200));
      final result = await replacing;
      expect(result.consentStop, AiRequestStop.expired);
      expect(result.comment, isNull);
      expect(result.newlyCommitted, isFalse);
      expect((await generation.ensureDaily(day)).comment, 'previous');
    },
  );
}

final class _FailingStore implements AiConsentStore {
  @override
  Future<String?> readRecord() async => null;
  @override
  Future<String?> readStopMarker() async => null;
  @override
  Future<void> writeRecord(String value) async => throw StateError('synthetic');
  @override
  Future<void> writeStopMarker(String value) async =>
      throw StateError('synthetic');
  @override
  Future<void> clearStopMarker() async => throw StateError('synthetic');
}
