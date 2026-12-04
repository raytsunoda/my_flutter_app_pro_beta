import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/models/reflection_record.dart';
import 'package:my_flutter_app_pro/screens/navigation_screen.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:my_flutter_app_pro/services/reflection_search_service.dart';
import 'package:my_flutter_app_pro/widgets/donut_chart.dart';

class _SnapshotRepository extends ReflectionRepository {
  final ReflectionLoadResult snapshot;

  const _SnapshotRepository(this.snapshot, {super.includeAi});

  @override
  Future<ReflectionLoadResult> load() async => snapshot;
}

class _PendingRepository extends ReflectionRepository {
  final result = Completer<ReflectionLoadResult>();

  @override
  Future<ReflectionLoadResult> load() => result.future;
}

Widget _app(
  ReflectionRepository repository, {
  Locale locale = const Locale('en'),
  void Function(BuildContext, ReflectionRecord)? onOpenDay,
}) {
  return MaterialApp(
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: ThemeData.dark(),
    home: ReflectionSearchScreen(repository: repository, onOpenDay: onOpenDay),
  );
}

Finder _card(String text) => find.ancestor(
  of: find.byWidgetPredicate(
    (widget) =>
        widget is SelectableText && widget.textSpan?.toPlainText() == text,
  ),
  matching: find.byType(Card),
);

void main() {
  final date = DateTime(2023, 2, 9);
  ReflectionRecord record(ReflectionSource source, String text, {int day = 9}) {
    return ReflectionRecord(
      id: text,
      date: DateTime(2023, 2, day),
      source: source,
      text: text,
    );
  }

  for (final locale in [const Locale('ja'), const Locale('en')]) {
    final ja = locale.languageCode == 'ja';
    final title = ja ? '幸せ感の再発見' : 'Rediscover Your Happiness';

    testWidgets('${locale.languageCode}: navigation long-press description', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NavigationScreen(csvData: []),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.text(title);
      await tester.ensureVisible(button);
      await tester.longPress(button);
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      final description =
          ja
              ? 'これまでに記録した感謝の言葉やメモ、AIコメントなどをキーワードで検索できます。過去の自分の言葉に触れ、幸せ感を再発見してみませんか。'
              : 'Search your past gratitude entries, notes, AI comments, and favorite words. Reconnect with your own words and rediscover your happiness.';
      expect(
        find.descendant(of: dialog, matching: find.text(description)),
        findsOneWidget,
      );
    });

    testWidgets(
      '${locale.languageCode}: search text, counts, formatting and copy',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 1100));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final original = '  記録 match, “本文”\nsecond line  ';
        final clipboard = <String>[];
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            clipboard.add((call.arguments as Map)['text'] as String);
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );

        final repository = _SnapshotRepository(
          ReflectionLoadResult(
            records: [
              record(ReflectionSource.memo, original),
              record(ReflectionSource.gratitude, 'match family', day: 10),
            ],
            failedSources: const [ReflectionRepository.favoriteFile],
          ),
          includeAi: false,
        );
        await tester.pumpWidget(_app(repository, locale: locale));
        await tester.pumpAndSettle();

        expect(find.text(title), findsOneWidget);
        expect(
          find.text(
            ja ? '振り返ることで、見えてくる幸せ感。' : 'Discover happiness through reflection.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            ja ? '過去の自分の言葉に、もう一度出会う。' : 'Reconnect with your own words.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            ja
                ? '思い浮かんだ言葉から、これまでの記録を振り返ってみましょう。'
                : 'Enter a keyword to explore your past reflections.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            ja
                ? '一部の記録を読み込めませんでした。読み込めた記録のみ表示します。'
                : 'Some records could not be loaded. Available records are shown.',
          ),
          findsOneWidget,
        );
        expect(find.text(ja ? 'すべて (AND)' : 'All (AND)'), findsOneWidget);
        expect(find.text(ja ? 'いずれか (OR)' : 'Any (OR)'), findsOneWidget);
        expect(find.text(ja ? '検索対象' : 'Search source'), findsOneWidget);
        expect(find.text(ja ? '検索期間' : 'Date range'), findsOneWidget);

        await tester.tap(find.text(ja ? 'すべて' : 'All sources'));
        await tester.pumpAndSettle();
        expect(find.text(ja ? 'AIコメント' : 'AI comments'), findsNothing);
        expect(find.text(ja ? '感謝の言葉' : 'Gratitude'), findsOneWidget);
        expect(find.text(ja ? 'メモ' : 'Notes'), findsOneWidget);
        expect(find.text(ja ? 'お気に入りの言葉' : 'Favorites'), findsOneWidget);
        await tester.tap(find.text(ja ? 'すべて' : 'All sources').last);
        await tester.pumpAndSettle();

        final field = find.byType(TextField);
        await tester.enterText(field, 'absent');
        await tester.pumpAndSettle();
        expect(find.text(ja ? '検索結果：0件' : '0 results'), findsOneWidget);
        expect(
          find.text(ja ? '該当する記録がありません' : 'No matching records'),
          findsOneWidget,
        );

        await tester.enterText(field, 'match second');
        await tester.pumpAndSettle();
        expect(find.text(ja ? '検索結果：1件' : '1 result'), findsOneWidget);
        final memo = _card(original);
        expect(memo, findsOneWidget);
        expect(
          find.descendant(
            of: memo,
            matching: find.text(ja ? '2023/02/09' : 'Feb 9, 2023'),
          ),
          findsOneWidget,
        );
        await tester.tap(
          find.descendant(
            of: memo,
            matching: find.byTooltip(ja ? 'コピー' : 'Copy'),
          ),
        );
        await tester.pumpAndSettle();
        expect(clipboard, [original]);
        expect(
          find.text(ja ? 'コピーしました' : 'Copied to clipboard'),
          findsOneWidget,
        );

        await tester.enterText(field, 'match');
        await tester.pumpAndSettle();
        expect(find.text(ja ? '検索結果：2件' : '2 results'), findsOneWidget);

        await tester.tap(find.text(ja ? '全期間' : 'All time'));
        await tester.pumpAndSettle();
        expect(find.text(ja ? '過去1か月' : 'Past month'), findsOneWidget);
        expect(find.text(ja ? '過去3か月' : 'Past 3 months'), findsOneWidget);
        expect(find.text(ja ? '過去1年' : 'Past year'), findsOneWidget);
        await tester.tap(find.text(ja ? '期間を指定' : 'Custom range'));
        await tester.pumpAndSettle();
        final picker = find.byType(DateRangePickerDialog);
        final material = MaterialLocalizations.of(tester.element(picker));
        await tester.tap(find.byTooltip(material.inputDateModeButtonLabel));
        await tester.pumpAndSettle();
        final dates = find.descendant(
          of: picker,
          matching: find.byType(TextField),
        );
        await tester.enterText(dates.at(0), material.formatCompactDate(date));
        await tester.enterText(
          dates.at(1),
          material.formatCompactDate(DateTime(2023, 2, 10)),
        );
        await tester.tap(
          find.descendant(
            of: picker,
            matching: find.text(material.okButtonLabel),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            ja ? '2023/02/09 – 2023/02/10' : 'Feb 9, 2023 – Feb 10, 2023',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      '${locale.languageCode}: loading semantics and full load error',
      (tester) async {
        final repository = _PendingRepository();
        await tester.pumpWidget(_app(repository, locale: locale));
        final label = ja ? '記録を読み込んでいます…' : 'Loading records…';
        expect(find.bySemanticsLabel(label), findsOneWidget);
        expect(find.text(label), findsNothing);
        repository.result.completeError(StateError('fixture load failed'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel(label), findsNothing);
        expect(
          find.text(ja ? '記録を読み込めませんでした' : 'Unable to load records'),
          findsOneWidget,
        );
        expect(
          find.text(ja ? '再読み込みをお試しください。' : 'Please try reloading.'),
          findsOneWidget,
        );
        expect(find.byTooltip(ja ? '再読み込み' : 'Reload'), findsOneWidget);
      },
    );
  }

  testWidgets('Daily AI match opens its graph and back restores search state', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repository = _SnapshotRepository(
      ReflectionLoadResult(
        records: [
          record(ReflectionSource.aiDaily, 'match 1 orphan', day: 10),
          record(ReflectionSource.aiDaily, 'match 2 default'),
          record(ReflectionSource.aiDaily, 'match 3 chosen'),
          record(ReflectionSource.aiWeekly, 'match 4 weekly'),
          record(ReflectionSource.aiMonthly, 'match 5 monthly'),
          record(ReflectionSource.favoriteWord, 'match 6 favorite'),
        ],
        failedSources: const [],
        csvData: const [
          {'日付': '2023/02/09', '幸せ感レベル': '82', 'memo': '', '感謝1': ''},
        ],
        savedAiDailyComments: const {'2023/02/09': 'match 2 default'},
      ),
    );

    await tester.pumpWidget(_app(repository));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'match absent');
    await tester.tap(find.text('Any (OR)'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('All sources'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI comments').last);
    await tester.pumpAndSettle();

    expect(find.text('5 results'), findsOneWidget);
    expect(
      find.descendant(
        of: _card('match 1 orphan'),
        matching: find.byType(TextButton),
      ),
      findsNothing,
    );
    final list = find.byType(ListView);
    final scrollable = find.descendant(
      of: list,
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    position.jumpTo(180);
    await tester.pumpAndSettle();
    final offset = position.pixels;
    expect(offset, greaterThan(0));

    final open = find.descendant(
      of: _card('match 3 chosen'),
      matching: find.text('View 1-day graph'),
    );
    await tester.tap(open);
    await tester.pumpAndSettle();

    final graph = tester.widget<OneDayView>(find.byType(OneDayView));
    expect(graph.selectedDate, date);
    expect(graph.csvData, repository.snapshot.csvData);
    expect(graph.savedAiDailyComments, {'2023/02/09': 'match 3 chosen'});
    expect(find.byType(DonutChart), findsOneWidget);
    expect(
      tester.widget<DonutChart>(find.byType(DonutChart)).happinessLevel,
      82,
    );
    expect(find.text('match 3 chosen'), findsOneWidget);
    expect(find.text("🌱  Today's note (shared with AI)"), findsOneWidget);

    await tester.tap(find.text('2023/02/09'));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(position.pixels, offset);
    expect(open.hitTestable(), findsOneWidget);
    for (final text in ['match 4 weekly', 'match 5 monthly']) {
      await tester.scrollUntilVisible(
        _card(text),
        120,
        scrollable: scrollable.first,
      );
      expect(
        find.descendant(
          of: _card(text),
          matching: find.text('View 1-day graph'),
        ),
        findsNothing,
      );
    }

    position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.text('match absent'), findsOneWidget);
    expect(find.text('AI comments'), findsOneWidget);
    expect(find.text('All time'), findsOneWidget);
    expect(find.text('5 results'), findsOneWidget);
    final mode = tester.widget<SegmentedButton<ReflectionSearchMode>>(
      find.byType(SegmentedButton<ReflectionSearchMode>),
    );
    expect(mode.selected, {ReflectionSearchMode.or});
    expect(tester.takeException(), isNull);
  });

  testWidgets('Japanese gratitude and memo can open without saved AI', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repository = _SnapshotRepository(
      ReflectionLoadResult(
        records: [
          record(ReflectionSource.gratitude, '感謝の記録'),
          record(ReflectionSource.memo, 'メモの記録'),
          record(ReflectionSource.favoriteWord, 'お気に入りの記録'),
        ],
        failedSources: const [],
        csvData: const [
          {'日付': '2023/02/09', '感謝1': '感謝の記録', 'memo': 'メモの記録'},
        ],
      ),
      includeAi: false,
    );
    await tester.pumpWidget(_app(repository, locale: const Locale('ja')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '記録');
    await tester.pumpAndSettle();

    expect(find.text('1日グラフを見る'), findsNWidgets(2));
    expect(_card('お気に入りの記録'), findsOneWidget);
    final open = find.descendant(
      of: _card('メモの記録'),
      matching: find.text('1日グラフを見る'),
    );
    await tester.tap(open);
    await tester.pumpAndSettle();

    final graphFinder = find.byType(OneDayView);
    expect(
      tester.widget<OneDayView>(graphFinder).savedAiDailyComments,
      isEmpty,
    );
    final context = tester.element(graphFinder);
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(find.text('🌱 今日のひとことメモ（AIと共有されます）'), findsOneWidget);
    expect(
      find.text(AppLocalizations.of(context)!.aiCommentMissing),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Existing onOpenDay callback still receives the selected record',
    (tester) async {
      final memo = record(ReflectionSource.memo, 'match note');
      final repository = _SnapshotRepository(
        ReflectionLoadResult(
          records: [memo],
          failedSources: const [],
          csvData: const [
            {'日付': '2023/02/09', 'memo': 'match note'},
          ],
        ),
      );
      ReflectionRecord? opened;
      await tester.pumpWidget(
        _app(repository, onOpenDay: (_, value) => opened = value),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'match');
      await tester.pumpAndSettle();
      final open = find.text('View 1-day graph');
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();

      expect(opened, same(memo));
      expect(find.byType(OneDayView), findsNothing);
    },
  );
}
