import 'support/ai_consent_fixture.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/l10n/ai_result_message.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';

AiHistoryGenerationResult failed(AiCommunicationFailure failure) =>
    AiHistoryGenerationResult(
      AiHistoryGenerationStatus.communicationFailed,
      communicationFailure: failure,
    );

void main() {
  for (final lang in ['ja', 'en']) {
    test('$lang maps transport and save outcomes independently', () {
      final l10n = lookupAppLocalizations(Locale(lang));
      for (final (failure, expected) in [
        (const AiCommunicationTimeout(), l10n.aiResultTimeout),
        (const AiCommunicationHttpError(504), l10n.aiResultTimeout),
        (const AiCommunicationNetworkError(), l10n.aiResultNetworkError),
        (const AiCommunicationHttpError(429), l10n.aiResultUnavailable),
        (const AiCommunicationHttpError(500), l10n.aiResultUnavailable),
        (const AiCommunicationHttpError(503), l10n.aiResultUnavailable),
        (const AiCommunicationInvalidResponse(), l10n.aiResultUnavailable),
        (const AiCommunicationEmptyComment(), l10n.aiResultUnavailable),
      ]) {
        expect(aiResultMessage(l10n, failed(failure)), expected);
        expect(
          aiResultMessage(l10n, failed(failure), dailyRecordCommitted: true),
          '$expected\n${l10n.aiResultDailyRecordSaved}',
        );
      }
      for (final (status, expected) in [
        (
          AiHistoryGenerationStatus.failedBeforeReplacement,
          l10n.aiResultSaveFailed,
        ),
        (
          AiHistoryGenerationStatus.responseUnknown,
          l10n.aiResultSaveUnverified,
        ),
        (
          AiHistoryGenerationStatus.recoveryRequired,
          l10n.aiResultSaveUnverified,
        ),
        (AiHistoryGenerationStatus.notEligible, null),
      ]) {
        expect(
          aiResultMessage(l10n, AiHistoryGenerationResult(status)),
          expected,
        );
      }
      for (final (status, expected) in [
        (AiHistoryGenerationStatus.existing, null),
        (AiHistoryGenerationStatus.committed, null),
        (
          AiHistoryGenerationStatus.committedPendingCleanup,
          l10n.aiResultCleanupPending,
        ),
      ]) {
        expect(
          aiResultMessage(
            l10n,
            AiHistoryGenerationResult(status, comment: 'synthetic'),
            dailyRecordCommitted: true,
          ),
          expected,
        );
      }
    });

    test(
      '$lang maps JSON 504 and gateway HTML 504 like a local timeout',
      () async {
        final l10n = lookupAppLocalizations(Locale(lang));
        for (final body in [
          '{"error":"upstream_timeout"}',
          '<html>synthetic</html>',
        ]) {
          final result = await runWithTestAiClient(
            () => AiCommunication.daily(
              'https://synthetic.invalid/comment',
              {},
              formatComment: (text) => text,
            ),
            () => MockClient((_) async => http.Response(body, 504)),
          );
          expect(result, isA<AiCommunicationHttpError>());
          expect(
            aiResultMessage(l10n, failed(result as AiCommunicationFailure)),
            aiResultMessage(l10n, failed(const AiCommunicationTimeout())),
          );
        }
      },
    );
  }
}
