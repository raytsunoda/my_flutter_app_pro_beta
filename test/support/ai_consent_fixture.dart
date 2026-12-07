import 'package:http/http.dart' as http;
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';

final class TestAiConsentStore implements AiConsentStore {
  String? record;
  String? stop;

  @override
  Future<String?> readRecord() async => record;
  @override
  Future<String?> readStopMarker() async => stop;
  @override
  Future<void> writeRecord(String value) async => record = value;
  @override
  Future<void> writeStopMarker(String value) async => stop = value;
  @override
  Future<void> clearStopMarker() async => stop = null;
}

Future<AiConsentService> testAiConsent() async {
  final service = AiConsentService.forTesting(TestAiConsentStore());
  await service.grant();
  await service.confirmUse(confirmed: true);
  if (service.issueToken() == null)
    throw StateError('Test consent unavailable');
  return service;
}

Future<T> runWithTestAiClient<T>(
  Future<T> Function() body,
  http.Client Function() client,
) async {
  final consent = await testAiConsent();
  return AiConsentRequest.withLegacyConsent(
    consent,
    () => AiConsentRequest.capture(
      consent,
    ).run(() => http.runWithClient(body, client)),
  );
}

extension ConsentForFixtureWrites on AiHistoryWriter {
  Future<AiHistoryCommitStatus> commitFixtureGenerated(
    AiHistoryGenerationTicket ticket,
    AppendAiHistoryRow row,
  ) async {
    final consent = await testAiConsent();
    return AiConsentRequest.capture(
      consent,
    ).run(() => commitGenerated(ticket, row));
  }

  Future<AiHistoryCommitStatus> commitFixtureReplacement(
    AiHistoryReplacementTicket ticket,
    String comment,
  ) async {
    final consent = await testAiConsent();
    return AiConsentRequest.capture(
      consent,
    ).run(() => commitReplacement(ticket, comment));
  }
}
