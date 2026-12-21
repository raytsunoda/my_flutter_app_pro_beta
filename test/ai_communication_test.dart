import 'support/ai_consent_fixture.dart';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';

const _url = 'https://synthetic.invalid/comment';
const _sampleRequestId = '00000000-0000-4000-8000-000000000000';
final _uuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
String _identity(String text) => text;

void main() {
  for (final kind in ['daily', 'weekly', 'monthly']) {
    for (final language in ['ja', 'en']) {
      for (final delta in [-1, 0, 1]) {
        test('schema 2 $kind $language: UTF-8 limit offset $delta', () async {
          const limit = 112 * 1024;
          final seed =
              List.filled(
                1000,
                language == 'ja' ? '記録😀"\\\n' : 'Note "quoted"\\\n',
              ).join();
          final payload = <String, Object>{
            'requestSchemaVersion': 2,
            'requestId': _sampleRequestId,
            'kind': kind,
            'languageCode': language,
            'prompt': seed,
            if (kind == 'daily') 'aiPolicyVersion': 2,
          };
          final padding =
              limit + delta - utf8.encode(jsonEncode(payload)).length;
          payload['prompt'] = seed + List.filled(padding, 'x').join();
          final send =
              kind == 'daily' ? AiCommunication.daily : AiCommunication.period;
          var calls = 0;
          final result = await runWithTestAiClient(
            () => send(
              _url,
              {
                ...payload,
                'requestSchemaVersion': 'ignored',
                'name': 'local only',
                'callName': 'local only',
                'unexpected': true,
              },
              formatComment: _identity,
              useSchemaV2: true,
            ),
            () => MockClient((request) async {
              calls++;
              expect(request.bodyBytes.length, limit + delta);
              final json = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
              final requestId = json['requestId'];
              expect(requestId, matches(_uuidV4));
              expect(requestId, isNot(_sampleRequestId));
              expect(json, {...payload, 'requestId': requestId});
              expect(json['requestSchemaVersion'], isA<int>());
              return http.Response('{"comment":"fixture"}', 200);
            }),
          );
          expect(calls, delta > 0 ? 0 : 1);
          expect(
            result.runtimeType,
            delta > 0 ? AiCommunicationRequestTooLarge : AiCommunicationSuccess,
          );
        });
      }
    }
  }

  test('separate operations on the same payload get distinct IDs', () async {
    final ids = <String>[];
    const body = {'kind': 'daily', 'languageCode': 'ja', 'prompt': 'Synthetic'};
    await runWithTestAiClient(() async {
      for (final expected in [AiCommunicationHttpError, AiCommunicationSuccess]) {
        final result = await AiCommunication.daily(
          _url,
          body,
          formatComment: _identity,
          useSchemaV2: true,
        );
        expect(result.runtimeType, expected);
      }
    }, () => MockClient((request) async {
      final json = jsonDecode(request.body) as Map;
      expect(json['requestId'], matches(_uuidV4));
      ids.add(json['requestId'] as String);
      return ids.length == 1
          ? http.Response('', 503)
          : http.Response('{"comment":"fixture"}', 200);
    }));
    expect(ids, hasLength(2));
    expect(ids.toSet(), hasLength(2));
  });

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
    (500, '{"error":"openai_failed","status":429}'),
    (503, '{"error":"ai_temporarily_unavailable"}'),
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
        }, formatComment: _identity, useSchemaV2: true),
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
      testWidgets('$kind single POST, timeout=$lastTimesOut', (tester) async {
        var sends = 0;
        final result = runWithTestAiClient(
          () => AiCommunication.period(
            _url,
            {'kind': kind},
            formatComment: _identity,
            retryOnException: false,
            useSchemaV2: true,
          ),
          () => MockClient((_) async {
            sends++;
            if (lastTimesOut) {
              await Future<void>.delayed(const Duration(seconds: 13));
            }
            throw http.ClientException('synthetic');
          }),
        );
        var completed = false;
        result.then((_) => completed = true);
        await tester.pump();
        if (lastTimesOut) {
          await tester.pump(const Duration(seconds: 11));
          expect(completed, isFalse);
          await tester.pump(const Duration(seconds: 1));
        }
        expect(completed, isTrue);
        expect(
          await result,
          lastTimesOut
              ? isA<AiCommunicationTimeout>()
              : isA<AiCommunicationNetworkError>(),
        );
        await tester.pump(const Duration(seconds: 2));
        expect(sends, 1);
      });

      testWidgets(
        '$kind retries at 400/800 ms and reports final failure timeout=$lastTimesOut',
        (tester) async {
          var sends = 0;
          final bodies = <Object?>[];
          final result = runWithTestAiClient(
            () => AiCommunication.period(_url, {
              'kind': kind,
              'requestId': _sampleRequestId,
            }, formatComment: _identity),
            () => MockClient((request) async {
              bodies.add(jsonDecode(request.body));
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
          expect(bodies, List.filled(3, {'kind': kind}));
          if (lastTimesOut) await tester.pump(const Duration(seconds: 1));
        },
      );
    }
  }

  for (final kind in ['weekly', 'monthly']) {
    for (final offset in [-1, 0, 1]) {
      testWidgets('$kind successful reply at 12s + ${offset}ms', (
        tester,
      ) async {
        var posts = 0;
        var formats = 0;
        AiCommunicationResult? outcome;
        final result = runWithTestAiClient(
          () => AiCommunication.period(
            _url,
            {'kind': kind},
            useSchemaV2: true,
            retryOnException: false,
            formatComment: (comment) {
              formats++;
              return comment;
            },
          ),
          () => MockClient((_) async {
            posts++;
            await Future<void>.delayed(Duration(milliseconds: 12000 + offset));
            return http.Response('{"comment":"Synthetic reply"}', 200);
          }),
        );
        result.then((value) => outcome = value);
        await tester.pump(const Duration(milliseconds: 11998));
        expect(posts, 1);
        expect(outcome, isNull);
        await tester.pump(const Duration(milliseconds: 1));
        if (offset == -1) {
          expect(outcome, isA<AiCommunicationSuccess>());
        } else {
          expect(outcome, isNull);
        }
        await tester.pump(const Duration(milliseconds: 1));
        if (offset == 0) {
          // At an equal deadline the first delivered completion wins.
          expect(
            outcome,
            anyOf(isA<AiCommunicationSuccess>(), isA<AiCommunicationTimeout>()),
          );
        } else if (offset == 1) {
          expect(outcome, isA<AiCommunicationTimeout>());
        }
        final atDeadline = outcome;
        await tester.pump(const Duration(seconds: 2));
        expect(await result, same(atDeadline));
        expect(posts, 1);
        expect(formats, atDeadline is AiCommunicationSuccess ? 1 : 0);
      });
    }
  }
}
