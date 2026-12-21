import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/intl.dart';
import 'package:my_flutter_app_pro/main.dart' as app;
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/legacy_data_boundary.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_flutter_app_pro/services/purchase_service.dart';
import 'support/reflection_test_support.dart';

void main() {
  testWidgets('Production AI connection requires Pro and consent', (
    tester,
  ) async {
    final area = reflectionTestDirectory();
    final documentsCalls = mockDocumentsDirectory(tester, area);
    SharedPreferences.setMockInitialValues({});
    final messenger = tester.binding.defaultBinaryMessenger;
    const notifications = MethodChannel('awesome_notifications');
    messenger.setMockMethodCallHandler(notifications, (call) async {
      if (call.method == 'getInitialNotificationAction') return null;
      if (call.method == 'isNotificationAllowed') return false;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(notifications, null));
    const purchase = MethodChannel('plugins.flutter.io/in_app_purchase');
    messenger.setMockMethodCallHandler(purchase, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(purchase, null));

    var requests = 0;
    await http.runWithClient(
      () async {
        await tester.runAsync(app.main);
        await tester.pumpAndSettle();
        expect(find.byType(app.MyApp), findsOneWidget);
        final data =
            tester.widget<app.MyApp>(find.byType(app.MyApp)).managedData;
        await tester.runAsync(() async {
          final startup = await ManagedAppData.forProduction();
          expect(startup.origin, ManagedInstallationOrigin.undetermined);
          expect(startup.readiness, ManagedStartupReadiness.ready);
          expect(startup.dailyState, ManagedDailyFileState.missing);
          expect(startup.historyAfter?.status, AiHistoryStatus.managed);
          expect(startup.data, same(data));
          expect(data.productionGenerationPaused, isFalse);
          expect(data.verifiedGenerationConnected, isTrue);
          expect(await LegacyDataBoundary.managed(area), isTrue);
          final day = DateFormat('yyyy/MM/dd').format(data.now());
          final row = [day, ...List.filled(16, ''), 'Synthetic first entry'];
          expect(await data.loadDaily(), isEmpty);
          expect(
            (await data.daily.saveDaily(
              (_) => ManagedAppData.encodeDaily([CsvLoader.header, row]),
              createIfMissing: true,
              nativeInputDate: day,
            )).committed,
            isTrue,
          );
          expect((await data.loadDaily()).last, row);
          expect(
            await data.generationEligibility(day, 'daily'),
            AiGenerationEligibility.allowed,
          );


          final pro = PurchaseService.I.hasPro;
          final previousPro = pro.value;
          final consent = data.consent!;

          try {
            pro.value = true;

            await data.withGeneration(
              (service) => service.ensureDaily(data.now()),
            );
            expect(requests, 0);

            await consent.grant();

            await data.withGeneration(
              (service) => service.ensureDaily(data.now()),
            );
            expect(requests, 0);

            await consent.confirmUse(confirmed: true);
            expect(consent.issueToken(), isNotNull);

            pro.value = false;
            expect(
              await data.withGeneration(
                (service) => service.ensureDaily(data.now()),
              ),
              isNull,
            );
            expect(requests, 0);

            pro.value = true;
            final result = await data.withGeneration(
              (service) => service.ensureDaily(data.now()),
            );

            expect(result?.newlyCommitted, isTrue);
            expect(requests, 1);

            expect(
              (await data.reader.read()).savedComment(day, 'daily'),
              contains('synthetic reply'),
            );

            await data.withGeneration(
              (service) => service.ensureDaily(data.now()),
            );
            expect(requests, 1);
          } finally {
            pro.value = previousPro;
          }

        });
      },
      () => MockClient((request) async {
        requests++;
        expect(request.method, 'POST');
        expect(
          request.url.toString(),
          'https://www.happiness-h3.com/_functions/ai_comment',
        );
        final body = jsonDecode(request.body);
        expect(body['requestSchemaVersion'], 2);
        expect(body['kind'], 'daily');
        expect(body['aiPolicyVersion'], 2);
        expect(body['prompt'], contains('Synthetic first entry'));
        return http.Response(
          '{"comment":"A gentle synthetic reply."}',
          200,
        );
      }),
    );
    expect(requests, 1);
    expect(documentsCalls, hasLength(1));
  });
}
