import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/home_screen.dart';
import 'package:my_flutter_app_pro/screens/navigation_screen.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/reflection_test_support.dart';

void main() {
  // Avoid the native billing registration used on Android/iOS/macOS.
  testWidgets(
    'Home opens the menu and reflection search and returns',
    (tester) async {
      final directory = reflectionTestDirectory();
      File(
        '${directory.path}/${ReflectionRepository.dailyFile}',
      ).writeAsStringSync('日付,幸せ感レベル,感謝1,memo\n2023/02/09,82,,fixture note\n');
      final directoryCalls = mockDocumentsDirectory(tester, directory);
      SharedPreferences.setMockInitialValues({'dismiss_pro_banner': true});
      PackageInfo.setMockInitialValues(
        appName: 'Happiness Navi Pro AI',
        packageName: 'my_flutter_app_pro',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );

      // Mount real screens without invoking main() or MyApp's startup services.
      await tester.runAsync(
        () => tester.pumpWidget(
          const MaterialApp(
            locale: Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: HomeScreen(csvData: []),
          ),
        ),
      );
      await pumpUntilVisible(tester, find.text('v1.0.0 (1)'));
      expect(find.text('Happiness Navi Pro AI'), findsOneWidget);
      expect(directoryCalls, isEmpty);
      final menu = find.text('Start tracking and reflecting');
      await tester.ensureVisible(menu);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      expect(find.byType(NavigationScreen), findsOneWidget);

      final reflection = find.text('Rediscover Your Happiness');
      await tester.ensureVisible(reflection);
      await tester.tap(reflection);
      await tester.runAsync(() => tester.pump());
      await pumpUntilVisible(
        tester,
        find.text('Reconnect with your own words.'),
      );
      expect(find.byType(ReflectionSearchScreen), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'fixture');
      await tester.pumpAndSettle();
      expect(find.text('1 result'), findsOneWidget);
      expect(directoryCalls, ['getApplicationDocumentsDirectory']);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(NavigationScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
  );
}
