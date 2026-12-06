import '../services/legacy_data_boundary.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Disabled until CSV diagnostics can avoid logging personal records.
Future<void> printAllCsvData() async {}

/// 指定された日付（yyyy/MM/dd形式）のCSV行を削除
Future<void> deleteCsvEntryByDate(String targetDate) async {
  try {
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.checkedFile(
      dir, 'HappinessLevelDB1_v2.csv', writes: true,
    );

    if (!await file.exists()) {
      debugPrint('[DEBUG] CSVファイルが存在しません。');
      return;
    }

    final lines = await file.readAsLines();
    if (lines.isEmpty) return;

    final header = lines.first;
    final filtered = lines.skip(1).where((line) => !line.startsWith(targetDate)).toList();

    final newContent = [header, ...filtered].join('\n');
    await file.writeAsString(newContent);

    debugPrint('[DEBUG] 日付 "$targetDate" の行を削除しました。残り: ${filtered.length} 件');
  } catch (e) {
    debugPrint('[ERROR] 日付削除エラー: $e');
  }
}