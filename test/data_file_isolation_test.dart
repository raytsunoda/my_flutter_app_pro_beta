import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/settings_screen.dart';
// Test instrumentation for the existing SharedPreferences plugin.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/data_file_boundary.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:my_flutter_app_pro/main.dart';
import 'package:my_flutter_app_pro/screens/home_screen.dart';
import 'package:my_flutter_app_pro/screens/navigation_screen.dart';
import 'package:my_flutter_app_pro/screens/favorite_words_screen.dart';
import 'package:my_flutter_app_pro/services/legacy_data_boundary.dart';
import 'package:my_flutter_app_pro/utils/debug_tools.dart';
import 'package:my_flutter_app_pro/utils/fix_csv.dart';
import 'package:my_flutter_app_pro/widgets/paywall_sheet.dart';
import 'package:my_flutter_app_pro/widgets/theme_toggle_button.dart';
import 'package:my_flutter_app_pro/services/app_theme_controller.dart';
// Test instrumentation for the existing purchase plugin.
// ignore: depend_on_referenced_packages
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';

import 'package:flutter/services.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/services/ai_comment_exporter.dart';

import 'support/reflection_test_support.dart';

final class _PreferencesSpy extends InMemorySharedPreferencesStore {
  _PreferencesSpy()
    : super.withData({
        'flutter.display_name': 'Existing synthetic name',
        'flutter.migrationGuide_suppress': true,
      });
  int reads = 0;
  final writes = <(String, Object)>[];
  final removals = <String>[];

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) {
    reads++;
    return super.getAllWithParameters(parameters);
  }

  @override
  Future<bool> setValue(String type, String key, Object value) {
    writes.add((key, value));
    return super.setValue(type, key, value);
  }

  @override
  Future<bool> remove(String key) {
    removals.add(key);
    return super.remove(key);
  }
}

final class _RejectHttp extends HttpOverrides {
  int calls = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    calls++;
    throw StateError('Unexpected HTTP client');
  }
}

final class _PurchaseSpy extends InAppPurchasePlatform {
  final calls = <String>[];
  @override
  Future<ProductDetailsResponse> queryProductDetails(
    Set<String> identifiers,
  ) async {
    calls.add('query');
    return ProductDetailsResponse(
      productDetails: [],
      notFoundIDs: identifiers.toList(),
    );
  }

  @override
  Future<bool> isAvailable() async {
    calls.add('available');
    return true;
  }

  @override
  Stream<List<PurchaseDetails>> get purchaseStream {
    calls.add('stream');
    return const Stream.empty();
  }

  @override
  Future<bool> buyNonConsumable({required PurchaseParam purchaseParam}) async {
    calls.add('purchase');
    return false;
  }

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {
    calls.add('restore');
  }
}

final class _Markers implements AiHistoryMarkerStore {
  int reads = 0;
  AiHistoryMarker? marker;
  @override
  Future<AiHistoryMarker?> read() async {
    reads++;
    return marker;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async => this.marker = marker;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final managed in [true, false]) {
    testWidgets(
      'settings preference isolation managed=$managed',
      (tester) async {
        final dir = reflectionTestDirectory();
        final decoy = reflectionTestDirectory();
        final calls = mockDocumentsDirectory(tester, managed ? decoy : dir);
        final originalStore = SharedPreferencesStorePlatform.instance;
        final spy = _PreferencesSpy();
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = spy;
        addTearDown(() {
          SharedPreferences.resetStatic();
          SharedPreferencesStorePlatform.instance = originalStore;
        });
        await tester.binding.setSurfaceSize(const Size(850, 2400));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        File(
          '${dir.path}/${DailyAiDeletionService.dailyFile}',
        ).writeAsBytesSync(
          ManagedAppData.encodeDaily([
            CsvLoader.header,
            ['2024/02/01', ...List.filled(16, '1'), 'synthetic memo'],
          ]),
        );
        var picks = 0;
        ManagedAppData? managedData;
        await tester.runAsync(() async {
          final app = MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const SettingsScreen(),
          );
          if (managed) {
            final data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
              directory: dir,
              markers: _Markers(),
              generate: (_) async => throw StateError('unexpected generation'),
              now: () => DateTime(2024),
              isPro: () => true,
              pickCsv: () async {
                picks++;
                return null;
              },
              shareCsv: (_) async {},
            );
            managedData = data;
            expect(await data.start(), isTrue);
            await tester.pumpWidget(ManagedAppScope(data: data, child: app));
          } else {
            await tester.pumpWidget(app);
          }
        });
        final l10n =
            AppLocalizations.of(tester.element(find.byType(SettingsScreen)))!;
        final name = find.text(l10n.settingsCallNameTitle);
        await pumpUntilVisible(tester, find.text('Manage saved data'));
        await tester.tap(find.text('Manage saved data'));
        await pumpUntilVisible(tester, find.text('2024/02/01'));
        await tester.runAsync(() async {
          await managedData?.daily.inspectPendingDeletion();
        });
        if (managed) {
          expect(name, findsNothing);
          expect(find.byType(TextField), findsNothing);
          expect(find.text(l10n.settingsWeightsTitle), findsNothing);
          expect(find.text(l10n.settingsNotificationsTitle), findsNothing);
          final migration = find.text(l10n.settingsDataMigrationTitle);
          await tester.ensureVisible(migration);
          await tester.runAsync(() => tester.tap(migration));
          expect(picks, 1);
          expect(spy.reads, 0);
          expect(spy.writes, isEmpty);
          expect(spy.removals, isEmpty);
          expect(calls, isEmpty);
        } else {
          await pumpUntilVisible(tester, name);
          await tester.ensureVisible(name);
          await tester.tap(name);
          await tester.pumpAndSettle();
          expect(find.text('Existing synthetic name'), findsOneWidget);
          await tester.enterText(find.byType(TextField), 'New synthetic name');
          await tester.runAsync(() => tester.tap(find.text(l10n.commonSave)));
          expect(spy.reads, greaterThan(0));
          expect(spy.writes, [('flutter.display_name', 'New synthetic name')]);
        }
      },
      variant: const TargetPlatformVariant({TargetPlatform.linux}),
    );
  }

  testWidgets(
    'managed home and navigation block settings and purchase requests',
    (tester) async {
      final area = reflectionTestDirectory();
      final decoy = reflectionTestDirectory();
      final documents = mockDocumentsDirectory(tester, decoy);
      final prefs = _PreferencesSpy();
      final originalStore = SharedPreferencesStorePlatform.instance;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = prefs;
      addTearDown(() {
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = originalStore;
      });
      final purchases = _PurchaseSpy();
      InAppPurchasePlatform.instance = purchases;
      final navigator = GlobalKey<NavigatorState>();
      await tester.runAsync(() async {
        final data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
          directory: area,
          markers: _Markers(),
          generate: (_) async => null,
          now: () => DateTime(2024),
          isPro: () => false,
          pickCsv: () async => null,
          shareCsv: (_) async {},
        );
        expect(await data.start(), isTrue);
        await tester.pumpWidget(
          MyApp(navigatorKey: navigator, managedData: data),
        );
        await data.reader.read();
      });
      final home = tester.element(find.byType(HomeScreen));
      final l10n = AppLocalizations.of(home)!;
      expect(find.byType(ThemeToggleButton), findsNothing);
      expect(find.byTooltip(l10n.homeIapManageTooltip), findsNothing);
      await openPaywall(home, mode: PaywallMode.manage);
      expect(navigator.currentState!.canPop(), isFalse);
      await tester.tap(find.text(l10n.goToNavigation));
      await tester.pumpAndSettle();
      expect(find.byType(NavigationScreen), findsOneWidget);
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder:
              (_) => const Scaffold(
                body: Column(children: [ThemeToggleButton(), PaywallSheet()]),
              ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(IconButton), findsNothing);
      expect(prefs.reads, 0);
      expect(prefs.writes, isEmpty);
      expect(prefs.removals, isEmpty);
      expect(purchases.calls, isEmpty);
      expect(documents, isEmpty);
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
  );

  for (final switchScope in [false, true]) {
    testWidgets(
      'pending partner read is discarded on ${switchScope ? 'scope change' : 'close'}',
      (tester) async {
        final area = reflectionTestDirectory();
        final nextArea = reflectionTestDirectory();
        final decoy = reflectionTestDirectory();
        final documents = mockDocumentsDirectory(tester, decoy);
        final originalStore = SharedPreferencesStorePlatform.instance;
        final prefs = _PreferencesSpy();
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = prefs;
        final purchases = _PurchaseSpy();
        InAppPurchasePlatform.instance = purchases;
        const notifications = MethodChannel('awesome_notifications');
        final messenger = tester.binding.defaultBinaryMessenger;
        final notificationCalls = <String>[];
        messenger.setMockMethodCallHandler(notifications, (call) async {
          notificationCalls.add(call.method);
          throw PlatformException(code: 'unexpected notification');
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(notifications, null);
          SharedPreferences.resetStatic();
          SharedPreferencesStorePlatform.instance = originalStore;
        });

        final generation = <AiHistoryKey>[];
        final today = DateTime(2024, 2, 1);
        const date = '2024/02/01';
        Future<ManagedAppData> prepare(Directory directory, String memo) async {
          File(
            '${directory.path}/${DailyAiDeletionService.dailyFile}',
          ).writeAsBytesSync(
            ManagedAppData.encodeDaily([
              CsvLoader.header,
              [date, ...List.filled(16, '1'), memo],
            ]),
          );
          final data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
            directory: directory,
            markers: _Markers(),
            now: () => today,
            isPro: () => directory == area,
            pickCsv: () async => null,
            shareCsv: (_) async {},
            generate: (key) async {
              generation.add(key);
              return null;
            },
          );
          expect(await data.start(), isTrue);
          expect((await data.loadDaily()).last.last, memo);
          return data;
        }

        late ManagedAppData data;
        late ManagedAppData next;
        await tester.runAsync(() async {
          data = await prepare(area, 'old synthetic memo');
          next = await prepare(nextArea, 'new synthetic memo');
        });
        final entered = Completer<void>.sync();
        final release = Completer<void>.sync();
        final native = _Native();
        final previousHttp = HttpOverrides.current;
        final http = _RejectHttp();
        HttpOverrides.global = http;
        addTearDown(() => HttpOverrides.global = previousHttp);
        final path =
            '${data.store.directory.path}/${DailyAiDeletionService.dailyFile}';
        Widget screen(ManagedAppData? scope) => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home:
              scope == null
                  ? const SizedBox.shrink()
                  : ManagedAppScope(
                    data: scope,
                    child: const AIPartnerScreen(),
                  ),
        );

        await tester.runAsync(
          () => IOOverrides.runZoned(
            () async {
              await tester.pumpWidget(screen(data));
              await entered.future.timeout(
                const Duration(seconds: 5),
                onTimeout: () => fail('Old CSV read did not start'),
              );
            },
            fseGetType: (name, followLinks) async {
              if (name == path) {
                if (!entered.isCompleted) entered.complete();
                await release.future;
              }
              return native.fseGetType(name, followLinks);
            },
          ),
        );
        await tester.runAsync(
          () => tester.pumpWidget(screen(switchScope ? next : null)),
        );
        if (switchScope) {
          await pumpUntilVisible(
            tester,
            find.textContaining('new synthetic memo'),
          );
        }
        await tester.runAsync(() async {
          release.complete();
          // Drain the queued reads while pumping callbacks scheduled by frames.
          var drained = false;
          final drain = data.daily.readDailyVersion().whenComplete(
            () => drained = true,
          );
          final deadline = Stopwatch()..start();
          while (!drained && deadline.elapsed < const Duration(seconds: 5)) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(drained, isTrue, reason: 'Old CSV reads did not finish');
          expect(await drain, isNotNull);
        });
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.textContaining('old synthetic memo'), findsNothing);
        if (switchScope) {
          expect(find.textContaining('new synthetic memo'), findsOneWidget);
        } else {
          expect(find.byType(AIPartnerScreen), findsNothing);
        }
        expect(generation, isEmpty);
        expect(documents, isEmpty);
        expect(decoy.listSync(), isEmpty);
        expect(prefs.reads, 0);
        expect(prefs.writes, isEmpty);
        expect(prefs.removals, isEmpty);
        expect(http.calls, 0);
        expect(purchases.calls, isEmpty);
        expect(notificationCalls, isEmpty);
      },
      variant: const TargetPlatformVariant({TargetPlatform.linux}),
    );
  }

  for (final mode in ['resolved', 'foreign', 'unavailable']) {
    testWidgets(
      'direct managed screens remain isolated when $mode',
      (tester) async {
        final area = reflectionTestDirectory();
        final foreign = reflectionTestDirectory();
        final decoy = reflectionTestDirectory();
        final documents = mockDocumentsDirectory(tester, decoy);
        final prefs = _PreferencesSpy();
        final originalStore = SharedPreferencesStorePlatform.instance;
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = prefs;
        final previousHttp = HttpOverrides.current;
        final http = _RejectHttp();
        HttpOverrides.global = http;
        final purchases = _PurchaseSpy();
        InAppPurchasePlatform.instance = purchases;
        const notifications = MethodChannel('awesome_notifications');
        final messenger = tester.binding.defaultBinaryMessenger;
        final notificationCalls = <String>[];
        messenger.setMockMethodCallHandler(notifications, (call) async {
          notificationCalls.add(call.method);
          throw PlatformException(code: 'unexpected notification');
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(notifications, null);
          HttpOverrides.global = previousHttp;
          SharedPreferences.resetStatic();
          SharedPreferencesStorePlatform.instance = originalStore;
        });
        final navigator = GlobalKey<NavigatorState>();
        final generation = <AiHistoryKey>[];
        var shares = 0;
        late ManagedAppData data;
        await tester.runAsync(() async {
          File(
            '${area.path}/${DailyAiDeletionService.dailyFile}',
          ).writeAsBytesSync(
            ManagedAppData.encodeDaily([
              CsvLoader.header,
              ['2024/02/01', ...List.filled(16, '1'), 'scope memo'],
            ]),
          );
          File('${area.path}/${AiHistoryStore.mainFile}').writeAsStringSync(
            'date,type,comment\n2024/02/01,daily,scope comment\n',
          );
          data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
            directory: area,
            markers: _Markers(),
            now: () => DateTime(2024, 2, 1),
            isPro: () => false,
            pickCsv: () async => null,
            shareCsv: (_) async {
              shares++;
            },
            generate: (key) async {
              generation.add(key);
              return null;
            },
          );
          expect(await data.start(), isTrue);
          if (mode == 'unavailable') {
            File(
              '${area.path}/${AiHistoryStore.stateFile}',
            ).writeAsStringSync('broken');
          }
          await tester.pumpWidget(
            MyApp(navigatorKey: navigator, managedData: data),
          );
        });
        final otherMarkers = _Markers();
        final otherReader = ManagedAiHistoryReader(
          AiHistoryStore(foreign),
          otherMarkers,
        );
        final reader = mode == 'foreign' ? otherReader : null;
        final rows = CsvLoader.toMapList([
          CsvLoader.header,
          ['2024/02/01', ...List.filled(16, '1'), 'scope memo'],
        ]);
        Future<void> open(Widget page) async {
          await tester.runAsync(() async {
            navigator.currentState!.push(
              MaterialPageRoute<void>(builder: (_) => page),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
          });
        }

        Map<String, (String, DateTime)> snapshot() => {
          for (final file in area.listSync(recursive: true).whereType<File>())
            file.path: (
              file.readAsBytesSync().toString(),
              file.lastModifiedSync(),
            ),
        };
        final before = snapshot();
        final home = tester.element(find.byType(HomeScreen));
        final l10n = AppLocalizations.of(home)!;
        final blocked = find.text(l10n.managedDependencyUnavailable);
        final cases = <(Widget, Finder)>[
          (
            AIPartnerScreen(aiHistoryReader: reader),
            find.textContaining('scope memo'),
          ),
          (
            AiCommentHistoryScreen(aiHistoryReader: reader),
            find.text('scope comment'),
          ),
          (
            ReflectionSearchScreen(
              repository:
                  mode == 'foreign'
                      ? ReflectionRepository(
                        documentsDirectory: foreign,
                        aiHistoryReader: otherReader,
                      )
                      : null,
            ),
            find.byType(TextField),
          ),
          (
            OneDayView(csvData: rows, aiHistoryReader: reader),
            find.textContaining('scope memo'),
          ),
        ];
        for (final (page, visible) in cases) {
          await open(page);
          if (mode == 'foreign') {
            await pumpUntilVisible(tester, blocked);
          } else if (mode == 'resolved' || page is! AiCommentHistoryScreen) {
            await pumpUntilVisible(tester, visible);
          } else {
            await pumpUntilVisible(
              tester,
              find.text(l10n.aiHistoryUnavailable),
            );
          }
          if (mode == 'resolved' && page is OneDayView) {
            await pumpUntilVisible(tester, find.text('scope comment'));
          }
          if (page is ReflectionSearchScreen && mode != 'foreign') {
            await tester.enterText(find.byType(TextField), 'scope memo');
            await tester.pump();
            final graph = find.text(l10n.reflectionSearchOpenDayGraph);
            await pumpUntilVisible(tester, graph);
            await tester.runAsync(() => tester.tap(graph));
            await pumpUntilVisible(tester, find.byType(OneDayView));
            navigator.currentState!.pop();
            await tester.pumpAndSettle();
          }
          navigator.currentState!.pop();
          await tester.pumpAndSettle();
        }
        if (mode == 'foreign') {
          await AiCommentExporter.exportCsv(home, reader: otherReader);
        }
        expect(otherMarkers.reads, 0);
        expect(prefs.reads, 0);
        expect(prefs.writes, isEmpty);
        expect(prefs.removals, isEmpty);
        expect(documents, isEmpty);
        expect(http.calls, 0);
        expect(purchases.calls, isEmpty);
        expect(notificationCalls, isEmpty);
        expect(generation, isEmpty);
        expect(shares, 0);
        expect(snapshot(), before);
        expect(decoy.listSync(), isEmpty);
      },
      variant: const TargetPlatformVariant({TargetPlatform.linux}),
    );
  }

  testWidgets(
    'a scoped non-AI search opens a graph without reading an AI marker',
    (tester) async {
      final area = reflectionTestDirectory();
      final decoy = reflectionTestDirectory();
      final documents = mockDocumentsDirectory(tester, decoy);
      final markers = _Markers();
      late int before;
      await tester.runAsync(() async {
        File(
          '${area.path}/${DailyAiDeletionService.dailyFile}',
        ).writeAsBytesSync(
          ManagedAppData.encodeDaily([
            CsvLoader.header,
            ['2024/02/01', ...List.filled(16, '1'), 'scope memo'],
          ]),
        );
        final data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
          directory: area,
          markers: markers,
          now: () => DateTime(2024, 2, 1),
          isPro: () => false,
          pickCsv: () async => null,
          shareCsv: (_) async {},
          generate: (_) async => throw StateError('unexpected AI generation'),
        );
        expect(await data.start(), isTrue);
        before = markers.reads;
        await tester.pumpWidget(
          ManagedAppScope(
            data: data,
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const ReflectionSearchScreen(
                repository: ReflectionRepository(includeAi: false),
              ),
            ),
          ),
        );
      });
      final field = find.byType(TextField);
      await pumpUntilVisible(tester, field);
      final l10n = AppLocalizations.of(tester.element(field))!;
      await tester.enterText(field, 'scope memo');
      final graph = find.text(l10n.reflectionSearchOpenDayGraph);
      await pumpUntilVisible(tester, graph);
      await tester.runAsync(() => tester.tap(graph));
      await pumpUntilVisible(tester, find.byType(OneDayView));
      await tester.pumpAndSettle();
      expect(markers.reads, before);
      expect(documents, isEmpty);
    },
  );

  testWidgets(
    'ordinary theme and paywall still call their fake dependencies',
    (tester) async {
      final prefs = _PreferencesSpy();
      final originalStore = SharedPreferencesStorePlatform.instance;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = prefs;
      addTearDown(() {
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = originalStore;
      });
      final purchases = _PurchaseSpy();
      InAppPurchasePlatform.instance = purchases;
      final controller = AppThemeController();
      addTearDown(controller.dispose);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          navigatorKey: navigator,
          home: Scaffold(body: ThemeToggleButton(controller: controller)),
        ),
      );
      final theme = find.byType(ThemeToggleButton);
      await tester.tap(find.byTooltip('Switch to dark mode'));
      await tester.pumpAndSettle();
      expect(controller.isDark, isTrue);
      expect(prefs.reads, 1);
      expect(prefs.writes, [
        ('flutter.${AppThemeController.preferenceKey}', true),
      ]);
      final route = openPaywall(
        tester.element(theme),
        mode: PaywallMode.manage,
      );
      await tester.pumpAndSettle();
      expect(purchases.calls, contains('query'));
      expect(find.byType(PaywallSheet), findsOneWidget);
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      await route;
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets('generic CSV and repair reject out-of-area paths and late links', (
    tester,
  ) async {
    final dir = reflectionTestDirectory();
    final outside = reflectionTestDirectory();
    final calls = mockDocumentsDirectory(tester, dir);
    SharedPreferences.setMockInitialValues({});
    final decoy = File('${outside.path}/outside.csv')
      ..writeAsStringSync('a,b\nc,d\n');
    final modified = decoy.lastModifiedSync();
    final traversal =
        '../${outside.uri.pathSegments.where((s) => s.isNotEmpty).last}/outside.csv';
    await tester.runAsync(() async {
      await expectLater(
        CsvLoader.loadCsv(traversal),
        throwsA(isA<FileSystemException>()),
      );
      await fixCsvFile(traversal, 1);
      final guarded = await LegacyDataBoundary.checkedFile(
        dir,
        'local.csv',
        writes: true,
      );
      Link(guarded.path).createSync(decoy.path);
      await expectLater(
        guarded.readAsString(),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        guarded.writeAsString('unexpected'),
        throwsA(isA<FileSystemException>()),
      );
      await fixCsvFile('local.csv', 1);
      final beforeDiagnostic = calls.length;
      await debugPrintLocalCsvContent();
      expect(calls.length, beforeDiagnostic);
    });
    expect(decoy.readAsStringSync(), 'a,b\nc,d\n');
    expect(decoy.lastModifiedSync(), modified);
  });

  for (final lang in ['ja', 'en']) {
    testWidgets('favorites display safely with an invalid backup in $lang', (
      tester,
    ) async {
      final dir = reflectionTestDirectory();
      final outside = reflectionTestDirectory();
      mockDocumentsDirectory(tester, dir);
      final favorite = File(
        '${dir.path}/favorite_words.csv',
      )..writeAsStringSync(
        'createdAt,date,text\n'
        '2024-01-01T00:00:00,2024/01/01,"synthetic, ""favorite"""\n',
      );
      final decoy = File('${outside.path}/backup.csv')
        ..writeAsStringSync('outside');
      Link('${favorite.path}.bak').createSync(decoy.path);
      final bytes = favorite.readAsBytesSync();
      final modified = favorite.lastModifiedSync();
      final backupModified = decoy.lastModifiedSync();
      await tester.runAsync(
        () => tester.pumpWidget(
          MaterialApp(
            locale: Locale(lang),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const FavoriteWordsScreen(),
          ),
        ),
      );
      final l10n =
          AppLocalizations.of(
            tester.element(find.byType(FavoriteWordsScreen)),
          )!;
      await pumpUntilVisible(
        tester,
        find.text(l10n.favoriteWordsChangesUnavailable),
      );
      const original = 'synthetic, "favorite"';
      final displayed = find.text('"$original"');
      expect(displayed, findsOneWidget);
      expect(
        tester.widget<Dismissible>(find.byType(Dismissible)).direction,
        DismissDirection.none,
      );
      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.longPress(displayed);
      await tester.pump();
      expect(clipboard, [original]);
      await tester.runAsync(() async {
        await expectLater(
          CsvLoader.appendFavoriteWord(
            directory: dir,
            date: DateTime(2024),
            text: 'unexpected',
          ),
          throwsA(isA<FileSystemException>()),
        );
      });
      expect(favorite.readAsBytesSync(), bytes);
      expect(favorite.lastModifiedSync(), modified);
      expect(decoy.readAsStringSync(), 'outside');
      expect(decoy.lastModifiedSync(), backupModified);
      expect(dir.listSync(followLinks: false).length, 2);
    });
  }

  testWidgets('the AI partner star saves the exact manually entered words', (
    tester,
  ) async {
    final dir = reflectionTestDirectory();
    await tester.runAsync(() async {
      final data = await ManagedAppData.forTesting(
        enforceGenerationPolicy: false,
        directory: dir,
        markers: _Markers(),
        now: () => DateTime(2026, 12, 5),
        isPro: () => true,
        pickCsv: () async => null,
        shareCsv: (_) async {},
        generate: (_) async => throw StateError('unexpected AI generation'),
      );
      expect(await data.start(), isTrue);
      await tester.pumpWidget(
        ManagedAppScope(
          data: data,
          child: const MaterialApp(
            locale: Locale('ja'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: AIPartnerScreen(),
          ),
        ),
      );
    });
    final star = find.byIcon(Icons.star_border);
    await tester.ensureVisible(star);
    await tester.tap(star);
    await tester.pumpAndSettle();
    const original = '小さな喜び, "静かな時間"';
    await tester.enterText(find.byType(TextField), original);
    final dialog = find.byType(AlertDialog);
    final strings = AppLocalizations.of(tester.element(dialog));
    await tester.runAsync(
      () => tester.tap(find.widgetWithText(ElevatedButton, strings.save)),
    );
    await pumpUntilVisible(tester, find.text('⭐ お気に入りに追加しました'));
    await tester.runAsync(() async {
      final items = await CsvLoader.loadFavoriteWords(directory: dir);
      expect(items.single['text'], original);
    });
  });

  test(
    'a healthy favorites file supports ordinary save, read and deletion',
    () async {
      final dir = reflectionTestDirectory();
      await CsvLoader.appendFavoriteWord(
        directory: dir,
        date: DateTime(2024),
        text: 'synthetic, favorite',
      );
      final file = File('${dir.path}/favorite_words.csv');
      final before = file.readAsBytesSync();
      final time = file.lastModifiedSync();
      final items = await CsvLoader.loadFavoriteWords(directory: dir);
      expect(items.single['text'], 'synthetic, favorite');
      expect(file.readAsBytesSync(), before);
      expect(file.lastModifiedSync(), time);
      expect(dir.listSync().length, 1);
      await CsvLoader.deleteFavoriteWord(
        directory: dir,
        createdAt: items.single['createdAt']!,
      );
      expect(await CsvLoader.loadFavoriteWords(directory: dir), isEmpty);
      expect(File('${file.path}.bak').readAsBytesSync(), before);
    },
  );

  test('favorites decode CSV quoting without changing source or backup', () async {
    final dir = reflectionTestDirectory();
    final file = File('${dir.path}/favorite_words.csv')
      ..writeAsStringSync(
        'createdAt,date,text\r\n'
        '2026-12-05T18:30:00.000,2026/12/05,"小さな喜び, 「静かな時間」。"\r\n'
        '2026-12-06T18:30:00.000,2026/12/06,"""A quote"""\r\n'
        '2026-12-07T18:30:00.000,2026/12/07,"行1, ""本文""\n行2"\r\n'
        '2026-12-08T18:30:00.000,2026/12/08,Quiet day\r\n'
        '2026-12-09T18:30:00.000,2026/12/09,穏やかな日\r\n',
      );
    final backup = File('${file.path}.bak')
      ..writeAsStringSync(file.readAsStringSync());
    final hashes = [
      file,
      backup,
    ].map((f) => sha256.convert(f.readAsBytesSync())).toList();
    final items = await CsvLoader.loadFavoriteWords(directory: dir);
    const expected = [
      '穏やかな日',
      'Quiet day',
      '行1, "本文"\n行2',
      '"A quote"',
      '小さな喜び, 「静かな時間」。',
    ];
    expect(items.map((row) => row['text']), expected);
    expect(
      ReflectionRepository.parseFavorites(file.readAsStringSync())
          .map((record) => record.text),
      expected.reversed,
    );
    expect([file, backup].map((f) => sha256.convert(f.readAsBytesSync())), hashes);
  });

  test('favorites preserve legacy raw fields and delete only the selected ID', () async {
    final dir = reflectionTestDirectory();
    final file = File('${dir.path}/favorite_words.csv')
      ..writeAsStringSync(
        'createdAt,date,text\n'
        '2026-12-05T18:30:00.000,2026/12/05,legacy, comma\n'
        '2026-12-06T18:30:00.000,2026/12/06,"unclosed legacy text\n',
      );
    final original = file.readAsStringSync();
    final items = await CsvLoader.loadFavoriteWords(directory: dir);
    expect(items.map((row) => row['text']), [
      '"unclosed legacy text',
      'legacy, comma',
    ]);
    await CsvLoader.deleteFavoriteWord(
      directory: dir,
      createdAt: items.last['createdAt']!,
    );
    expect(
      (await CsvLoader.loadFavoriteWords(directory: dir)).single,
      items.first,
    );
    expect(File('${file.path}.bak').readAsStringSync(), original);
  });

  test('favorites reject multiline text that could swallow a legacy row', () async {
    final dir = reflectionTestDirectory();
    final file = File('${dir.path}/favorite_words.csv')
      ..writeAsStringSync(
        'createdAt,date,text\n'
        '2026-12-05T18:30:00.000,2026/12/05,"unclosed legacy text\n'
        '2026-12-06T18:30:00.000,2026/12/06,another legacy row"\n',
      );
    final before = file.readAsBytesSync();
    await expectLater(
      CsvLoader.loadFavoriteWords(directory: dir),
      throwsFormatException,
    );
    expect(file.readAsBytesSync(), before);
  });

  test('favorites delete one logical record and preserve all other bytes', () async {
    final dir = reflectionTestDirectory();
    const prefix = '\uFEFFcreatedAt,date,text\r\n'
        '2026-12-04T00:00:00,2026/12/04,"前, ""引用""\r\n\r\n後"\r\n';
    const target =
        '2026-12-05T00:00:00,2026/12/05,"削除\n\n本文, ""引用"""\n';
    const suffix = '\r\n2026-12-06T00:00:00,2026/12/06,legacy, comma';
    final file = File('${dir.path}/favorite_words.csv')
      ..writeAsStringSync(prefix + target + suffix);
    final backup = File('${file.path}.bak')..writeAsStringSync('older backup');
    await CsvLoader.deleteFavoriteWord(
      directory: dir,
      createdAt: '2026-12-05T00:00:00',
    );
    expect(file.readAsBytesSync(), utf8.encode(prefix + suffix));
    expect(backup.readAsStringSync(), 'older backup');
    expect(dir.listSync().length, 2);
    expect(
      (await CsvLoader.loadFavoriteWords(directory: dir)).last['text'],
      '前, "引用"\r\n\r\n後',
    );
  });

  test('favorites repair only the header and preserve multiline bytes', () async {
    final dir = reflectionTestDirectory();
    const raw = '2026-12-05T00:00:00,2026/12/05,"前\r\n\r\n後, ""引用"""';
    final file = File('${dir.path}/favorite_words.csv')..writeAsStringSync(raw);
    await CsvLoader.repairFavoriteWordsCsvIfNeeded(directory: dir);
    expect(file.readAsBytesSync(), utf8.encode('createdAt,date,text\n$raw'));
    expect(File('${file.path}.bak').readAsBytesSync(), utf8.encode(raw));
    expect(
      (await CsvLoader.loadFavoriteWords(directory: dir)).single['text'],
      '前\r\n\r\n後, "引用"',
    );
  });

  test('favorites refuse ambiguous boundaries and duplicate deletion IDs', () async {
    final dir = reflectionTestDirectory();
    const id = '2026-12-05T00:00:00';
    final file = File('${dir.path}/favorite_words.csv');
    final backup = File('${file.path}.bak')..writeAsStringSync('older backup');
    for (final raw in [
      '$id,2026/12/05,"前\n$id,2026/12/05,後"\n',
      '$id,2026/12/05,one\n$id,2026/12/05,two\n',
      '$id,2026/12/05,one\nmalformed\n',
    ]) {
      file.writeAsStringSync(raw);
      await expectLater(
        CsvLoader.deleteFavoriteWord(directory: dir, createdAt: id),
        throwsFormatException,
      );
      expect(file.readAsStringSync(), raw);
      expect(backup.readAsStringSync(), 'older backup');
    }
    const ambiguous = '$id,2026/12/05,"前\n$id,2026/12/05,後"\n';
    file.writeAsStringSync(ambiguous);
    await expectLater(
      CsvLoader.repairFavoriteWordsCsvIfNeeded(directory: dir),
      throwsFormatException,
    );
    expect(file.readAsStringSync(), ambiguous);
    expect(backup.readAsStringSync(), 'older backup');
    expect(dir.listSync().length, 2);
  });

  test(
    'favorites missing and invalid sources are read without mutation',
    () async {
      final dir = reflectionTestDirectory();
      expect(await CsvLoader.loadFavoriteWords(directory: dir), isEmpty);
      expect(dir.listSync(), isEmpty);
      final file = File('${dir.path}/favorite_words.csv')
        ..writeAsStringSync('broken');
      final modified = file.lastModifiedSync();
      await expectLater(
        CsvLoader.loadFavoriteWords(directory: dir),
        throwsFormatException,
      );
      await expectLater(
        CsvLoader.appendFavoriteWord(
          directory: dir,
          date: DateTime(2024),
          text: 'unexpected',
        ),
        throwsFormatException,
      );
      await expectLater(
        CsvLoader.repairFavoriteWordsCsvIfNeeded(directory: dir),
        throwsFormatException,
      );
      expect(file.readAsStringSync(), 'broken');
      expect(file.lastModifiedSync(), modified);
      expect(dir.listSync().length, 1);
    },
  );

  test(
    'checks regular files and both endpoints of operations after construction',
    () async {
      final dir = reflectionTestDirectory();
      final outside = reflectionTestDirectory();
      final decoy = File('${outside.path}/decoy')..writeAsStringSync('outside');
      final modified = decoy.lastModifiedSync();
      final boundary = DataFileBoundary(dir);
      final guarded = boundary.file('candidate');
      await guarded.writeAsString('synthetic');
      final target = '${dir.path}/target';
      Link(target).createSync(decoy.path);
      await expectLater(
        guarded.rename(target),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        guarded.copy(target),
        throwsA(isA<FileSystemException>()),
      );
      await guarded.delete();
      Link(guarded.path).createSync(decoy.path);
      await expectLater(
        guarded.readAsString(),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        guarded.writeAsString('changed'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(guarded.delete(), throwsA(isA<FileSystemException>()));
      await expectLater(
        boundary.file('candidate').copy(decoy.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => boundary.file('../decoy'),
        throwsA(isA<FileSystemException>()),
      );
      final linkedParent = Link('${dir.path}/linked')..createSync(outside.path);
      await expectLater(
        boundary.file('linked/decoy').readAsBytes(),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => DataFileBoundary(
          Directory(linkedParent.path),
        ).checkDirectory(linkedParent.path),
        throwsA(isA<FileSystemException>()),
      );
      Directory('${dir.path}/not-a-file').createSync();
      await expectLater(
        boundary.file('not-a-file').readAsBytes(),
        throwsA(isA<FileSystemException>()),
      );
      expect(decoy.readAsStringSync(), 'outside');
      expect(decoy.lastModifiedSync(), modified);
      expect(outside.listSync().map((entry) => entry.path), [decoy.path]);
    },
  );

  test('startup rejects existing links and a linked root', () async {
    final dir = reflectionTestDirectory();
    final outside = reflectionTestDirectory();
    final markers = _Markers();
    Future<ManagedAppData> compose(Directory area) => ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
      directory: area,
      markers: markers,
      generate: (_) async => throw StateError('unexpected generation'),
      now: () => DateTime(2024),
      isPro: () => true,
      pickCsv: () async => null,
      shareCsv: (_) async {},
    );
    final link = Link('${dir.path}/link')..createSync(outside.path);
    await expectLater(compose(dir), throwsArgumentError);
    await expectLater(
      compose(Directory(link.path)),
      throwsA(isA<FileSystemException>()),
    );
    expect(markers.reads, 0);
    expect(outside.listSync(), isEmpty);
  });

  testWidgets(
    'reflection and legacy AI reads reject linked CSV without side effects',
    (tester) async {
      final dir = reflectionTestDirectory();
      final outside = reflectionTestDirectory();
      mockDocumentsDirectory(tester, dir);
      SharedPreferences.setMockInitialValues({});
      final outsideAi = File('${outside.path}/history.csv')
        ..writeAsStringSync('date,type,comment\n2024/02/01,daily,outside\n');
      final modified = outsideAi.lastModifiedSync();
      Link('${dir.path}/${AiHistoryStore.mainFile}').createSync(outsideAi.path);
      File(
        '${dir.path}/${ReflectionRepository.dailyFile}',
      ).writeAsStringSync('日付,memo\n2024/02/01,synthetic memo\n');
      final markers = _Markers();
      final touched = <String>[];
      final denied = ReflectionRepository(documentsDirectory: dir);
      await tester.runAsync(() async {
        final result = await denied.load();
        expect(result.records.single.text, 'synthetic memo');
        expect(result.failedSources, [AiHistoryStore.mainFile]);
        await expectLater(
          CsvLoader.loadAiCommentLog(),
          throwsA(isA<FileSystemException>()),
        );
        final nonAi = await IOOverrides.runZoned(
          () =>
              ReflectionRepository(
                documentsDirectory: dir,
                includeAi: false,
                aiHistoryReader: ManagedAiHistoryReader(
                  AiHistoryStore(dir),
                  markers,
                ),
              ).load(),
          createFile: (path) {
            touched.add(path);
            return _Native().createFile(path);
          },
        );
        expect(nonAi.records.single.text, 'synthetic memo');
        expect(nonAi.failedSources, isEmpty);
        expect(markers.reads, 0);
        expect(touched.where((path) => path.contains('ai_comment')), isEmpty);
      });
      expect(dir.listSync().length, 2);
      expect(outsideAi.lastModifiedSync(), modified);
      expect(outsideAi.readAsStringSync(), contains('outside'));
    },
  );

  test(
    'favorites refuse linked main and backup without changing either area',
    () async {
      final dir = reflectionTestDirectory();
      final outside = reflectionTestDirectory();
      final decoy = File('${outside.path}/favorites.csv')
        ..writeAsStringSync('outside');
      final modified = decoy.lastModifiedSync();
      final favorite = File('${dir.path}/favorite_words.csv');
      final alias = Link(favorite.path)..createSync(decoy.path);
      await expectLater(
        CsvLoader.appendFavoriteWord(
          directory: dir,
          date: DateTime(2024),
          text: 'synthetic',
        ),
        throwsA(isA<FileSystemException>()),
      );
      alias.deleteSync();
      const text =
          'createdAt,date,text\n2024-01-01T00:00:00,2024/01/01,synthetic\n';
      favorite.writeAsStringSync(text);
      Link('${favorite.path}.bak').createSync(decoy.path);
      await expectLater(
        CsvLoader.deleteFavoriteWord(
          directory: dir,
          createdAt: '2024-01-01T00:00:00',
        ),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        CsvLoader.repairFavoriteWordsCsvIfNeeded(directory: dir),
        throwsA(isA<FileSystemException>()),
      );
      expect(favorite.readAsStringSync(), text);
      expect(decoy.readAsStringSync(), 'outside');
      expect(decoy.lastModifiedSync(), modified);
    },
  );

  test(
    'linked management files and recovery points do not affect healthy daily reads',
    () async {
      final dir = reflectionTestDirectory();
      final outside = reflectionTestDirectory();
      final store = AiHistoryStore(dir);
      final markers = _Markers();
      final writer = AiHistoryWriter(store, markers);
      final daily = DailyAiDeletionService(writer);
      final regular = ManagedAppData.encodeDaily([CsvLoader.header]);
      File(
        '${dir.path}/${DailyAiDeletionService.dailyFile}',
      ).writeAsBytesSync(regular);
      final decoy = File('${outside.path}/decoy')..writeAsBytesSync(regular);
      final modified = decoy.lastModifiedSync();
      Link('${dir.path}/${AiHistoryStore.stateFile}').createSync(decoy.path);
      Link(
        '${dir.path}/.daily-before-restore-decoy.csv',
      ).createSync(decoy.path);
      expect(
        (await writer.readSnapshot()).inspection.status,
        AiHistoryStatus.stateUnreadable,
      );
      expect(await daily.listRestorePoints(), isEmpty);
      expect((await daily.readDailyVersion())?.bytes, regular);
      expect(await daily.updateDaily((bytes) => bytes), isTrue);
      expect(decoy.readAsBytesSync(), regular);
      expect(decoy.lastModifiedSync(), modified);
    },
  );
}

final class _Native extends IOOverrides {}
