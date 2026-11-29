import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/screens/period_charts_screen.dart';
import 'package:my_flutter_app_pro/ui/app_theme_colors.dart';
import 'package:my_flutter_app_pro/widgets/radar_chart_widget.dart';

double contrast(Color a, Color b) {
  final x = a.computeLuminance();
  final y = b.computeLuminance();
  return x > y ? (x + 0.05) / (y + 0.05) : (y + 0.05) / (x + 0.05);
}

Widget app(ThemeMode mode, Widget home) => MaterialApp(
      theme: ThemeData(useMaterial3: true),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF181A1E),
      ),
      themeMode: mode,
      locale: const Locale('ja'),
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('ja'), Locale('en')],
      home: home,
    );

void main() {
  testWidgets('all tip stages have readable dark text and links', (tester) async {
    await tester.pumpWidget(app(
      ThemeMode.dark,
      Builder(builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        for (final step in [0, 1, 2, 3]) {
          final background = AppThemeColors.tipCard(context, step);
          expect(contrast(scheme.onSurface, background), greaterThanOrEqualTo(4.5));
          expect(contrast(scheme.onSurfaceVariant, background), greaterThanOrEqualTo(4.5));
          expect(contrast(Colors.teal.shade200, background), greaterThanOrEqualTo(4.5));
        }
        return const SizedBox.shrink();
      }),
    ));
  });

  testWidgets('light tip backgrounds keep their original colors', (tester) async {
    await tester.pumpWidget(app(
      ThemeMode.light,
      Builder(builder: (context) {
        expect(AppThemeColors.tipCard(context, 0), Colors.red.shade100);
        expect(AppThemeColors.tipCard(context, 1), Colors.blue.shade100);
        expect(AppThemeColors.tipCard(context, 2), Colors.green.shade100);
        expect(AppThemeColors.tipCard(context, 3), Colors.grey.shade200);
        return const SizedBox.shrink();
      }),
    ));
  });

  testWidgets('AI comment card changes background and title together', (tester) async {
    Widget cardApp(ThemeMode mode) => app(
          mode,
          Scaffold(body: aiCard('AI title', 'Saved comment')),
        );
    Color background() {
      final container = tester.widgetList<Container>(find.byType(Container)).firstWhere(
            (widget) => widget.decoration is BoxDecoration &&
                widget.margin == const EdgeInsets.symmetric(vertical: 8),
          );
      return (container.decoration! as BoxDecoration).color!;
    }
    Color title() => tester.widget<Text>(find.text('AI title')).style!.color!;

    await tester.pumpWidget(cardApp(ThemeMode.light));
    await tester.pumpAndSettle();
    expect(background(), const Color(0xFFF5F7FB));
    expect(title(), const Color(0xFF333333));
    await tester.pumpWidget(cardApp(ThemeMode.dark));
    await tester.pumpAndSettle();
    expect(background(), isNot(const Color(0xFFF5F7FB)));
    expect(contrast(title(), background()), greaterThanOrEqualTo(4.5));
    expect(find.text('Saved comment'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final period in PeriodKind.values) {
    testWidgets('$period chart heading follows the selected theme', (tester) async {
      Widget chartApp(ThemeMode mode) => app(
            mode,
            PeriodChartsScreen(csvData: const [], period: period),
          );
      await tester.pumpWidget(chartApp(ThemeMode.dark));
      await tester.pump(const Duration(milliseconds: 500));
      final context = tester.element(find.byType(PeriodChartsScreen));
      final label = AppLocalizations.of(context)!.chartHappinessLevel;
      final heading = tester.widget<Text>(find.text(label));
      final theme = Theme.of(context);
      expect(heading.style!.color, theme.colorScheme.onSurface);
      expect(contrast(heading.style!.color!, theme.scaffoldBackgroundColor),
          greaterThanOrEqualTo(4.5));
      await tester.pumpWidget(chartApp(ThemeMode.light));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<Text>(find.text(label)).style!.color, Colors.black87);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('radar grid repaints with a visible color when theme changes', (tester) async {
    const radarKey = ValueKey('radar');
    const radar = RadarChartWidget(
      key: radarKey,
      labels: ['Sleep', 'Thanks', 'Walk', 'Stretch'],
      scores: [50, 67, 0, 100],
    );
    CustomPainter painter() => tester.widget<CustomPaint>(
          find.descendant(of: find.byKey(radarKey), matching: find.byType(CustomPaint)),
        ).painter!;
    await tester.pumpWidget(app(ThemeMode.light, const Scaffold(body: Center(child: radar))));
    await tester.pumpAndSettle();
    expect((Canvas canvas) => painter().paint(canvas, const Size(320, 320)), paints..path(color: Colors.black.withValues(alpha: 0.15)));
    await tester.pumpWidget(app(ThemeMode.dark, const Scaffold(body: Center(child: radar))));
    await tester.pumpAndSettle();
    final scheme = Theme.of(tester.element(find.byKey(radarKey))).colorScheme;
    expect((Canvas canvas) => painter().paint(canvas, const Size(320, 320)), paints..path(color: scheme.outline));
    expect(tester.takeException(), isNull);
  });
}
