import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:my_flutter_app_pro/widgets/donut_chart.dart';

import 'support/reflection_test_support.dart';

void main() {
  testWidgets('Normal graph initializes with an existing comment', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('ja'),
        home: OneDayView(
          csvData: const [
            {'日付': '2024/02/09', '幸せ感レベル': '81', 'memo': '記録の本文'},
          ],
          selectedDate: DateTime(2024, 2, 9),
          initialAiDailyText: '保存直後のコメント',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('1日グラフ'), findsOneWidget);
    expect(find.text('保存直後のコメント'), findsOneWidget);
    expect(
      tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
      81,
    );
  });

  testWidgets('Normal graph loads saved comments once per selected day', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final directory = reflectionTestDirectory();
    final lookups = mockDocumentsDirectory(tester, directory);
    final log = StringBuffer('date,type,comment\n');
    for (var day = 1; day <= 10; day++) {
      log.writeln(
        '2024/02/${day.toString().padLeft(2, '0')},daily,Saved comment $day',
      );
    }
    File(
      '${directory.path}/${ReflectionRepository.aiFile}',
    ).writeAsStringSync(log.toString());

    Widget app(Locale locale) => MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: OneDayView(
        csvData: const [
          {'日付': '2024/02/09', '幸せ感レベル': '81'},
          {'日付': '2024/02/10', '幸せ感レベル': '72'},
        ],
        selectedDate: DateTime(2024, 2, 9),
      ),
    );

    await tester.runAsync(() => tester.pumpWidget(app(const Locale('en'))));
    await pumpUntilVisible(tester, find.text('Saved comment 9'));
    expect(find.text('1-Day Graph'), findsOneWidget);
    expect(lookups, hasLength(1));

    await tester.pumpWidget(app(const Locale('ja')));
    await tester.pumpAndSettle();
    expect(find.text('1日グラフ'), findsOneWidget);
    expect(find.text('Saved comment 9'), findsOneWidget);
    expect(lookups, hasLength(1));

    await tester.runAsync(() => tester.tap(find.text('2024/02/09')));
    await tester.pumpAndSettle();
    final picker = find.byType(DatePickerDialog);
    await tester.tap(find.descendant(of: picker, matching: find.text('10')));
    await tester.tap(find.descendant(of: picker, matching: find.text('OK')));
    await pumpUntilVisible(tester, find.text('Saved comment 10'));
    await tester.pumpAndSettle();
    expect(find.text('2024/02/10'), findsOneWidget);
    expect(
      tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
      72,
    );
    expect(lookups, hasLength(2));
    expect(tester.takeException(), isNull);
  });
}
