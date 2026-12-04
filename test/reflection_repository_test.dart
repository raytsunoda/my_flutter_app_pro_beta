import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../lib/models/reflection_record.dart';
import '../lib/services/reflection_repository.dart';

void main() {
  const dailyCsv =
      '日付,幸せ感レベル,感謝1,感謝2,感謝3,memo\n'
      '2026/11/28,85,友人に感謝,健康に感謝,,楽しい一日\n';

  const aiCsv =
      'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo\r\n'
      '2026/11/28,daily,今日も素敵な一日でした,85,,,,,,\r\n'
      '2026/11/29,weekly,充実した一週間でした,,,,,,,\r\n'
      '2026/11/30,monthly,穏やかな一か月でした,,,,,,,\r\n';

  const favoriteCsv =
      'createdAt,date,text\n'
      '2026-11-28T10:00:00,2026/11/28,小さな幸せを大切に\n';

  group('Daily CSV parsing', () {
    test('Gratitude and memo are extracted', () {
      final records = ReflectionRepository.parseDaily(dailyCsv);

      expect(records.length, 3);
      expect(records.first.text, '友人に感謝');
      expect(records.first.gratitudeNumber, 1);
      expect(records.first.happinessScore, 85);
      expect(records.last.source, ReflectionSource.memo);
    });

    test('English header aliases', () {
      final records = ReflectionRepository.parseDaily(
        'date,score,gratitude1,gratitude2,gratitude3,one_line_memo\n'
        '2026-11-28,80,Family,,,Good day\n',
      );

      expect(records.length, 2);
      expect(records.first.text, 'Family');
      expect(records.last.text, 'Good day');
    });

    test('UTF-8 BOM', () {
      final records = ReflectionRepository.parseDaily('\uFEFF$dailyCsv');

      expect(records.length, 3);
    });

    test('Old format without memo', () {
      final records = ReflectionRepository.parseDaily(
        '日付,幸せ感レベル,感謝1,感謝2,感謝3\n'
        '2026/11/28,80,健康に感謝,,\n',
      );

      expect(records.length, 1);
    });

    test('Invalid calendar date is ignored', () {
      final records = ReflectionRepository.parseDaily(
        '日付,感謝1\n'
        '2026/02/30,無効な日付\n'
        '2026/02/28,有効な日付\n',
      );

      expect(records.length, 1);
      expect(records.first.text, '有効な日付');
    });

    test('Blank text is ignored', () {
      final records = ReflectionRepository.parseDaily(
        '日付,感謝1,memo\n'
        '2026/11/28, ,\n',
      );

      expect(records, isEmpty);
    });

    test('Quoted commas and quotation marks', () {
      final records = ReflectionRepository.parseDaily(
        'date,memo\n'
        '2026/11/28,"Hello, ""friend"""\n',
      );

      expect(records.single.text, 'Hello, "friend"');
    });

    test('Multiline quoted text', () {
      final records = ReflectionRepository.parseDaily(
        'date,memo\n'
        '2026/11/28,"First line\nSecond line"\n',
      );

      expect(records.single.text, 'First line\nSecond line');
    });

    test('Numeric-looking text is preserved', () {
      final records = ReflectionRepository.parseDaily(
        'date,memo\n'
        '2026/11/28,00123\n',
      );

      expect(records.single.text, '00123');
    });

    test('Missing required header is reported', () {
      expect(
        () => ReflectionRepository.parseDaily('unknown\nvalue\n'),
        throwsFormatException,
      );
    });
  });

  group('AI CSV parsing', () {
    test('Daily weekly and monthly with CRLF', () {
      final records = ReflectionRepository.parseAi(aiCsv);

      expect(records.length, 3);
      expect(records.map((r) => r.source), [
        ReflectionSource.aiDaily,
        ReflectionSource.aiWeekly,
        ReflectionSource.aiMonthly,
      ]);
    });

    test('Unknown type and blank comment are ignored', () {
      final records = ReflectionRepository.parseAi(
        'date,type,comment\n'
        '2026/11/28,unknown,Unknown\n'
        '2026/11/28,daily,\n'
        '2026/11/28,DAILY,Valid\n',
      );

      expect(records.length, 1);
      expect(records.first.text, 'Valid');
    });

    test('Only comment is extracted', () {
      final records = ReflectionRepository.parseAi(
        'date,type,comment,gratitude1,memo\n'
        '2026/11/28,daily,AI本文,感謝の複製,メモの複製\n',
      );

      expect(records.single.text, 'AI本文');
    });
  });

  group('Favorite words CSV parsing', () {
    test('Favorite date and text', () {
      final records = ReflectionRepository.parseFavorites(favoriteCsv);

      expect(records.length, 1);
      expect(records.first.date, DateTime(2026, 11, 28));
      expect(records.first.source, ReflectionSource.favoriteWord);
    });

    test('Quoted favorite with comma', () {
      final records = ReflectionRepository.parseFavorites(
        'createdAt,date,text\n'
        '2026-11-28T10:00:00,2026/11/28,"Love, hope and joy"\n',
      );

      expect(records.single.text, 'Love, hope and joy');
    });
  });

  group('Read-only repository', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('reflection_test_');
    });

    tearDown(() async {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    });

    Future<File> writeFixture(String name, String content) {
      return File('${dir.path}/$name').writeAsString(content);
    }

    test('Missing files are not created', () async {
      final result = await ReflectionRepository(documentsDirectory: dir).load();

      expect(result.records, isEmpty);
      expect(result.failedSources, isEmpty);
      expect(await dir.list().toList(), isEmpty);
    });

    test('All sources load without changing file bytes', () async {
      final files = [
        await writeFixture(ReflectionRepository.dailyFile, dailyCsv),
        await writeFixture(ReflectionRepository.aiFile, aiCsv),
        await writeFixture(ReflectionRepository.favoriteFile, favoriteCsv),
      ];

      final before = [for (final file in files) await file.readAsBytes()];

      final result = await ReflectionRepository(documentsDirectory: dir).load();

      expect(result.records.length, 7);
      expect(result.failedSources, isEmpty);

      for (var i = 0; i < files.length; i++) {
        expect(await files[i].readAsBytes(), before[i]);
      }

      expect((await dir.list().toList()).length, 3);
    });

    test('Backup files are excluded', () async {
      await writeFixture('ai_comment_log_backup.csv', aiCsv);

      final result = await ReflectionRepository(documentsDirectory: dir).load();

      expect(result.records, isEmpty);
      expect((await dir.list().toList()).length, 1);
    });

    test('Plus mode excludes AI records', () async {
      await writeFixture(ReflectionRepository.dailyFile, dailyCsv);

      await writeFixture(ReflectionRepository.aiFile, aiCsv);

      await writeFixture(ReflectionRepository.favoriteFile, favoriteCsv);

      final result =
          await ReflectionRepository(
            documentsDirectory: dir,
            includeAi: false,
          ).load();

      expect(result.records.length, 4);
      expect(result.failedSources, isEmpty);
    });

    test('One failed source does not block other sources', () async {
      await writeFixture(
        ReflectionRepository.dailyFile,
        'invalid_header\ninvalid_value\n',
      );

      await writeFixture(ReflectionRepository.favoriteFile, favoriteCsv);

      final result = await ReflectionRepository(documentsDirectory: dir).load();

      expect(result.records.length, 1);
      expect(result.failedSources, [ReflectionRepository.dailyFile]);
    });

    test('Malformed quoted CSV is reported without repair', () async {
      const broken = 'date,memo\n2026/11/28,"unclosed';

      final file = await writeFixture(ReflectionRepository.dailyFile, broken);

      final result = await ReflectionRepository(documentsDirectory: dir).load();

      expect(result.failedSources, [ReflectionRepository.dailyFile]);
      expect(await file.readAsString(), broken);
    });
  });
}
