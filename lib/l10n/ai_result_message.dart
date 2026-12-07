import '../gen_l10n/app_localizations.dart';
import '../services/ai_communication.dart';
import '../services/ai_history_generation_service.dart';

/// An optional notice for the screen. Comment text is read separately.
String? aiResultMessage(
  AppLocalizations l10n,
  AiHistoryGenerationResult? result, {
  bool dailyRecordCommitted = false,
}) {
  final message = switch (result?.status) {
    AiHistoryGenerationStatus.communicationFailed => switch (result
        ?.communicationFailure) {
      AiCommunicationTimeout() ||
      AiCommunicationHttpError(statusCode: 504) => l10n.aiResultTimeout,
      AiCommunicationNetworkError() => l10n.aiResultNetworkError,
      _ => l10n.aiResultUnavailable,
    },
    AiHistoryGenerationStatus.generationUnavailable => l10n.aiResultUnavailable,
    AiHistoryGenerationStatus.failedBeforeReplacement =>
      l10n.aiResultSaveFailed,
    AiHistoryGenerationStatus.recoveryRequired ||
    AiHistoryGenerationStatus.responseUnknown => l10n.aiResultSaveUnverified,
    AiHistoryGenerationStatus.committedPendingCleanup =>
      result!.isSaved ? l10n.aiResultCleanupPending : null,
    _ => null,
  };
  if (message == null ||
      !dailyRecordCommitted ||
      result!.status == AiHistoryGenerationStatus.committedPendingCleanup) {
    return message;
  }
  return '$message\n${l10n.aiResultDailyRecordSaved}';
}
