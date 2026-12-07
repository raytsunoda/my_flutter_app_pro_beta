import '../services/legacy_data_boundary.dart';
import 'package:path_provider/path_provider.dart';

Future<void> fixCsvFile(String filename, int expectedColumnCount) async {
  try {
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.checkedFile(dir, filename, writes: true);

    if (!await file.exists()) {
      print('[CSV] repair_file_missing');
      return;
    }

    final lines = await file.readAsLines();
    final fixedLines = <String>[];

    for (var line in lines) {
      final columns = line.split(',');
      if (columns.length != expectedColumnCount) {
        print('列数不一致: ${columns.length} → 修正');
        if (columns.length < expectedColumnCount) {
          columns.addAll(List.filled(expectedColumnCount - columns.length, ''));
        } else {
          columns.removeRange(expectedColumnCount, columns.length);
        }
      }
      fixedLines.add(columns.join(','));
    }

    await file.writeAsString(fixedLines.join('\n'));
    print('[CSV] repair_completed');
  } catch (_) {
    print('[CSV] repair_failed');
  }
}
