import 'dart:io';

import 'package:csv/csv.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';

import '../models/reflection_record.dart';
import '../utils/csv_loader.dart';
import 'ai_history_store.dart';
import 'data_file_boundary.dart';
import 'legacy_data_boundary.dart';

class ReflectionLoadResult {
  final List<ReflectionRecord> records;
  final List<String> failedSources;
  final List<Map<String, String>> csvData;
  final Map<String, String> savedAiDailyComments;
  final ManagedAiHistoryView? managedAiView;

  const ReflectionLoadResult({
    required this.records,
    required this.failedSources,
    this.csvData = const [],
    this.savedAiDailyComments = const {},
    this.managedAiView,
  });
}

class ReflectionRepository {
  final Directory? documentsDirectory;
  final bool includeAi;

  const ReflectionRepository({
    this.documentsDirectory,
    this.includeAi = true,
    ManagedAiHistoryReader? aiHistoryReader,
  }) : _aiHistoryReader = aiHistoryReader;

  final ManagedAiHistoryReader? _aiHistoryReader;
  ManagedAiHistoryReader? get aiHistoryReader =>
      includeAi ? _aiHistoryReader : null;

  bool canBindTo(Directory area, ManagedAiHistoryReader reader) =>
      runtimeType == ReflectionRepository &&
      (documentsDirectory == null || documentsDirectory!.path == area.path) &&
      (_aiHistoryReader == null || identical(_aiHistoryReader, reader));

  static const dailyFile = 'HappinessLevelDB1_v2.csv';
  static const aiFile = 'ai_comment_log.csv';
  static const favoriteFile = 'favorite_words.csv';
  static final _ymd = DateFormat('yyyy/MM/dd');

  Future<ReflectionLoadResult> load() async {
    final dir = documentsDirectory ?? await getApplicationDocumentsDirectory();

    final boundary = DataFileBoundary(dir);
    final records = <ReflectionRecord>[];
    final failedSources = <String>[];
    final csvData = <Map<String, String>>[];
    final savedAiDailyComments = <String, String>{};

    Future<void> readSource(
      String filename,
      List<ReflectionRecord> Function(String) parser,
    ) async {
      try {
        final file = boundary.file(filename);

        if (!await file.exists()) {
          return;
        }

        final content = await file.readAsString();
        records.addAll(parser(content));
      } catch (_) {
        failedSources.add(filename);
      }
    }

    await readSource(dailyFile, (content) => _parseDaily(content, csvData));

    final reader = aiHistoryReader;
    if (includeAi && reader == null) {
      if (await LegacyDataBoundary.managed(dir)) {
        failedSources.add(aiFile);
      } else {
        await readSource(aiFile, parseAi);
      }
    }
    await readSource(favoriteFile, parseFavorites);
    final managedView = await reader?.read();
    if (managedView != null) {
      if (managedView.available && reader!.isCurrent(managedView)) {
        records.addAll(managedAiRecords(managedView));
      } else {
        failedSources.add(aiFile);
      }
    }
    for (final record in records.where(
      (row) => row.source == ReflectionSource.aiDaily,
    )) {
      savedAiDailyComments.putIfAbsent(
        _ymd.format(record.date),
        () => record.text,
      );
    }

    return ReflectionLoadResult(
      records: List.unmodifiable(records),
      failedSources: List.unmodifiable(failedSources),
      csvData: List.unmodifiable(csvData),
      savedAiDailyComments: Map.unmodifiable(savedAiDailyComments),
      managedAiView: managedView,
    );
  }

  static List<List<dynamic>> _parseCsv(String content) {
    if (content.startsWith('\uFEFF')) {
      content = content.substring(1);
    }

    if (content.trim().isEmpty) {
      return [];
    }

    return const CsvToListConverter(
      eol: '\n',
      shouldParseNumbers: false,
      allowInvalid: false,
    ).convert(content.replaceAll('\r\n', '\n').replaceAll('\r', '\n'));
  }

  static DateTime? _parseDate(String value) {
    final match = RegExp(
      r'^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$',
    ).firstMatch(value.trim());

    if (match == null) {
      return null;
    }

    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);

    final date = DateTime(year, month, day);

    if (date.year != year || date.month != month || date.day != day) {
      return null;
    }

    return date;
  }

  static int _index(List<dynamic> header, List<String> aliases) {
    final names = aliases.map((e) => e.toLowerCase()).toSet();

    return header.indexWhere(
      (value) => names.contains(value.toString().trim().toLowerCase()),
    );
  }

  static int _requiredIndex(List<dynamic> header, List<String> aliases) {
    final index = _index(header, aliases);

    if (index < 0) {
      throw const FormatException('Required CSV column missing');
    }

    return index;
  }

  static String _cell(List<dynamic> row, int index) {
    if (index < 0 || index >= row.length) {
      return '';
    }

    return row[index].toString();
  }

  static List<ReflectionRecord> parseDaily(String content) =>
      _parseDaily(content, null);

  static List<ReflectionRecord> _parseDaily(
    String content,
    List<Map<String, String>>? csvData,
  ) {
    final rows = _parseCsv(content);

    if (rows.isEmpty) {
      return [];
    }

    final header = rows.first;

    final dateIndex = _requiredIndex(header, ['日付', 'date']);

    final scoreIndex = _index(header, ['幸せ感レベル', 'happiness_level', 'score']);

    final gratitudeIndices = [
      _index(header, ['感謝1', 'gratitude1']),
      _index(header, ['感謝2', 'gratitude2']),
      _index(header, ['感謝3', 'gratitude3']),
    ];

    final memoIndex = _index(header, [
      'memo',
      'メモ',
      'ひとことメモ',
      '今日のひとことメモ',
      'one_line_memo',
    ]);

    final graphIndices = {
      for (final entry in CsvLoader.dailyHeaderAliases.entries) entry.key: -1,
    };
    for (final entry in CsvLoader.dailyHeaderAliases.entries) {
      for (final alias in entry.value) {
        final index = _index(header, [alias]);
        if (index < 0) continue;
        graphIndices[entry.key] = index;
        break;
      }
    }
    // Keep the values shown in search when both old and new headers exist.
    if (scoreIndex >= 0) graphIndices['幸せ感レベル'] = scoreIndex;
    if (memoIndex >= 0) graphIndices['memo'] = memoIndex;
    for (var i = 0; i < gratitudeIndices.length; i++) {
      if (gratitudeIndices[i] >= 0) {
        graphIndices['感謝${i + 1}'] = gratitudeIndices[i];
      }
    }

    final records = <ReflectionRecord>[];

    for (var i = 1; i < rows.length; i++) {
      final row = rows[i];
      final date = _parseDate(_cell(row, dateIndex));

      if (date == null) {
        continue;
      }

      final dailyRowIndex = csvData?.length;
      csvData?.add(
        Map.unmodifiable({
          for (final column in CsvLoader.header)
            column:
                column == '日付'
                    ? _ymd.format(date)
                    : _cell(row, graphIndices[column] ?? -1),
        }),
      );

      final score = double.tryParse(_cell(row, scoreIndex).trim());

      for (var j = 0; j < gratitudeIndices.length; j++) {
        final text = _cell(row, gratitudeIndices[j]);

        if (text.trim().isEmpty) {
          continue;
        }

        records.add(
          ReflectionRecord(
            id: 'daily:$i:gratitude:${j + 1}',
            date: date,
            source: ReflectionSource.gratitude,
            text: text,
            gratitudeNumber: j + 1,
            happinessScore: score,
            dailyRowIndex: dailyRowIndex,
          ),
        );
      }

      final memo = _cell(row, memoIndex);

      if (memo.trim().isNotEmpty) {
        records.add(
          ReflectionRecord(
            id: 'daily:$i:memo',
            date: date,
            source: ReflectionSource.memo,
            text: memo,
            happinessScore: score,
            dailyRowIndex: dailyRowIndex,
          ),
        );
      }
    }

    return records;
  }

  static List<ReflectionRecord> managedAiRecords(ManagedAiHistoryView view) =>
      _aiRecords(view.rows, history: view);

  static List<ReflectionRecord> parseAi(String content) {
    final rows = _parseCsv(content);

    if (rows.isEmpty) {
      return [];
    }

    final header = rows.first;

    final dateIndex = _requiredIndex(header, ['date']);
    final typeIndex = _requiredIndex(header, ['type']);
    final textIndex = _requiredIndex(header, ['comment']);
    final scoreIndex = _index(header, ['score']);

    return _aiRecords([
      for (final row in rows.skip(1))
        {
          'date': _cell(row, dateIndex),
          'type': _cell(row, typeIndex),
          'comment': _cell(row, textIndex),
          'score': _cell(row, scoreIndex),
        },
    ]);
  }

  static List<ReflectionRecord> _aiRecords(
    List<Map<String, String>> rows, {
    ManagedAiHistoryView? history,
  }) {
    final records = <ReflectionRecord>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final date = _parseDate(row['date'] ?? '');
      final text = row['comment'] ?? '';

      if (date == null || text.trim().isEmpty) {
        continue;
      }

      final type = (row['type'] ?? '').trim().toLowerCase();

      final source = switch (type) {
        'daily' => ReflectionSource.aiDaily,
        'weekly' => ReflectionSource.aiWeekly,
        'monthly' => ReflectionSource.aiMonthly,
        _ => null,
      };

      if (source == null) {
        continue;
      }

      records.add(
        ReflectionRecord(
          id: 'ai:${i + 1}:$type',
          date: date,
          source: source,
          text: text,
          aiPeriodCoverage: history?.periodCoverage(row['date'] ?? '', type),
          happinessScore:
              source == ReflectionSource.aiDaily
                  ? double.tryParse((row['score'] ?? '').trim())
                  : null,
        ),
      );
    }

    return records;
  }

  static List<ReflectionRecord> parseFavorites(String content) {
    final rows = _parseCsv(content);

    if (rows.isEmpty) {
      return [];
    }

    final header = rows.first;

    final dateIndex = _requiredIndex(header, ['date']);
    final textIndex = _requiredIndex(header, ['text']);

    final records = <ReflectionRecord>[];

    for (var i = 1; i < rows.length; i++) {
      final row = rows[i];
      final date = _parseDate(_cell(row, dateIndex));
      final text = _cell(row, textIndex);

      if (date == null || text.trim().isEmpty) {
        continue;
      }

      records.add(
        ReflectionRecord(
          id: 'favorite:$i',
          date: date,
          source: ReflectionSource.favoriteWord,
          text: text,
        ),
      );
    }

    return records;
  }
}
