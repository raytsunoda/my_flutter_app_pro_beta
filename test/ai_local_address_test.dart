import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/ai_local_address.dart';

import 'support/ai_consent_fixture.dart';

const _url = 'https://example.invalid/ai';

final class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? marker;

  @override
  Future<AiHistoryMarker?> read() async => marker;
  @override
  Future<void> write(AiHistoryMarker value) async => marker = value;
}

void main() {
  for (final (name, language, body, expected) in [
    ('葵', 'ja', '穏やかな一日でした。', '葵さん、穏やかな一日でした。'),
    ('葵さん、', 'ja', 'ユーザーさん、葵さん、\n本文の葵さんはそのまま。', '葵さん、本文の葵さんはそのまま。'),
    ('葵様', 'ja', '葵様\n穏やかな一日でした。', '葵様、穏やかな一日でした。'),
    (
      ' Alexさん ',
      'en',
      'Dear User, Alex, The words “You matter” remain.',
      'Hi Alex. The words “You matter” remain.',
    ),
    ('Alex.', 'en', 'A quiet day.', 'Hi Alex. A quiet day.'),
    (null, 'ja', 'ユーザーさん、日々のこと。', '日々のこと。'),
    ('  ', 'en', 'A quiet day.', 'A quiet day.'),
    (
      'Alex',
      'en',
      'Alex is part of this sentence.',
      'Hi Alex. Alex is part of this sentence.',
    ),
    (
      'Alex',
      'en',
      'Hi Alex. iPhone, NASA, and I stayed as written.',
      'Hi Alex. iPhone, NASA, and I stayed as written.',
    ),
  ]) {
    test('local address - $name ($language) - $body', () {
      expect(
        applyAiLocalAddress(body, (name: name, languageCode: language)),
        expected,
      );
    });
  }

  test(
    'unknown payload fields are dropped; free text in prompt is untouched',
    () async {
      final owner = await testAiConsent();
      final request = AiConsentRequest.capture(owner);
      const memo = 'I spoke to AnotherName in a user-written entry.';
      final received = <String>[];
      final result = await request.run(
        () => http.runWithClient(
          () => AiCommunication.period(
            _url,
            {
              'kind': 'weekly',
              'prompt': memo,
              'name': 'AnotherName',
              'callName': 'AnotherName',
              'metrics': {'displayName': 'AnotherName'},
            },
            formatComment: (x) => x,
            localAddress: () => (name: 'AnotherName', languageCode: 'en'),
          ),
          () => MockClient((r) async {
            received.add(r.body);
            return http.Response('{"comment":"User, A reflection."}', 200);
          }),
        ),
      );
      expect(received, ['{"kind":"weekly","prompt":"$memo"}']);
      expect(
        (result as AiCommunicationSuccess).comment,
        'Hi AnotherName. A reflection.',
      );
    },
  );

  test(
    'HTTP error, exception and blank response do not read the local name or log raw content',
    () async {
      final owner = await testAiConsent();
      final request = AiConsentRequest.capture(owner);
      final logs = <String>[];
      var nameReads = 0;
      await runZoned(
        () async {
          for (final status in [0, 200, 504]) {
            final result = await request.run(
              () => http.runWithClient(
                () => AiCommunication.daily(
                  _url,
                  {'prompt': 'SyntheticPromptMarker'},
                  formatComment: (x) => x,
                  localAddress: () {
                    nameReads++;
                    return (name: 'SyntheticNameMarker', languageCode: 'en');
                  },
                ),
                () => MockClient((_) async {
                  if (status == 0) throw StateError('SyntheticRawErrorMarker');
                  return http.Response(
                    status == 200
                        ? '{"comment":" "}'
                        : 'SyntheticRawErrorMarker',
                    status,
                  );
                }),
              ),
            );
            expect(result, isA<AiCommunicationFailure>());
          }
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => logs.add(line),
        ),
      );
      expect(nameReads, 0);
      expect(logs, isEmpty);
    },
  );

  test(
    'managed local address uses an explicit dependency and withdrawal prevents saving',
    () async {
      final area = Directory.systemTemp.createTempSync('ai-local-address-');
      addTearDown(() => area.deleteSync(recursive: true));
      final owner = await testAiConsent();
      final writer = AiHistoryWriter(AiHistoryStore(area), _Markers());
      final started = Completer<void>();
      final name = Completer<AiLocalAddress>();
      final generation = AiHistoryGenerationService(
        writer,
        (_) async => const AiHistoryDraft('A reflection.'),
        consent: owner,
        localAddress: () {
          started.complete();
          return name.future;
        },
      );
      await generation.start();
      final file = File('${area.path}/${AiHistoryStore.mainFile}');
      final before = await file.readAsBytes();
      final pending = generation.ensureDaily(DateTime(2024, 2, 10));
      await started.future;
      await owner.withdraw();
      name.complete((name: 'SyntheticName', languageCode: 'en'));
      final result = await pending;
      expect(result.consentStop, AiRequestStop.expired);
      expect(result.comment, isNull);
      expect(result.newlyCommitted, isFalse);
      expect(await file.readAsBytes(), before);
    },
  );
}
