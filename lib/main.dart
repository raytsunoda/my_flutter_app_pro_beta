import 'services/managed_product_platform.dart';
// lib/main.dart
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'screens/home_screen.dart';
import 'screens/manual_input_view.dart';
import 'screens/tips_screen.dart';
import 'screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/data_migration_screen.dart'; // 追加

import 'services/managed_app_data.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'gen_l10n/app_localizations.dart';
import 'screens/navigation_screen.dart'; // ← NavigationScreen を使っているなら必須
import 'services/app_theme_controller.dart';



// 通知タップ遷移用のグローバル NavigatorKey（既にあれば重複不要）
final GlobalKey<NavigatorState> notificationNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(await buildManagedProductApp(navigatorKey: notificationNavigatorKey));
}

/// Claims the managed area before platform setup.
Future<Widget> buildManagedProductApp({
  required GlobalKey<NavigatorState> navigatorKey,
  Future<ManagedStartupResult> Function()? start,
  ManagedProductPlatform? injectedPlatform,
}) async {
  if (start != null && (!kDebugMode || injectedPlatform == null)) {
    throw ArgumentError('Synthetic startup requires an injected platform');
  }
  ManagedAppData? data;
  try {
    data = (await (start ?? ManagedAppData.forProduction)()).data;
  } catch (_) {
    debugPrint('[managed] startup_failed');
  }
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
  const MyApp({super.key, required this.navigatorKey, required this.managedData});
  final ManagedAppData managedData;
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
      await widget.managedData.start();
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
    if (state != AppLifecycleState.resumed || platform == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_managedNotifications(platform, initial: false));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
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
        '/': (_) => const HomeScreen(csvData: []),
        '/nav': (_) => const NavigationScreen(csvData: []),
        if (ManagedProductScope.of(context) != null) ...{
          '/managed-input': (_) => const ManualInputView(csvData: null, selectedRow: null),
          '/managed-tips': (_) => const TipsScreen(),
        },
        '/history': (_) => AiCommentHistoryScreen(aiHistoryReader: widget.managedData.reader),
        '/data-migration': (_) => const DataMigrationScreen(),
      },

      initialRoute: '/',
      ),
    );
    return ManagedAppScope(data: widget.managedData, child: app);
  }



}
