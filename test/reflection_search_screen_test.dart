import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/models/reflection_record.dart';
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
