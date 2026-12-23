import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:my_flutter_app_pro/services/purchase_service.dart';
import 'package:my_flutter_app_pro/main.dart';
import 'package:my_flutter_app_pro/main.dart' as entry show main;
import 'package:my_flutter_app_pro/screens/manual_input_view.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/l10n/strings.dart';
import 'package:my_flutter_app_pro/services/legacy_data_boundary.dart';
import 'package:my_flutter_app_pro/services/ai_comment_exporter.dart';
import 'package:flutter/services.dart';
import 'dart:isolate';
import 'package:my_flutter_app_pro/screens/navigation_screen.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/favorite_words_screen.dart';
import 'package:my_flutter_app_pro/screens/period_selection_screen.dart';
import 'package:my_flutter_app_pro/screens/quotes_screen.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/screens/tips_screen.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:my_flutter_app_pro/screens/settings_screen.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/app_theme_controller.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/services/managed_product_platform.dart';
import 'package:my_flutter_app_pro/services/notification_service.dart';
import 'package:my_flutter_app_pro/widgets/paywall_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ai_consent_fixture.dart';
import 'support/reflection_test_support.dart';

class _Marker implements AiHistoryMarkerStore {
  AiHistoryMarker? _value;
  Completer<void>? pauseNext;
  Completer<void>? readPaused;

  @override
  Future<AiHistoryMarker?> read() async {
    final value = _value;
    final pause = pauseNext;
    pauseNext = null;
    if (pause != null) {
      readPaused!.complete();
      await pause.future;
    }
    return value;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async => _value = marker;
}

Future<bool> _workerRejectsLegacy(String path) async {
  try {
    await LegacyDataBoundary.requireLegacy(directory: Directory(path));
    return false;
  } on FileSystemException {
    return true;
  }
}

void main() {
  testWidgets('normal main claims Documents first and fails closed', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const documentsChannel = MethodChannel('plugins.flutter.io/path_provider');
    var documentCalls = 0;
    final platformCalls = <String>[];
    messenger.setMockMethodCallHandler(documentsChannel, (call) async {
      expect(call.method, 'getApplicationDocumentsDirectory');
      documentCalls++;
      throw PlatformException(code: 'synthetic_documents_unavailable');
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call.method);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(documentsChannel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    await entry.main();
    await tester.pumpAndSettle();
    expect(documentCalls, 1);
    expect(platformCalls, contains('SystemChrome.setPreferredOrientations'));
    expect(find.byType(MyApp), findsNothing);
    expect(find.byType(NavigationScreen), findsNothing);
    expect(find.byType(MaterialApp), findsOneWidget);
  });

  test('an action before managed startup queues only the supported route', () async {
    SharedPreferences.setMockInitialValues({});
    final action = ReceivedAction().fromMap({
      'payload': {'route': '/history', 'tab': 'weekly', 'extra': 'synthetic'},
    });
    await NotificationService.onActionReceivedMethod(action);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), {'managed_notification_route_v1'});
    expect(jsonDecode(prefs.getString('managed_notification_route_v1')!),
        {'route': '/history', 'tab': 'weekly'});
  });

  test('managed reminder payloads retain their intended destinations', () async {
    final cases = <Map<String, Object>>[
      {
        'payload': NotificationService.morningReminderPayload,
        'expected': {'route': '/nav', 'tab': 'input'},
      },
      {
        'payload': NotificationService.eveningReminderPayload,
        'expected': {'route': '/nav', 'tab': 'tips'},
      },
      {
        'payload': {'route': '/history', 'tab': 'weekly'},
        'expected': {'route': '/history', 'tab': 'weekly'},
      },
      {
        'payload': {'route': '/history', 'tab': 'monthly'},
        'expected': {'route': '/history', 'tab': 'monthly'},
      },
      {
        'payload': {'route': '/unknown'},
        'expected': {'route': '/'},
      },
    ];

    for (final entry in cases) {
      SharedPreferences.setMockInitialValues({});
      final action = ReceivedAction().fromMap({
        'payload': entry['payload'],
      });

      await NotificationService.onActionReceivedMethod(action);

      final prefs = await SharedPreferences.getInstance();
      expect(
        jsonDecode(prefs.getString('managed_notification_route_v1')!),
        entry['expected'],
      );
    }
  });

  for (final scenario in ['ordinary', 'migration', 'generation']) {
  final existingDaily = scenario == 'migration';
  final generation = scenario == 'generation';
  testWidgets(
    generation ? 'managed product navigation generates and saves with explicit consent'
        : existingDaily ? 'managed product migrates an existing user before platform startup'
        : 'managed product connects first input, draft, routes, settings and fake purchases',
    (tester) async {
    final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
    final area = reflectionTestDirectory();
    final day = DateTime.now();
    var clock = generation ? DateTime(2024, 12, 31) : day;
    final markers = _Marker();
    final csvDate = day.toIso8601String().substring(0, 10).replaceAll('-', '/');
    const saved = 'synthetic saved AI';
    const oldBackupOnly = 'synthetic previous backup only';
    if (!generation) File('${area.path}/${AiHistoryStore.mainFile}').writeAsStringSync(
      'date,type,comment\n$csvDate,daily,$saved\n',
    );
    final backup = File('${area.path}/${AiHistoryStore.backupFile}');
    if (!generation) backup.writeAsStringSync(
      'date,type,comment\n$csvDate,daily,$saved\n2024/01/01,daily,$oldBackupOnly\n',
    );
    final backupBefore = generation ? null : backup.readAsBytesSync();
    final originalFavorites = File('${area.path}/favorite_words.csv');
    if (!generation) originalFavorites.writeAsStringSync(
      'createdAt,date,text\n2024-04-01T12:00:00,2024/04/01,legacy retained phrase\n',
    );
    final favoritesBefore = generation ? null : originalFavorites.readAsBytesSync();
    final legacyDaily = [
      CsvLoader.header,
      [csvDate, ...List.filled(13, ''), 'Synthetic gratitude', '', '', 'Synthetic original memo'],
    ];
    final legacyBytes = ManagedAppData.encodeDaily(legacyDaily);
    final dailyFile = File('${area.path}/${DailyAiDeletionService.dailyFile}');
    final dailyBackup = File('${area.path}/${DailyAiDeletionService.dailyBackup}');
    if (existingDaily) {
      dailyFile.writeAsBytesSync(legacyBytes);
      dailyBackup.writeAsBytesSync(legacyBytes);
    }
    final shares = <List<int>>[];
    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add(call.arguments['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final draftKey = 'daily_draft_${day.toIso8601String().substring(0, 10)}';
    SharedPreferences.setMockInitialValues({
      draftKey: jsonEncode({'memo': 'synthetic persistent draft'}),
      'display_name': 'Synthetic address',
      'morning_hour': 8,
      'proai_dark_mode_enabled_v1': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final calls = <String>[];
    final hasPro = ValueNotifier(existingDaily || generation);
    addTearDown(hasPro.dispose);
    final navigator = GlobalKey<NavigatorState>();
    final platform = ManagedProductPlatform(
      preferences: () async => prefs,
      appVersion: () async {
        if (existingDaily) throw StateError('synthetic version unavailable');
        return 'v9.8.7 (654)';
      },
      theme: AppThemeController(preferences: () async => prefs),
      purchases: ProductPurchases(
        hasPro: hasPro,
        isPro: () => hasPro.value,
        initialize: () async => calls.add('purchase-init'),
        products: (ids) async {
          expect(ids, {PurchaseIds.monthly, PurchaseIds.yearly});
          calls.add('products');
          return ProductDetailsResponse(
            productDetails: [
              ProductDetails(
                id: PurchaseIds.monthly, title: 'Synthetic',
                description: 'Synthetic', price: '¥500', rawPrice: 500,
                currencyCode: 'JPY',
              ),
            ],
            notFoundIDs: [PurchaseIds.yearly],
          );
        },
        buy: (product) async {
          calls.add('buy:${product.id}');
        },
        restore: (_) async {
          calls.add('restore');
          hasPro.value = true;
        },
        openManage: () async => calls.add('manage'),
      ),
      initializeNotifications: (key) async {
        expect(key, same(navigator));
        calls.add('notification-init');
      },
      consumeNotifications: (initial) async {
        calls.add(initial ? 'cold-route' : 'resume-route');
        if (initial) navigator.currentState!.pushNamed('/nav');
      },
      scheduleNotifications: (_, initial) async => calls.add('schedule:$initial'),
      requestNotificationPermission: () async { calls.add("permission"); return true; },
      pickDaily: () async => null,
      shareDaily: (_) async => calls.add('export'),
      shareAi: (bytes) async { shares.add(bytes); },
      openLink: (uri) async {
        calls.add('link:$uri');
        return true;
      },
    );
    final theme = platform.theme;
    addTearDown(theme.dispose);
    await tester.binding.setSurfaceSize(const Size(900, 1700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    late ManagedStartupResult startup;
    var outbound = 0;
    final sentKinds = <String>[];
    var successfulReplies = 0;
    var failWeekly = true;
    final locale = tester.binding.platformDispatcher;
    locale.localeTestValue = const Locale('en');
    addTearDown(locale.clearLocaleTestValue);
    await http.runWithClient(() async {
      await tester.runAsync(() async {
        final app = await buildManagedProductApp(
          navigatorKey: navigator,
          injectedPlatform: platform,
          start: () async {
            calls.add('managed-start');
            startup = await ManagedAppData.testProductionStartup(
              directory: area, markers: markers,
              consentStore: TestAiConsentStore(), now: () => clock,
              verifiedFreshInstallation: generation,
              generationPro: generation ? () => hasPro.value : null,
              localName: () async => prefs.getString('display_name'),
              generationClient: generation ? () => MockClient((request) async {
                final payload = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
                expect(payload.keys, isNot(contains('name')));
                expect(payload['prompt'], isNot(contains('Synthetic address')));
                expect(payload['prompt'], contains('Synthetic input'));
                final kind = payload['kind'] as String;
                sentKinds.add(kind);
                if (kind == 'weekly' && failWeekly) {
                  failWeekly = false;
                  return http.Response('synthetic upstream failure', 504);
                }
                successfulReplies++;
                return http.Response(jsonEncode({
                  'comment': 'Synthetic ${kind} result $successfulReplies.',
                }), 200);
              }) : null,
            );
            return startup;
          },
        );
        await tester.pumpWidget(app);
        await tester.pump();
      });
      await pumpUntilVisible(tester, find.byType(NavigationScreen));
      expect(calls.take(5), [
        'managed-start', 'purchase-init', 'notification-init', 'cold-route', 'schedule:true',
      ]);
      expect(theme.isDark, isTrue);
      expect(
        find.text('v9.8.7 (654)', skipOffstage: false),
        existingDaily ? findsNothing : findsOneWidget,
      );
      if (!generation) expect(originalFavorites.readAsBytesSync(), favoritesBefore);
      expect(prefs.getString('display_name'), 'Synthetic address');
      expect(prefs.getInt('morning_hour'), 8);
      expect(hasPro.value, existingDaily || generation);
      expect(startup.dailyState,
          existingDaily ? ManagedDailyFileState.records : ManagedDailyFileState.missing);
      expect(startup.data!.consent!.issueToken(), isNull);

      if (generation) {
        expect(startup.origin, ManagedInstallationOrigin.verifiedFresh);
        final data = startup.data!;
        final t = AppLocalizations.of(tester.element(find.byType(NavigationScreen)));
        final nav = find.text(t.navAiPartnerButton);
        Finder generateButton(String label) => find.descendant(
          of: find.byWidgetPredicate((widget) =>
            widget is FilledButton && widget.onPressed != null),
          matching: find.text(label),
        );
        Future<void> waitForMatches(Finder target, int count) async {
          await tester.runAsync(() async {
            final deadline = Stopwatch()..start();
            while (target.evaluate().length < count &&
                deadline.elapsed < const Duration(seconds: 5)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              await tester.pump();
            }
          });
          expect(target, findsWidgets);
          expect(target.evaluate().length, greaterThanOrEqualTo(count));
        }
        Future<void> tap(Finder target) async {
          await pumpUntilVisible(tester, target);
          await tester.ensureVisible(target);
          await tester.runAsync(() => tester.tap(target));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }

        clock = DateTime(2025, 2, 3, 11);
        await tester.runAsync(() async {
          final rows = <List<String>>[CsvLoader.header];
          for (final day in ['2025/02/02', '2025/02/03']) {
            rows.add([day, '65', ...List.filled(15, ''), 'Synthetic input']);
            expect((await data.daily.saveDaily(
              (_) => ManagedAppData.encodeDaily(rows),
              createIfMissing: true, nativeInputDate: day,
            )).committed, isTrue);
          }
        });

        await tap(nav);
        await pumpUntilVisible(tester, find.byType(AIPartnerScreen));
        expect(find.byType(AlertDialog), findsNothing);
        expect(sentKinds, isEmpty);
        final dailyAction = generateButton(t.aiGenerateDaily);
        await tap(dailyAction);
        await tap(find.text(t.aiPrivacyPolicy));
        expect(calls, contains('link:https://www.happiness-h3.com/privacy-policy'));
        await tap(find.text(t.aiConsentDecline));
        expect(data.consent!.issueToken(), isNull);
        await tap(dailyAction);
        await pumpUntilVisible(tester, find.text(t.aiConsentTitle));
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
        expect(sentKinds, isEmpty);
        await tap(dailyAction);
        await tap(find.text(t.aiConsentAgree));
        await pumpUntilVisible(tester, find.textContaining('Synthetic daily result 1.'));
        expect(sentKinds, ['daily']);
        expect(find.text(t.aiGenerateDaily), findsNothing);

        final dailyBeforeFailure = dailyFile.readAsBytesSync();
        await tap(generateButton(t.aiGenerateWeekly));
        await pumpUntilVisible(tester, find.text(t.aiResultTimeout));
        expect(sentKinds, ['daily', 'weekly']);
        expect(dailyFile.readAsBytesSync(), dailyBeforeFailure);
        expect((await tester.runAsync(data.reader.read))!.savedComment('2025/02/02', 'weekly'), isNull);
        await tap(generateButton(t.aiGenerateWeekly));
        await waitForMatches(find.textContaining('Synthetic weekly result 2.'), 1);
        clock = DateTime(2025, 3, 1, 11);
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        await tap(nav);
        await tap(generateButton(t.aiGenerateMonthly));
        await waitForMatches(find.textContaining('Synthetic monthly result 3.'), 1);

        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          navigator.currentState!.pushNamed('/history');
          await tester.pump();
        });
        final history = find.byType(AiCommentHistoryScreen);
        await pumpUntilVisible(tester, history);
        final messenger = ScaffoldMessenger.of(tester.element(history));
        messenger.clearSnackBars();
        await tester.pumpAndSettle();
        final strings = S.of(tester.element(history));
        final backfill = find.descendant(
          of: find.byWidgetPredicate((widget) =>
            widget is ElevatedButton && widget.onPressed != null),
          matching: find.text(strings.backfill),
        );
        expect((await tester.runAsync(() => data.planBackfill('daily')))!.dates,
          [DateTime(2025, 2, 2)]);
        await pumpUntilVisible(tester, find.text('2025/02/03'));
        await tester.runAsync(() => tester.tap(backfill));
        await pumpUntilVisible(tester, find.text(strings.backfillTitleDaily));
        await tap(find.text(strings.run));
        await pumpUntilVisible(tester, find.textContaining('Synthetic daily result 4.'));
        expect(sentKinds, ['daily', 'weekly', 'weekly', 'monthly', 'daily']);
        await pumpUntilVisible(tester,
          find.text('${strings.tabDaily}${strings.backfillDoneSuffix(1)}'));
        ScaffoldMessenger.of(tester.element(history)).removeCurrentSnackBar();
        await tap(backfill);
        await pumpUntilVisible(tester, find.text(t.aiNoBackfillCandidates));
        expect(find.byType(AlertDialog), findsNothing);
        expect(sentKinds, hasLength(5));
        final view = (await tester.runAsync(data.reader.read))!;
        expect(view.savedComment('2025/02/03', 'daily'), contains('Synthetic address'));
        expect(view.savedComment('2025/02/02', 'weekly'), contains('Synthetic weekly'));
        expect(view.savedComment('2025/02/28', 'monthly'), contains('Synthetic monthly'));
        expect(view.savedComment('2025/02/02', 'daily'), contains('Synthetic daily result 4'));

        clock = day;
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        await tap(find.text(t.navDailyInput));
        final manual = find.byType(ManualInputView);
        await pumpUntilVisible(tester, manual);
        final memo = find.byWidgetPredicate((widget) =>
          widget is TextField && widget.decoration?.hintText == t.memoPlaceholder,
        );
        await tester.ensureVisible(memo);
        await tester.enterText(memo, 'Synthetic input from the daily screen');
        await tap(find.text(t.confirmTitle));
        await tap(find.text(t.ok));
        await tap(find.text(t.save));
        await pumpUntilVisible(tester, find.byType(OneDayView));
        await waitForMatches(find.textContaining('Synthetic daily result 5.'), 1);
        expect((await tester.runAsync(data.reader.read))!.savedComment(csvDate, 'daily'),
          contains('Synthetic daily result 5.'));
        expect((await tester.runAsync(data.loadDaily))!.last.last, 'Synthetic input from the daily screen');
        final dailyBeforeDeletion = dailyFile.readAsBytesSync();
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        await tap(find.text(t.navSettingsButton));
        final settings = find.byType(SettingsScreen);
        await pumpUntilVisible(tester, settings);
        final settingsMessenger = ScaffoldMessenger.of(tester.element(settings));
        settingsMessenger.clearSnackBars();
        await tester.pumpAndSettle();
        final settingsList = find.descendant(
          of: find.byType(SettingsScreen), matching: find.byType(Scrollable),
        ).first;
        await tester.scrollUntilVisible(find.text(t.aiPrivacyTitle), 300, scrollable: settingsList);
        await tap(find.text(t.aiPrivacyTitle));
        await tap(find.text(t.aiPrivacyPolicy));
        expect(calls.where((call) => call == 'link:https://www.happiness-h3.com/privacy-policy'), hasLength(2));
        await tap(find.text(t.aiStop));
        await tap(find.text(t.aiStopConfirm));
        await pumpUntilVisible(tester, find.text(t.aiStopDone));
        expect(data.consent!.issueToken(), isNull);
        expect(hasPro.value, isTrue);
        expect((await tester.runAsync(data.reader.read))!.rows, hasLength(5));
        settingsMessenger.removeCurrentSnackBar();
        await tap(find.text(t.aiBulkDeleteTitle));
        final checkboxes = find.byType(CheckboxListTile);
        await waitForMatches(checkboxes, 3);
        expect(tester.widgetList<CheckboxListTile>(checkboxes).every((tile) => tile.value == false), isTrue);
        for (var i = 0; i < 3; i++) {
          await tap(checkboxes.at(i));
        }
        await tap(find.text(t.aiDeleteCommentAction));
        await pumpUntilVisible(tester, find.text(t.aiBulkDeleteConfirmAll));
        await tap(find.text(t.aiBulkDeleteContinue));
        await pumpUntilVisible(tester, find.text(t.aiBulkDeleteFinalTitle));
        expect((await tester.runAsync(data.reader.read))!.rows, hasLength(5));
        await tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text(t.aiDeleteCommentAction),
        ));
        await pumpUntilVisible(tester, find.text(t.aiBulkDeleteDone(5)));
        final deleted = (await tester.runAsync(data.reader.read))!;
        expect(deleted.rows, isEmpty);
        expect(deleted.classifyKey('2025/02/03', 'daily'), AiHistoryKeyStatus.deleted);
        expect(deleted.classifyKey('2025/02/02', 'weekly'), AiHistoryKeyStatus.deleted);
        expect(deleted.classifyKey('2025/02/28', 'monthly'), AiHistoryKeyStatus.deleted);
        expect(dailyFile.readAsBytesSync(), dailyBeforeDeletion);
        expect(hasPro.value, isTrue);
        expect(sentKinds, hasLength(6));
        expect(documents, isEmpty);
        expect(outbound, 0);
        return;
      }

      if (existingDaily) {
        expect(startup.origin, ManagedInstallationOrigin.existing);
        expect(startup.readiness, ManagedStartupReadiness.ready);
        final view = (await tester.runAsync(startup.data!.reader.read))!;
        expect(view.savedComment(csvDate, 'daily'), saved);
        expect(view.savedComment('2024/01/01', 'daily'), isNull);
        expect(dailyFile.readAsBytesSync(), legacyBytes);
        expect(dailyBackup.readAsBytesSync(), legacyBytes);
        expect(backup.readAsBytesSync(), backupBefore);
        expect(documents, isEmpty);
        expect(outbound, 0);
        return;
      }

      await tester.runAsync(() async {
        navigator.currentState!.pushNamed('/managed-input');
        await tester.pumpAndSettle();
      });
      final manual = find.byType(ManualInputView);
      await pumpUntilVisible(tester, manual);
      final inputLabels = AppLocalizations.of(tester.element(manual));
      expect(find.text(inputLabels.selectDateLabel), findsOneWidget);
      expect(find.text(inputLabels.noDataPleaseInput), findsNothing);
      expect(find.byType(TextField), findsWidgets);
      final dynamic state = tester.state(manual);
      expect(state.memoController.text, 'synthetic persistent draft');
      await tester.runAsync(() async { await state.saveEntry(); });
      await pumpUntilVisible(tester, find.byType(OneDayView));
      final graph = tester.widget<OneDayView>(find.byType(OneDayView));
      expect(graph.aiHistoryReader, same(startup.data!.reader));
      expect(graph.savedAiDailyComments, isNull);
      final rows = (await tester.runAsync(startup.data!.loadDaily))!;
      expect(rows, hasLength(2));
      expect(rows.last, hasLength(18));
      expect(rows.last.last, 'synthetic persistent draft');
      expect(prefs.containsKey(draftKey), isFalse);

      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      final nav = find.byType(NavigationScreen);
      final t = AppLocalizations.of(tester.element(nav));
      await tester.runAsync(() => CsvLoader.appendFavoriteWord(
        date: day, text: 'synthetic favorite', directory: area,
      ));
      for (final (label, type) in [
        (t.navPeriodGraphs, PeriodSelectionScreen),
        (t.reflectionSearchTitle, ReflectionSearchScreen),
        (t.navHints, TipsScreen),
        (t.navQuotes, QuotesScreen),
        (t.navFavoriteWords, FavoriteWordsScreen),
      ]) {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.runAsync(() async {
          await tester.tap(button);
          await tester.pump();
        });
        final page = find.byType(type);
        await pumpUntilVisible(tester, page);
        expect(ManagedAppScope.of(tester.element(page)), same(startup.data));
        if (type == PeriodSelectionScreen) {
          expect(tester.widget<PeriodSelectionScreen>(page).csvData.last.last,
              'synthetic persistent draft');
        } else if (type == ReflectionSearchScreen) {
          expect(tester.widget<ReflectionSearchScreen>(page).repository!.includeAi, isTrue);
          await tester.enterText(find.byType(TextField), 'synthetic persistent draft');
          await tester.pump();
          final graphLink = find.text(t.reflectionSearchOpenDayGraph);
          await pumpUntilVisible(tester, graphLink);
          await tester.runAsync(() => tester.tap(graphLink));
          await pumpUntilVisible(tester, find.byType(OneDayView));
          final searchGraph = tester.widget<OneDayView>(find.byType(OneDayView));
          expect(searchGraph.aiHistoryReader, same(startup.data!.reader));
          expect(searchGraph.savedAiDailyComments, isEmpty);
          navigator.currentState!.pop();
          await tester.pumpAndSettle();
        } else if (type == FavoriteWordsScreen) {
          await pumpUntilVisible(tester, find.textContaining('synthetic favorite'));
          await pumpUntilVisible(tester, find.textContaining('legacy retained phrase'));
        }
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
      }


      await tester.runAsync(() async {
        navigator.currentState!.pushNamed('/history');
        await tester.pump();
      });
      await pumpUntilVisible(tester, find.text(saved));
      expect(find.text(oldBackupOnly), findsNothing);
      final historyContext = tester.element(find.byType(AiCommentHistoryScreen));
      expect(await tester.runAsync(() => startup.data!.writer.prepareReplacement(csvDate, 'daily')), isNull);
      expect(ManagedAppScope.of(historyContext), same(startup.data));
      final copy = find.byTooltip('Copy AI comment');
      await tester.ensureVisible(copy);
      await tester.pump();
      await tester.runAsync(() => tester.tap(copy));
      await tester.runAsync(() async {
        for (var i = 0; i < 200 && copied.isEmpty; ++i) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(copied, [saved]);
      await tester.runAsync(() => AiCommentExporter.exportCsv(historyContext));
      expect(shares, hasLength(1));
      final exportText = String.fromCharCodes([
        for (var i = 2; i < shares.single.length; i += 2)
          shares.single[i] | (shares.single[i + 1] << 8),
      ]);
      expect(exportText, contains(saved));
      expect(exportText, isNot(contains(oldBackupOnly)));
      final resumeExport = Completer<void>();
      final readPaused = Completer<void>();
      markers.pauseNext = resumeExport;
      markers.readPaused = readPaused;
      late Future<void> staleExport;
      await tester.runAsync(() async {
        staleExport = AiCommentExporter.exportCsv(historyContext);
        await readPaused.future.timeout(const Duration(seconds: 5));
      });
      final delete = find.byTooltip('Delete');
      await tester.ensureVisible(delete);
      await tester.pump();
      await tester.runAsync(() => tester.tap(delete));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.widgetWithText(TextButton, 'Delete')));
      await pumpUntilVisible(tester, find.text('AI comment deleted.'));
      expect(find.text(saved), findsNothing);
      expect(copy, findsNothing);
      await tester.runAsync(() async {
        resumeExport.complete();
        await staleExport;
        await AiCommentExporter.exportCsv(historyContext);
      });
      expect(shares, hasLength(1));
      expect(backup.readAsBytesSync(), backupBefore);
      expect(startup.data!.consent!.issueToken(), isNull);
      final afterDelete = await tester.runAsync(startup.data!.reader.read);
      expect(afterDelete!.classifyKey(csvDate, 'daily'), AiHistoryKeyStatus.deleted);
      ScaffoldMessenger.of(historyContext).clearSnackBars();
      navigator.currentState!.pop();
      await tester.pumpAndSettle();

      // The same input route must update a record even when the AI state is damaged.
      File('${area.path}/${AiHistoryStore.stateFile}').writeAsStringSync('synthetic damaged AI state');
      await tester.runAsync(() async {
        navigator.currentState!.pushNamed('/managed-input');
        await tester.pumpAndSettle();
      });
      await pumpUntilVisible(tester, manual);
      final dynamic editing = tester.state(manual);
      editing.memoController.text = 'synthetic updated daily';
      late Future<void> update;
      await tester.runAsync(() async { update = editing.saveEntry() as Future<void>; });
      final overwrite = find.widgetWithText(TextButton, t.overwrite);
      await pumpUntilVisible(tester, overwrite);
      await tester.runAsync(() async {
        await tester.tap(overwrite);
        await update;
      });
      await pumpUntilVisible(tester, find.byType(OneDayView));
      final updated = (await tester.runAsync(startup.data!.loadDaily))!;
      expect(updated, hasLength(2));
      expect(updated.last.first, rows.last.first);
      expect(updated.last.last, 'synthetic updated daily');

      await tester.runAsync(() async {
        navigator.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const SettingsScreen(),
        ));
        await tester.pumpAndSettle();
      });
      final section = find.text('Name to call you');
      await tester.ensureVisible(section);
      await tester.tap(section);
      await tester.pumpAndSettle();
      await pumpUntilVisible(tester, find.text('Synthetic address'));

      final notifications = find.text('Notifications');
      await tester.ensureVisible(notifications);
      await tester.tap(notifications);
      await tester.pumpAndSettle();
      final reschedule = find.widgetWithIcon(OutlinedButton, Icons.refresh);
      await tester.ensureVisible(reschedule);
      final saveNotification = find.descendant(
        of: find.ancestor(of: notifications, matching: find.byType(ExpansionTile)),
        matching: find.widgetWithText(ElevatedButton, 'Save'),
      );
      await tester.ensureVisible(saveNotification);
      await tester.pump();
      await tester.runAsync(() => tester.tap(saveNotification));
      await pumpUntilVisible(tester, find.text('Saved and rescheduled notifications.'));
      expect(calls, containsAllInOrder(['permission', 'schedule:false']));
      expect(prefs.getInt('morning_hour'), 8);
      ScaffoldMessenger.of(tester.element(find.byType(SettingsScreen))).clearSnackBars();
      await tester.pumpAndSettle();
      await tester.ensureVisible(reschedule);
      await tester.runAsync(() => tester.tap(reschedule));
      await pumpUntilVisible(tester, find.text('Notifications rescheduled (language updated)'));
      expect(calls.where((call) => call == 'schedule:true'), hasLength(2));

      final export = find.text('Export daily records (CSV)');
      await tester.scrollUntilVisible(export, 400, scrollable: find.byType(Scrollable).first);
      await tester.runAsync(() async {
        await tester.tap(export);
        await tester.pump();
      });
      await tester.runAsync(() async {
        for (var i = 0; i < 200 && !calls.contains('export'); ++i) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(calls, contains('export'));

      await tester.runAsync(() async {
        navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const PaywallSheet()));
        await tester.pumpAndSettle();
      });
      await pumpUntilVisible(tester, find.text('Restore purchases'));
      await tester.tap(find.textContaining('¥500').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore purchases'));
      await tester.pumpAndSettle();
      expect(hasPro.value, isTrue);
      expect(calls, contains('buy:${PurchaseIds.monthly}'));
      expect(calls, contains('restore'));
      expect(startup.data!.consent!.issueToken(), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, contains('resume-route'));
      navigator.currentState!.popUntil((route) => route.isFirst);
      await tester.pumpAndSettle();
      final light = find.byTooltip('Switch to light mode');
      await pumpUntilVisible(tester, light);
      await tester.runAsync(() => tester.tap(light));
      await pumpUntilVisible(tester, find.byTooltip('Switch to dark mode'));
      expect(prefs.getBool(AppThemeController.preferenceKey), isFalse);

      expect(documents, isEmpty);
      expect(outbound, 0);
    }, () => MockClient((_) async {
      outbound++;
      throw StateError('Unexpected HTTP');
    }));
  });

  }

  testWidgets('a failed managed startup never builds the legacy home', (tester) async {
    final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
    final widget = await buildManagedProductApp(
      navigatorKey: GlobalKey<NavigatorState>(),
      start: () async => const ManagedStartupResult(readiness: ManagedStartupReadiness.dailyUnavailable),
      injectedPlatform: ManagedProductPlatform(
        preferences: () async => throw StateError('Unexpected preferences'),
        theme: AppThemeController(preferences: () async => throw StateError('Unexpected theme preferences')),
        purchases: ProductPurchases(
          hasPro: ValueNotifier(false),
          isPro: () => false,
          initialize: () async => throw StateError('Unexpected purchases'),
          products: (_) async => throw StateError('Unexpected products'),
          buy: (_) async => throw StateError('Unexpected buy'),
          restore: (_) async => throw StateError('Unexpected restore'),
          openManage: () async => throw StateError('Unexpected manage'),
        ),
        initializeNotifications: (_) async => throw StateError('Unexpected notifications'),
        consumeNotifications: (_) async => throw StateError('Unexpected route'),
        scheduleNotifications: (_, _) async => throw StateError('Unexpected schedule'),
        requestNotificationPermission: () async => throw StateError('Unexpected permission'),
        pickDaily: () async => throw StateError('Unexpected picker'),
        shareDaily: (_) async => throw StateError('Unexpected sharing'),
        shareAi: (_) async => throw StateError('Unexpected AI sharing'),
        openLink: (_) async => throw StateError('Unexpected link'),
      ),
    );
    await tester.pumpWidget(widget);
    expect(find.byType(NavigationScreen), findsNothing);
    expect(documents, isEmpty);
  });

  test('claim refuses retained legacy handles and worker access before metadata is created', () async {
    final area = reflectionTestDirectory();
    final canonical = area.resolveSymbolicLinksSync();
    final name = AiHistoryStore.mainFile;
    File('$canonical/$name').writeAsStringSync('date,type,comment\n');
    SharedPreferences.setMockInitialValues({});
    final handle = await LegacyDataBoundary.aiFile(Directory(canonical), name);
    expect(await handle.readAsString(), 'date,type,comment\n');
    LegacyDataBoundary.claimCanonicalArea(canonical);
    await expectLater(handle.readAsBytes(), throwsA(isA<FileSystemException>()));
    await expectLater(handle.writeAsString('overwrite'), throwsA(isA<FileSystemException>()));
    final workerRefused = await Isolate.run(() => _workerRejectsLegacy(canonical));
    expect(workerRefused, isTrue);
    expect(File('$canonical/$name').readAsStringSync(), 'date,type,comment\n');
    expect(File('$canonical/${AiHistoryStore.stateFile}').existsSync(), isFalse);
  });

}
