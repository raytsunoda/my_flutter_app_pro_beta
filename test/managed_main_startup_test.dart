import 'dart:io';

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

import 'support/ai_consent_fixture.dart';
import 'support/reflection_test_support.dart';

void main() {
  testWidgets('E-7c empty Documents through main can save and reopen safely', (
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

          // A distinct canonical directory models a new owner. It is not an OS restart.
          final reopenedArea = reflectionTestDirectory();
          for (final file in area.listSync().whereType<File>()) {
            file.copySync('${reopenedArea.path}/${file.uri.pathSegments.last}');
          }
          final preferences = await SharedPreferences.getInstance();
          final reopened = await ManagedAppData.testProductionStartup(
            directory: reopenedArea,
            markers: PreferencesAiHistoryMarkerStore(preferences),
            consentStore: TestAiConsentStore(),
            now: data.now,
          );
          expect(reopened.historyBefore?.status, AiHistoryStatus.managed);
          expect(
            reopened.historyAfter?.generation,
            startup.historyAfter?.generation,
          );
          expect(reopened.data!.consent!.issueToken(), isNull);
          expect((await reopened.data!.loadDaily()).last, row);
          expect(
            await reopened.data!.generationEligibility(day, 'daily'),
            AiGenerationEligibility.allowed,
          );
        });
      },
      () => MockClient((_) async {
        requests++;
        throw StateError('Unexpected HTTP');
      }),
    );
    expect(requests, 0);
    expect(documentsCalls, hasLength(1));
  });
}
