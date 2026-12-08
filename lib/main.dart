import 'services/managed_product_platform.dart';
import 'services/ai_consent.dart';
// lib/main.dart
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';

import 'screens/home_screen.dart';
import 'screens/manual_input_view.dart';
import 'screens/tips_screen.dart';
import 'screens/ai_comment_history_screen.dart';
import 'utils/csv_loader.dart';
import 'services/notification_service.dart';
import 'package:my_flutter_app_pro/screens/data_migration_screen.dart'; // 追加
import 'package:my_flutter_app_pro/config/purchase_config.dart';

import 'services/purchase_service.dart';
import 'services/ai_comment_service.dart';
import 'services/managed_app_data.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'gen_l10n/app_localizations.dart';
import 'utils/notification_scheduler.dart';
//import 'package:my_flutter_app_pro/utils/notification_scheduler.dart';
import 'screens/navigation_screen.dart'; // ← NavigationScreen を使っているなら必須
import 'screens/notification_test_screen.dart';
import 'services/app_theme_controller.dart';



// 通知タップ遷移用のグローバル NavigatorKey（既にあれば重複不要）
final GlobalKey<NavigatorState> notificationNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final p = await PackageInfo.fromPlatform();
  debugPrint('[iap] BUNDLE=${p.packageName}');
  // 既存の初期化（プロジェクトの内容に合わせてそのまま残す）
  try {
    await CsvLoader().ensureCsvSeeded('HappinessLevelDB1_v2.csv');
    await CsvLoader.getAiCommentLogFile();
  } on Exception {
    // An existing managed area must not be reopened using the old writer.
  }
  // .env は存在しない環境もあるので任意読み込み（無ければ無視）
  try {
    await dotenv.load(fileName: ".env");
  } catch (_) {
    // 起動を止めない（ログだけ）
    // ignore: avoid_print
    debugPrint("[dotenv] load_skipped_or_failed");
  }
  // ←ココに追加
  debugPrint('[boot] ENABLED=${PurchaseConfig.ENABLED}, DEV_FORCE_PRO=${PurchaseConfig.DEV_FORCE_PRO}');


  // await AwesomeNotifications().initialize(
  //   null,
  //   [
  //     NotificationChannel(
  //       channelKey: 'basic_channel',
  //       channelName: '基本通知',
  //       channelDescription: '一般的なお知らせ用',
  //       importance: NotificationImportance.High,
  //       defaultRingtoneType: DefaultRingtoneType.Notification,
  //     ),
  //   ],
  //   debug: kDebugMode,
  // );
  await NotificationService.init(notificationNavigatorKey);
  //await NotificationService.listenNotificationActions(notificationNavigatorKey);

  // ✅ 課金の初期化は main() の中で1回だけ
  await PurchaseService.I.init();

  // 既存のスケジュール系（そのまま）
  // await scheduleMorningReminder();
  // await scheduleEveningReminder();
  // await rescheduleNotifications();

  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);



  await AppThemeController.instance.load();
  try {
    final preferences = await SharedPreferences.getInstance();
    final consent = AiConsentService(PreferencesAiConsentStore(preferences));
    await consent.initialize();
    AiConsentRequest.bindNormal(consent);
  } catch (_) {
    // No configured consent owner means no AI requests can start.
  }
  runApp(MyApp(navigatorKey: notificationNavigatorKey));

  // WidgetsBinding.instance.addPostFrameCallback((_) async {
  //   await NotificationService.handleInitialAction();
  //
  //   final ctx = notificationNavigatorKey.currentContext;
  //   final code = (ctx != null)
  //       ? Localizations.localeOf(ctx).languageCode
  //       : WidgetsBinding.instance.platformDispatcher.locale.languageCode;
  //
  //   await NotificationScheduler.rescheduleMorningEvening(appLocaleCode: code);
  //
  //   // ★週次/月次もここで：appLocaleCode を渡して英語通知を確定させる
  //   await NotificationService.clearAiCommentSchedules();
  //   await NotificationService.scheduleWeeklyOnMonday10(localeCode: code);
  //   await NotificationService.scheduleMonthlyOnFirstDay10(localeCode: code);
  // });

// ↓この3行は削除（またはコメントアウト）
// await NotificationService.clearAiCommentSchedules();
// await NotificationService.scheduleWeeklyOnMonday10();
// await NotificationService.scheduleMonthlyOnFirstDay10();



  if (kDebugMode) {
    await NotificationService.debugOneShotToHistory(
      delay: const Duration(seconds: 10),
    );
  }
}

  // void openPaywall(BuildContext context) {
  //   showModalBottomSheet(
  //     context: context,
  //     showDragHandle: true,
  //     builder: (_) => const PaywallSheet(),
  //   );
  // }





/// Dormant production entry. Managed startup precedes all platform setup and
/// this entry never starts the legacy application on a failed result.
Future<Widget> buildManagedProductApp({
  required GlobalKey<NavigatorState> navigatorKey,
  Future<ManagedStartupResult> Function()? start,
  ManagedProductPlatform? injectedPlatform,
}) async {
  if (start != null && (!kDebugMode || injectedPlatform == null)) {
    throw ArgumentError('Synthetic startup requires an injected platform');
  }
  final result = await (start ?? ManagedAppData.forProduction)();
  final data = result.data;
  if (data == null) {
    return const MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: _ManagedStartupUnavailable(),
    );
  }
  if (data.platformAccess == ManagedPlatformAccess.isolated && injectedPlatform == null) {
    throw StateError('Isolated data requires an injected platform');
  }
  final platform = injectedPlatform ?? ManagedProductPlatform.production();
  // Independent failures must not prevent a verified daily area from opening.
  for (final initialize in <Future<void> Function()>[
    platform.theme.load,
    platform.purchases.initialize,
    () => platform.initializeNotifications(navigatorKey),
  ]) {
    try {
      await initialize();
    } on Exception {
      debugPrint('[managed] platform_initialization_failed');
    } on StateError {
      debugPrint('[managed] platform_initialization_failed');
    }
  }
  return ManagedProductScope(
    platform: platform,
    child: MyApp(navigatorKey: navigatorKey, managedData: data),
  );
}

class _ManagedStartupUnavailable extends StatelessWidget {
  const _ManagedStartupUnavailable();

  @override
  Widget build(BuildContext context) => ManagedAppScope.unavailable(context);
}

class MyApp extends StatefulWidget {
  const MyApp({super.key, required this.navigatorKey, this.managedData});
  final ManagedAppData? managedData;
  final GlobalKey<NavigatorState> navigatorKey;

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  bool _didPostFrameInit = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_didPostFrameInit) return;
      _didPostFrameInit = true;

      if (!mounted) return;
      final platform = ManagedProductScope.of(context)?.platform;
      if (platform != null) {
        await _managedNotifications(platform, initial: true);
        return;
      }
      final managed = widget.managedData;
      if (managed != null) {
        await managed.generation.withRequest(() async {
          await managed.start();
          if (!mounted) return;
          await managed.withGeneration(
            (service) => service.ensurePreviousMonth(managed.now()),
          );
        });
        return;
      }

      print('[boot] MyApp postFrame init start');

      if (PurchaseService.I.isProEffective) {
        final now = DateTime.now();
        final previousMonthEnd = DateTime(now.year, now.month, 0);
        unawaited(
          AiCommentService.ensureMonthlySaved(previousMonthEnd).then((result) {
            final saved = result.isSaved;
            debugPrint(
              '[boot] previous monthly ensure '
              'saved=$saved',
            );
          }).catchError((Object _, StackTrace __) {
            debugPrint('[boot] previous_month_ensure_failed');
          }),
        );
      }

      await NotificationService.handleInitialAction();

      final didFallbackNavigate =
      await NotificationService.consumeNotificationFallbackIfNeeded();

      print('[boot] didFallbackNavigate=$didFallbackNavigate');

      if (!didFallbackNavigate) {
        await Future.delayed(const Duration(milliseconds: 800));

        final didFallbackNavigateRetry =
        await NotificationService.consumeNotificationFallbackIfNeeded();

        print('[boot] didFallbackNavigateRetry=$didFallbackNavigateRetry');

        if (!didFallbackNavigateRetry) {
          final didDateFallbackNavigate =
          await NotificationService.consumeDateBasedAiCommentFallbackIfNeeded();

          print('[boot] didDateFallbackNavigate=$didDateFallbackNavigate');
        }
      }

      final ctx = widget.navigatorKey.currentContext;

      final code = (ctx != null)
          ? Localizations.localeOf(ctx).languageCode
          : WidgetsBinding.instance.platformDispatcher.locale.languageCode;

      print('[boot] reschedule notifications locale=$code');

      await NotificationScheduler.rescheduleMorningEvening(appLocaleCode: code);

      await NotificationService.clearAiCommentSchedules();
      await NotificationService.scheduleWeeklyOnMonday10(localeCode: code);
      await NotificationService.scheduleMonthlyOnFirstDay10(localeCode: code);

      print('[boot] MyApp postFrame init end');
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }


  bool _consumingNotifications = false;

  Future<void> _managedNotifications(ManagedProductPlatform platform, {required bool initial}) async {
    if (_consumingNotifications) return;
    _consumingNotifications = true;
    try {
      await platform.consumeNotifications(initial);
      final route = widget.navigatorKey.currentContext;
      if (mounted && initial && route != null && route.mounted) {
        await platform.scheduleNotifications(Localizations.localeOf(route).languageCode, true);
      }
    } on Exception {
      debugPrint('[managed] notification_processing_failed');
    } on StateError {
      debugPrint('[managed] notification_processing_failed');
    } finally {
      _consumingNotifications = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final platform = ManagedProductScope.of(context)?.platform;
    if (state == AppLifecycleState.resumed && platform != null) {
      if (widget.managedData == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_managedNotifications(platform, initial: false));
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    print('[boot] lifecycle state=$state');

    if (state == AppLifecycleState.resumed && widget.managedData == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        print('[boot] resumed -> consume fallback');

        await Future.delayed(const Duration(milliseconds: 300));

        final didFallbackNavigate =
        await NotificationService.consumeNotificationFallbackIfNeeded();

        print('[boot] resumed didFallbackNavigate=$didFallbackNavigate');

        if (!didFallbackNavigate) {
          await Future.delayed(const Duration(milliseconds: 800));

          final didFallbackNavigateRetry =
          await NotificationService.consumeNotificationFallbackIfNeeded();

          print('[boot] resumed didFallbackNavigateRetry=$didFallbackNavigateRetry');

          if (!didFallbackNavigateRetry) {
            final didDateFallbackNavigate =
            await NotificationService.consumeDateBasedAiCommentFallbackIfNeeded();

            print('[boot] resumed didDateFallbackNavigate=$didDateFallbackNavigate');
          }
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ManagedProductScope.of(context)?.platform.theme ?? AppThemeController.instance;
    final app = ListenableBuilder(
      listenable: theme,
      builder: (context, child) => MaterialApp(
      navigatorKey: widget.navigatorKey,


      debugShowCheckedModeBanner: false,

      // locale:

      //✅⬇️ 🔧 開発中のみ英語強制（本番前に必ずコメントアウト/削除）
      //locale: const Locale('en'),
      //✅⬆️locale: const Locale('en'), // ← テストが終わったら固定は外す（端末/ユーザーに追従）
      // locale: null, // ← 端末言語に追従（デフォルト挙動）

      //✅⬇️ 🔧 開発中のみコメントアウト
     // locale: kDebugMode ? const Locale('en') : null,
      locale: null,

      //✅⬇️ 🔧 開発後コメントアウト外す
      // ↑ リリースでは null → 端末言語に従う


      onGenerateTitle: (context) => AppLocalizations.of(context)!.appTitle,

      theme: ThemeData(useMaterial3: true),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF181A1E),
      ),
      themeMode: theme.mode,

      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('ja'),
        Locale('en'),
      ],


      routes: {
        '/': (_) => ManagedProductScope.of(context) != null && widget.managedData == null
            ? const _ManagedStartupUnavailable() : const HomeScreen(csvData: []),
        if (ManagedProductScope.of(context) == null || widget.managedData != null) ...{
        '/nav': (_) => const NavigationScreen(csvData: []),
        if (ManagedProductScope.of(context) != null) ...{
          '/managed-input': (_) => const ManualInputView(csvData: null, selectedRow: null),
          '/managed-tips': (_) => const TipsScreen(),
        },
        '/history': (_) => AiCommentHistoryScreen(aiHistoryReader: widget.managedData?.reader),
        '/data-migration': (_) => const DataMigrationScreen(),

    // Debug screen
    '/debug/notification_test': (_) => const NotificationTestScreen(),
        },
    },

      initialRoute: '/',
      ),
    );
    final managed = widget.managedData;
    return managed == null ? app : ManagedAppScope(data: managed, child: app);
  }



}

/// 既存：朝/夕の時刻（SharedPreferences に保存済み）でリマインダーを再設定
/// 🔧 修正版：通知権限がない場合は何もせず、例外も飲み込んでアプリは普通に起動させる
Future<void> _rescheduleMorningEvening() async {
  // 1) まず通知権限の有無を確認（ダイアログは出さない）
  try {
    final allowed = await AwesomeNotifications().isNotificationAllowed();
    if (!allowed) {
      debugPrint('[notif] permission not allowed, skip morning/evening schedule');
      return; // 権限なければ何もしないで終了
    }
  } catch (e) {
    debugPrint('[notif] error while checking permission: $e');
    return; // ここでコケてもアプリ本体は起動させたいので終了
  }

  // 2) ここから先は、権限がある場合だけ実行
  final prefs = await SharedPreferences.getInstance();
  final int? morningHour = prefs.getInt('morning_hour');
  final int? morningMinute = prefs.getInt('morning_minute');
  final int? eveningHour = prefs.getInt('evening_hour');
  final int? eveningMinute = prefs.getInt('evening_minute');

  // 朝の通知
  if (morningHour != null && morningMinute != null) {
    try {
      await AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: 1,
          channelKey: 'basic_channel',
          title: 'おはようございます☀️',
          body: '今日の記録✏️を始めましょう',
          actionType: ActionType.Default,
          payload: {'route': '/'},
        ),
        schedule: NotificationCalendar(
          hour: morningHour,
          minute: morningMinute,
          second: 0,
          repeats: true,
        ),
      );
    } catch (e) {
      debugPrint('[notif] failed to schedule morning notification: $e');
    }
  }

  // 夜の通知
  if (eveningHour != null && eveningMinute != null) {
    try {
      await AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: 2,
          channelKey: 'basic_channel',
          title: '今日も1日お疲れ様でした🌙',
          body: '気持ちを整えるヒント💡をチェックしてみませんか？',
          actionType: ActionType.Default,
          payload: {'route': '/'},
        ),
        schedule: NotificationCalendar(
          hour: eveningHour,
          minute: eveningMinute,
          second: 0,
          repeats: true,
        ),
      );
    } catch (e) {
      debugPrint('[notif] failed to schedule evening notification: $e');
    }
  }
}

