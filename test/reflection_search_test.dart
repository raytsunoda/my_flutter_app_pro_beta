import 'package:flutter_test/flutter_test.dart';

import '../lib/models/reflection_record.dart';
import '../lib/services/reflection_search_service.dart';

void main() {
  const service = ReflectionSearchService();

  final records = [
    ReflectionRecord(
      id: '1',
      date: DateTime(2026, 11, 28),
      source: ReflectionSource.gratitude,
      text: '友人とゴルフを楽しんだ',
      gratitudeNumber: 1,
      happinessScore: 85,
    ),
    ReflectionRecord(
      id: '2',
      date: DateTime(2026, 11, 27),
      source: ReflectionSource.memo,
      text: '友人と食事をした',
    ),
    ReflectionRecord(
      id: '3',
      date: DateTime(2026, 10, 15),
      source: ReflectionSource.aiDaily,
      text: 'ゴルフを楽しむ時間を大切に',
    ),
    ReflectionRecord(
      id: '4',
      date: DateTime(2026, 9, 1),
      source: ReflectionSource.favoriteWord,
      text: 'Enjoy Your Life',
    ),
  ];

  group('Reflection keyword search', () {
    test('Single Japanese keyword', () {
      final result = service.search(records: records, query: '友人');

      expect(result.map((r) => r.id), ['1', '2']);
    });

    test('AND search', () {
      final result = service.search(records: records, query: '友人 ゴルフ');

      expect(result.map((r) => r.id), ['1']);
    });

    test('OR search', () {
      final result = service.search(
        records: records,
        query: '友人 ゴルフ',
        mode: ReflectionSearchMode.or,
      );

      expect(result.map((r) => r.id), ['1', '2', '3']);
    });

    test('Full-width and repeated spaces', () {
      final result = service.search(records: records, query: '  友人　　ゴルフ  ');

      expect(result.map((r) => r.id), ['1']);
    });

    test('English case insensitive', () {
      final result = service.search(records: records, query: 'ENJOY life');

      expect(result.map((r) => r.id), ['4']);
    });

    test('Empty query', () {
      expect(service.search(records: records, query: ' 　'), isEmpty);
    });

    test('No matching record', () {
      expect(service.search(records: records, query: '存在しない言葉'), isEmpty);
    });

    test('Duplicate keywords', () {
      expect(service.tokenize('友人 友人　友人'), ['友人']);
    });

    test('Source filter', () {
      final result = service.search(
        records: records,
        query: '友人',
        sources: {ReflectionSource.memo},
      );

      expect(result.map((r) => r.id), ['2']);
    });

    test('Inclusive date range', () {
      final result = service.search(
        records: records,
        query: '友人',
        from: DateTime(2026, 11, 27, 23, 59),
        to: DateTime(2026, 11, 27),
      );

      expect(result.map((r) => r.id), ['2']);
    });

    test('Newest first', () {
      final result = service.search(records: records.reversed, query: '友人');

      expect(result.map((r) => r.id), ['1', '2']);
    });

    test('Identical records on same date are deduplicated', () {
      final result = service.search(
        records: [...records, records.first],
        query: '友人',
      );

      expect(result.length, 2);
    });

    test('Same text on different dates is preserved', () {
      final result = service.search(
        records: [
          records.first,
          ReflectionRecord(
            id: '5',
            date: DateTime(2026, 11, 29),
            source: ReflectionSource.gratitude,
            text: records.first.text,
          ),
        ],
        query: '友人',
      );

      expect(result.map((r) => r.id), ['5', '1']);
    });

    test('AND does not combine separate records', () {
      final result = service.search(
        records: [
          ReflectionRecord(
            id: 'a',
            date: DateTime(2026, 11, 28),
            source: ReflectionSource.gratitude,
            text: '友人',
          ),
          ReflectionRecord(
            id: 'b',
            date: DateTime(2026, 11, 28),
            source: ReflectionSource.memo,
            text: 'ゴルフ',
          ),
        ],
        query: '友人 ゴルフ',
      );

      expect(result, isEmpty);
    });

    test('Special characters are literal search terms', () {
      final result = service.search(
        records: [
          ReflectionRecord(
            id: 'special',
            date: DateTime(2026, 11, 28),
            source: ReflectionSource.memo,
            text: 'C++ (test) [sample]',
          ),
        ],
        query: 'C++ [sample]',
      );

      expect(result.length, 1);
    });
  });
}
