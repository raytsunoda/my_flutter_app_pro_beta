import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/quotes_screen.dart';
import 'package:my_flutter_app_pro/screens/tips_screen.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/legacy_import_service.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';

import 'support/reflection_test_support.dart';

final class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? value;

  @override
  Future<AiHistoryMarker?> read() async => value;

  @override
  Future<void> write(AiHistoryMarker marker) async => value = marker;
}

void main() {
  testWidgets(
    'CSV import, favorites, Tips and Gentle Words do not log personal data',
    (tester) async {
      final area = reflectionTestDirectory();
      final documentsCalls = mockDocumentsDirectory(
        tester,
        reflectionTestDirectory(),
      );
      final logs = <String>[];
      final oldDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) => logs.add(message ?? '');
      const day = '2024/03/09';
      const gratitude = 'SYNTHETIC_GRATITUDE_MARKER';
      const memo = 'SYNTHETIC_MEMO_MARKER';
      const favorite = 'SYNTHETIC_FAVORITE_MARKER';
      late ManagedAppData managed;
      Widget app(Widget body) => ManagedAppScope(
        data: managed,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: body,
        ),
      );
      try {
        await tester.runAsync(
          () => runZoned(
            () async {
              managed = await ManagedAppData.forTesting(
                directory: area,
                markers: _Markers(),
                now: () => DateTime(2024, 3, 10),
                isPro: () => false,
                pickCsv: () async => null,
                shareCsv: (_) async {},
                generate:
                    (_) async => fail('non-AI features must not generate'),
              );
              expect(await managed.start(), isTrue);
              final record = [day, ...List<String>.filled(16, '1'), memo];
              record[14] = gratitude;
              final raw = ManagedAppData.encodeDaily([
                CsvLoader.header,
                record,
              ]);
              final report = await LegacyImportService.importFromBytes(
                Uint8List.fromList(raw),
                managedDaily: managed.daily,
              );
              expect(report.inserted, 1);
              final rows = await managed.loadDaily();
              expect(rows.last, containsAll([day, gratitude, memo]));
              await CsvLoader.appendFavoriteWord(
                date: DateTime(2024, 3, 9),
                text: favorite,
                directory: area,
              );
              expect(
                (await CsvLoader.loadFavoriteWords(
                  directory: area,
                )).single['text'],
                favorite,
              );
              await tester.pumpWidget(app(const TipsScreen()));
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => logs.add(line),
            ),
          ),
        );
        await pumpUntilVisible(
          tester,
          find.descendant(
            of: find.byType(TipsScreen),
            matching: find.byType(ListView),
          ),
        );
        await tester.runAsync(
          () => tester.pumpWidget(app(const QuotesScreen())),
        );
        await pumpUntilVisible(
          tester,
          find.descendant(
            of: find.byType(QuotesScreen),
            matching: find.byType(ListView),
          ),
        );
      } finally {
        debugPrint = oldDebugPrint;
      }
      final output = logs.join('\n');
      for (final marker in [
        day,
        gratitude,
        memo,
        favorite,
        'isLowSleep=',
        'isLowMood=',
        'selected ids',
        'displayed tone',
        'sleepEase=',
      ]) {
        expect(output, isNot(contains(marker)));
      }
      expect(documentsCalls, isEmpty);
    },
  );
}
