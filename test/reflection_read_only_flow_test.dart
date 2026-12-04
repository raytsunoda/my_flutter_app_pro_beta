import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:my_flutter_app_pro/widgets/donut_chart.dart';
import 'package:my_flutter_app_pro/widgets/radar_chart_widget.dart';

import 'support/reflection_test_support.dart';

const dailyHeader = '日付,幸せ感レベル,感謝1,memo\n';

Future<void> openSearch(
  WidgetTester tester,
  Directory directory, {
  DateTime? referenceDate,
}) async {
  await tester.binding.setSurfaceSize(const Size(800, 1100));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.runAsync(
    () => tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ReflectionSearchScreen(
          repository: ReflectionRepository(documentsDirectory: directory),
          now: () => referenceDate ?? DateTime(2025, 1, 31),
        ),
      ),
    ),
  );
  await pumpUntilVisible(tester, find.text('Reconnect with your own words.'));
  await tester.pumpAndSettle();
}

void writeFixture(Directory directory, String name, String text) {
  File('${directory.path}/$name')
    ..writeAsStringSync(text)
    ..setLastModifiedSync(DateTime.utc(2000, 1, 1));
}

Finder get searchField => find.byType(TextField);

Finder get openGraph => find.text('View 1-day graph');

Finder resultBody(String original) => find.byWidgetPredicate(
  (widget) =>
      widget is SelectableText && widget.textSpan?.toPlainText() == original,
);

Map<String, Map<String, Object>> snapshot(Directory directory) {
  return {
    for (final entry in directory.listSync())
      entry.path: {
        'type': FileSystemEntity.typeSync(entry.path, followLinks: false),
        'bytes': File(entry.path).readAsBytesSync(),
        'modified': entry.statSync().modified,
      },
  };
}

Future<void> selectFilter(
  WidgetTester tester,
  String current,
  String choice,
) async {
  final dropdowns = find.byWidgetPredicate(
    (widget) => widget is DropdownButton,
  );
  await tester.tap(find.descendant(of: dropdowns, matching: find.text(current)));
  await tester.pumpAndSettle();
  await tester.tap(find.text(choice).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Viewing another saved day leaves every fixture unchanged', (
    tester,
  ) async {
    final directory = reflectionTestDirectory();
    writeFixture(
      directory,
      ReflectionRepository.dailyFile,
      dailyHeader +
          '2023-2-9,82,First gratitude,match first day\n'
              '2023/02/10,67,Second gratitude,second day memo\n',
    );
    writeFixture(
      directory,
      ReflectionRepository.aiFile,
      'date,type,comment\n'
      '2023/02/09,daily,Saved first comment\n'
      '2023/02/10,daily,Saved second comment\n',
    );
    writeFixture(directory, 'ai_comment_log_backup.csv', 'existing AI backup');
    writeFixture(
      directory,
      'ai_comment_log_backup_prev.csv',
      'prior AI backup',
    );
    writeFixture(
      directory,
      '${ReflectionRepository.dailyFile}.bak',
      'daily backup',
    );
    writeFixture(directory, ReflectionRepository.favoriteFile, 'date,text\n');
    final before = snapshot(directory);
    final documentLookups = mockDocumentsDirectory(tester, directory);
    var httpClientCreations = 0;

    await HttpOverrides.runZoned(
      () async {
        await openSearch(tester, directory);
        await selectFilter(tester, 'All sources', 'Notes');
        await tester.tap(find.text('Any (OR)'));
        await tester.enterText(searchField, 'match absent');
        await tester.pumpAndSettle();
        expect(find.text('1 result'), findsOneWidget);

        await tester.tap(openGraph);
        await tester.pumpAndSettle();
        expect(find.byType(OneDayView), findsOneWidget);
        expect(find.text('2023/02/09'), findsOneWidget);
        expect(find.text('Saved first comment'), findsOneWidget);
        expect(
          tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
          82,
        );

        await tester.tap(find.text('2023/02/09'));
        await tester.pumpAndSettle();
        final picker = find.byType(DatePickerDialog);
        await tester.tap(
          find.descendant(of: picker, matching: find.text('10')),
        );
        await tester.tap(
          find.descendant(of: picker, matching: find.text('OK')),
        );
        await tester.pumpAndSettle();
        expect(find.text('2023/02/10'), findsOneWidget);
        expect(
          tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
          67,
        );
        expect(find.text('1. Second gratitude'), findsOneWidget);
        expect(find.text('second day memo'), findsOneWidget);
        expect(find.text('Saved second comment'), findsOneWidget);
        expect(find.text('Saved first comment'), findsNothing);

        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
        expect(find.text('match absent'), findsOneWidget);
        expect(find.text('Notes'), findsOneWidget);
        expect(find.text('All time'), findsOneWidget);
        expect(find.text('1 result'), findsOneWidget);
        expect(resultBody('match first day'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      createHttpClient: (_) {
        httpClientCreations++;
        throw StateError('HTTP is prohibited in the read-only flow');
      },
    );

    // The real repository uses the supplied directory. The legacy AI log
    // reader would always resolve the platform documents directory first.
    expect(documentLookups, isEmpty);
    expect(httpClientCreations, 0);
    expect(snapshot(directory), before);
  });

  testWidgets(
    'Duplicate dates open the matching CSV row until the date changes',
    (tester) async {
      final directory = reflectionTestDirectory();
      writeFixture(
        directory,
        ReflectionRepository.dailyFile,
        '日付,幸せ感レベル,睡眠の質,ウォーキング時間,ストレッチ時間,感謝1,感謝2,感謝3,memo\n'
        '2023/02/09,82,80,90,30,First gratitude,,,first duplicate\n'
        'invalid,99,99,99,99,Invalid gratitude,,,invalid memo\n'
        '2023-2-9,67,40,45,15,Second gratitude,Third gratitude,Fourth gratitude,second duplicate\n'
        '2023/02/10,71,10,0,0,Other gratitude,,,other memo\n',
      );
      writeFixture(
        directory,
        ReflectionRepository.aiFile,
        'date,type,comment\n'
        '2023/02/09,daily,Default duplicate-day comment\n'
        '2023-02-09,daily,Selected duplicate-day comment\n'
        '2023/02/10,daily,Other day comment\n',
      );
      writeFixture(directory, 'ai_comment_log_backup.csv', 'existing backup');
      writeFixture(
        directory,
        'ai_comment_log_backup_prev.csv',
        'previous backup',
      );
      writeFixture(
        directory,
        '${ReflectionRepository.dailyFile}.bak',
        'daily backup',
      );
      final before = snapshot(directory);
      final documentLookups = mockDocumentsDirectory(tester, directory);
      var httpClientCreations = 0;

      Future<void> openResult(String text) async {
        final card = find.ancestor(
          of: resultBody(text),
          matching: find.byType(Card),
        );
        final button = find.descendant(of: card, matching: openGraph);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      Future<void> backToSearch() async {
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
      }

      Future<void> pickDay(String currentDate, String day) async {
        await tester.tap(find.text(currentDate));
        await tester.pumpAndSettle();
        final picker = find.byType(DatePickerDialog);
        await tester.tap(find.descendant(of: picker, matching: find.text(day)));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(of: picker, matching: find.text('OK')),
        );
        await tester.pumpAndSettle();
      }

      void expectGraph(double score, List<double> radar, String memo) {
        expect(
          tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
          score,
        );
        expect(
          tester.widget<RadarChartWidget>(find.byType(RadarChartWidget)).scores,
          radar,
        );
        expect(find.text(memo), findsOneWidget);
      }

      await HttpOverrides.runZoned(
        () async {
          await openSearch(tester, directory);
          await selectFilter(tester, 'All sources', 'Notes');
          await tester.enterText(searchField, 'duplicate');
          await tester.pumpAndSettle();
          expect(find.text('2 results'), findsOneWidget);

          await openResult('first duplicate');
          expect(find.text('2023/02/09'), findsOneWidget);
          expectGraph(82, [80, 34, 100, 100], 'first duplicate');
          expect(find.text('1. First gratitude'), findsOneWidget);
          expect(find.text('Default duplicate-day comment'), findsOneWidget);
          await backToSearch();

          await openResult('second duplicate');
          expect(find.text('2023/02/09'), findsOneWidget);
          expectGraph(67, [40, 100, 50, 50], 'second duplicate');
          expect(find.text('1. Second gratitude'), findsOneWidget);
          expect(find.text('2. Third gratitude'), findsOneWidget);
          expect(find.text('3. Fourth gratitude'), findsOneWidget);
          expect(find.text('first duplicate'), findsNothing);
          expect(find.text('Default duplicate-day comment'), findsOneWidget);

          await tester.tap(find.text('2023/02/09'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expectGraph(67, [40, 100, 50, 50], 'second duplicate');
          await pickDay('2023/02/09', '9');
          expectGraph(67, [40, 100, 50, 50], 'second duplicate');

          await pickDay('2023/02/09', '10');
          expectGraph(71, [10, 34, 0, 0], 'other memo');
          expect(find.text('Other day comment'), findsOneWidget);
          await pickDay('2023/02/10', '9');
          expectGraph(82, [80, 34, 100, 100], 'first duplicate');
          expect(find.text('Default duplicate-day comment'), findsOneWidget);

          await backToSearch();
          expect(find.text('duplicate'), findsOneWidget);
          expect(find.text('Notes'), findsOneWidget);
          expect(find.text('2 results'), findsOneWidget);
          await openResult('second duplicate');
          expectGraph(67, [40, 100, 50, 50], 'second duplicate');
          await backToSearch();

          await selectFilter(tester, 'Notes', 'Gratitude');
          await tester.enterText(searchField, 'fourth');
          await tester.pumpAndSettle();
          await openResult('Fourth gratitude');
          expectGraph(67, [40, 100, 50, 50], 'second duplicate');
          await backToSearch();

          await selectFilter(tester, 'Gratitude', 'AI comments');
          await tester.enterText(searchField, 'selected');
          await tester.pumpAndSettle();
          await openResult('Selected duplicate-day comment');
          expectGraph(82, [80, 34, 100, 100], 'first duplicate');
          expect(find.text('Selected duplicate-day comment'), findsOneWidget);
          expect(find.text('Default duplicate-day comment'), findsNothing);
        },
        createHttpClient: (_) {
          httpClientCreations++;
          throw StateError('HTTP is prohibited in the read-only flow');
        },
      );

      expect(documentLookups, isEmpty);
      expect(httpClientCreations, 0);
      expect(snapshot(directory), before);
    },
  );

  testWidgets(
    'A matched gratitude row keeps its empty memo and existing deduplication',
    (tester) async {
      final directory = reflectionTestDirectory();
      writeFixture(
        directory,
        ReflectionRepository.dailyFile,
        dailyHeader +
            '2023/02/09,82,Shared gratitude,first memo\n'
                '2023-02-09,67,Shared gratitude,second memo\n'
                '2023-2-9,55,Unique gratitude,\n',
      );
      await openSearch(tester, directory);
      await tester.enterText(searchField, 'shared gratitude');
      await tester.pumpAndSettle();
      expect(find.text('1 result'), findsOneWidget);
      await tester.tap(openGraph);
      await tester.pumpAndSettle();
      expect(find.text('first memo'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      await tester.enterText(searchField, 'unique gratitude');
      await tester.pumpAndSettle();
      await tester.tap(openGraph);
      await tester.pumpAndSettle();
      expect(find.text('1. Unique gratitude'), findsOneWidget);
      expect(find.text('No memo for this day'), findsOneWidget);
      expect(find.text('first memo'), findsNothing);
    },
  );

  testWidgets('All time and fixed calendar presets include their boundaries', (
    tester,
  ) async {
    final directory = reflectionTestDirectory();
    writeFixture(
      directory,
      ReflectionRepository.dailyFile,
      dailyHeader +
          '2023/01/31,10,,match oldest\n'
              '2024/01/30,20,,match before year\n'
              '2024/01/31,30,,match year\n'
              '2024/10/30,40,,match before three months\n'
              '2024/10/31,50,,match three months\n'
              '2024/12/30,60,,match before month\n'
              '2024/12/31,70,,match month\n'
              '2025/01/31,80,,match through today\n'
              '2025/02/01,90,,match future\n',
    );
    await openSearch(tester, directory);
    await tester.enterText(searchField, 'match');
    await tester.pumpAndSettle();
    expect(find.text('9 results'), findsOneWidget);
    await tester.enterText(searchField, 'oldest');
    await tester.pumpAndSettle();
    expect(resultBody('match oldest'), findsOneWidget);
    await tester.enterText(searchField, 'match');
    await tester.pumpAndSettle();

    await selectFilter(tester, 'All time', 'Past month');
    expect(find.text('2 results'), findsOneWidget);
    expect(resultBody('match month'), findsOneWidget);
    expect(resultBody('match through today'), findsOneWidget);
    expect(resultBody('match before month'), findsNothing);
    expect(resultBody('match future'), findsNothing);
    await selectFilter(tester, 'Past month', 'Past 3 months');
    expect(find.text('4 results'), findsOneWidget);
    await selectFilter(tester, 'Past 3 months', 'Past year');
    expect(find.text('6 results'), findsOneWidget);
  });

  testWidgets(
    'Combined filters highlight overlapping terms without changing text',
    (tester) async {
      final directory = reflectionTestDirectory();
      const original = '  幸せ感 Happy, HAPPINESS!  ';
      writeFixture(
        directory,
        ReflectionRepository.dailyFile,
        dailyHeader +
            '2025/01/30,82,,"${original}"\n'
                '2025/01/29,81,,Happy only\n'
                '2025/01/28,80,幸せ感 Happy,excluded source\n'
                '2023/02/09,60,,幸せ感 Happy outside range\n',
      );
      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await openSearch(tester, directory);
      await selectFilter(tester, 'All sources', 'Notes');
      await selectFilter(tester, 'All time', 'Past month');
      await tester.enterText(searchField, '幸せ 幸せ感 hap happy happiness');
      await tester.pumpAndSettle();
      // AND matches all terms within one record, even when terms overlap.
      expect(find.text('1 result'), findsOneWidget);
      final body = resultBody(original);
      final spans = tester.widget<SelectableText>(body).textSpan!.children!;
      expect(
        spans
            .whereType<TextSpan>()
            .where((span) => span.style?.backgroundColor != null)
            .map((span) => span.text),
        ['幸せ感', 'Happy', 'HAPPINESS'],
      );
      final card = find.ancestor(of: body, matching: find.byType(Card));
      await tester.tap(
        find.descendant(of: card, matching: find.byTooltip('Copy')),
      );
      await tester.pumpAndSettle();
      expect(copied, [original]);

      await tester.tap(find.text('Any (OR)'));
      await tester.pumpAndSettle();
      expect(find.text('2 results'), findsOneWidget);
      expect(resultBody('Happy only'), findsOneWidget);
      expect(resultBody('幸せ感 Happy outside range'), findsNothing);
      expect(resultBody('幸せ感 Happy'), findsNothing);
    },
  );

  testWidgets('Past month clamps March 31 to the end of February', (
    tester,
  ) async {
    final directory = reflectionTestDirectory();
    writeFixture(
      directory,
      ReflectionRepository.dailyFile,
      dailyHeader +
          '2025/02/27,40,,match before boundary\n'
              '2025/02/28,60,,match at boundary\n'
              '2025/03/31,80,,match at end\n',
    );
    await openSearch(tester, directory, referenceDate: DateTime(2025, 3, 31));
    await tester.enterText(searchField, 'match');
    await tester.pumpAndSettle();
    await selectFilter(tester, 'All time', 'Past month');

    expect(find.text('2 results'), findsOneWidget);
    expect(resultBody('match before boundary'), findsNothing);
    expect(resultBody('match at boundary'), findsOneWidget);
    expect(resultBody('match at end'), findsOneWidget);
  });
}
