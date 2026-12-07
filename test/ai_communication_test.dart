import 'support/ai_consent_fixture.dart';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';

const _url = 'https://synthetic.invalid/comment';
String _identity(String text) => text;

void main() {
  const cases = <(String, Object?, Type, String?)>[
    ('comment', {'comment': '  合成コメント  '}, AiCommunicationSuccess, '合成コメント'),
    (
      'text',
      {'text': 'Synthetic comment'},
      AiCommunicationSuccess,
      'Synthetic comment',
    ),
    (
      'both',
      {'comment': 'primary', 'text': 'secondary'},
      AiCommunicationSuccess,
      'primary',
    ),
    (
      'null with text',
      {'comment': null, 'text': 'fallback'},
      AiCommunicationSuccess,
      'fallback',
    ),
    (
      'invalid primary with text',
      {'comment': 1, 'text': 'fallback'},
      AiCommunicationInvalidResponse,
      null,
    ),
    (
      'empty primary with text',
      {'comment': '', 'text': 'fallback'},
      AiCommunicationEmptyComment,
      null,
    ),
    ('null', {'comment': null}, AiCommunicationInvalidResponse, null),
    ('missing', {}, AiCommunicationInvalidResponse, null),
    ('number', {'comment': 1}, AiCommunicationInvalidResponse, null),
    ('bool', {'comment': true}, AiCommunicationInvalidResponse, null),
    ('array', {'comment': []}, AiCommunicationInvalidResponse, null),
    ('object', {'comment': {}}, AiCommunicationInvalidResponse, null),
    ('empty', {'comment': ''}, AiCommunicationEmptyComment, null),
    ('whitespace', {'comment': ' \n '}, AiCommunicationEmptyComment, null),
    ('non-object JSON', [], AiCommunicationInvalidResponse, null),
    (
      'ordinary warning words',
      {'comment': '⚠ 通信、タイムアウト、エラーについてのメモ'},
      AiCommunicationSuccess,
      '⚠ 通信、タイムアウト、エラーについてのメモ',
    ),
  ];

  for (final (label, body, type, text) in cases) {
    test('$label is classified consistently', () async {
      final response = http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
      for (final request in [AiCommunication.daily, AiCommunication.period]) {
        final requests = <http.Request>[];
        final result = await runWithTestAiClient(
          () => request(_url, {'kind': 'synthetic'}, formatComment: _identity),
          () => MockClient((request) async {
            requests.add(request);
            return response;
          }),
        );
        expect(requests, hasLength(1));
        final sent = requests.single;
        final contentType = sent.headers.entries.singleWhere(
          (header) => header.key.toLowerCase() == 'content-type',
        );
        expect(contentType.value, startsWith('application/json'));
        expect(jsonDecode(sent.body), {'kind': 'synthetic'});
        expect(result.runtimeType, type);
        if (result is AiCommunicationSuccess) expect(result.comment, text);
      }
    });
  }

  for (final (status, body) in [
    (504, '{"error":"upstream_timeout"}'),
    (504, '<html>synthetic</html>'),
    (429, 'synthetic'),
    (200, '{bad json'),
  ]) {
    test('HTTP $status with body $body is never retried', () async {
      for (final request in [AiCommunication.daily, AiCommunication.period]) {
        var sends = 0;
        final result = await runWithTestAiClient(
          () => request(
            _url,
            {},
            formatComment: (_) => fail('Unexpected formatting'),
          ),
          () => MockClient((_) async {
            sends++;
            return http.Response(body, status);
          }),
        );
        expect(sends, 1);
        if (status == 200) {
          expect(result, isA<AiCommunicationInvalidResponse>());
        } else {
          expect(
            result,
            isA<AiCommunicationHttpError>().having(
              (error) => error.statusCode,
              'status code',
              status,
            ),
          );
        }
      }
    });
  }

  test('formatting runs once and its empty result is rejected', () async {
    for (final request in [AiCommunication.daily, AiCommunication.period]) {
      var calls = 0;
      final result = await runWithTestAiClient(
        () => request(
          _url,
          {},
          formatComment: (text) {
            calls++;
            expect(text, 'synthetic');
            return ' ';
          },
        ),
        () => MockClient(
          (_) async => http.Response('{"comment":" synthetic "}', 200),
        ),
      );
      expect(calls, 1);
      expect(result, isA<AiCommunicationEmptyComment>());
    }
  });

  for (final lastTimesOut in [false, true]) {
    testWidgets('daily sends once, timeout=$lastTimesOut', (tester) async {
      var sends = 0;
      final result = runWithTestAiClient(
        () => AiCommunication.daily(_url, {
          'kind': 'daily',
        }, formatComment: _identity),
        () => MockClient((_) async {
          sends++;
          if (lastTimesOut)
            await Future<void>.delayed(const Duration(seconds: 31));
          throw http.ClientException('synthetic');
        }),
      );
      final expected = expectLater(
        result,
        completion(
          lastTimesOut
              ? isA<AiCommunicationTimeout>()
              : isA<AiCommunicationNetworkError>(),
        ),
      );
      await tester.pump();
      if (lastTimesOut) {
        await tester.pump(const Duration(seconds: 29));
        var completed = false;
        result.then((_) => completed = true);
        await tester.pump();
        expect(completed, isFalse);
        await tester.pump(const Duration(seconds: 1));
      }
      await expected;
      expect(sends, 1);
      if (lastTimesOut) await tester.pump(const Duration(seconds: 1));
    });

    for (final kind in ['weekly', 'monthly']) {
      testWidgets(
        '$kind retries at 400/800 ms and reports final failure timeout=$lastTimesOut',
        (tester) async {
          var sends = 0;
          final result = runWithTestAiClient(
            () => AiCommunication.period(_url, {
              'kind': kind,
            }, formatComment: _identity),
            () => MockClient((_) async {
              if (++sends == 3 && lastTimesOut) {
                await Future<void>.delayed(const Duration(seconds: 13));
              }
              throw http.ClientException('synthetic');
            }),
          );
          final expected = expectLater(
            result,
            completion(
              lastTimesOut
                  ? isA<AiCommunicationTimeout>()
                  : isA<AiCommunicationNetworkError>(),
            ),
          );
          await tester.pump();
          expect(sends, 1);
          await tester.pump(const Duration(milliseconds: 399));
          expect(sends, 1);
          await tester.pump(const Duration(milliseconds: 1));
          expect(sends, 2);
          await tester.pump(const Duration(milliseconds: 799));
          expect(sends, 2);
          await tester.pump(const Duration(milliseconds: 1));
          expect(sends, 3);
          if (lastTimesOut) {
            await tester.pump(const Duration(seconds: 11));
            var completed = false;
            result.then((_) => completed = true);
            await tester.pump();
            expect(completed, isFalse);
            await tester.pump(const Duration(seconds: 1));
          }
          await expected;
          expect(sends, 3);
          if (lastTimesOut) await tester.pump(const Duration(seconds: 1));
        },
      );
    }
  }
}
