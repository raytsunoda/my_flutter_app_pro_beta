import '../services/ai_consent.dart';
import 'dart:convert';
import 'dart:io';

import 'package:csv/csv.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:intl/intl.dart';
import 'package:my_flutter_app_pro/utils/date_utils.dart';
import 'package:path/path.dart' as p;
import '../services/ai_history_store.dart';
import '../services/legacy_data_boundary.dart';
import '../services/data_file_boundary.dart';


//import '../models/record_entry.dart';
// デバッグ出力の全体トグル

String _norm(String s) => s.replaceAll('\uFEFF', '').trim().toLowerCase();

int _idx(List<String> hdrs, String name, int fallbackIfMissing) {
  final i = hdrs.indexOf(name);
  return (i >= 0) ? i : fallbackIfMissing;
}

// 空判定：null / '' / '-' を空とみなす
bool _isEmptyCell(String? s) {
  if (s == null) return true;
  final t = s.trim();
  return t.isEmpty || t == '-';
}

// 取り込み側が空なら既存を優先、取り込み側に値があれば採用
String _preferNonEmpty(String current, String incoming) {
  return _isEmptyCell(incoming) ? current : incoming;
}


class CsvLoader {
  static Future<File> getCsvFile() async {
    await LegacyDataBoundary.requireLegacy();
    final dir = await getApplicationDocumentsDirectory();
    return DataFileBoundary(dir).file('HappinessLevelDB1_v2.csv');
  }

  static bool _isWritingAiCommentLog = false;


  static Future<List<List<String>>> loadCsvDataBetween(DateTime start, DateTime end, {bool readOnly = false}) async {
    final rows = await loadCsvRows(readOnly: readOnly);
    final dateFormat = DateFormat('yyyy/MM/dd');
    return rows.where((row) {
      if (row.isEmpty) return false;
      try {
        final date = dateFormat.parse(row[0]);
        return date.isAfter(start.subtract(const Duration(days: 1))) && date.isBefore(end.add(const Duration(days: 1)));
      } catch (_) {
        return false;
      }
    }).toList();
  }


  static Future<String> loadTodayMemo() async {
    final data = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    if (data.length <= 1) return "";
    final last = data.last;
    return last.length > 17 ? last[17] : "";
  }

  static Future<List<String>> loadTodayGratitude() async {
    final data = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    if (data.length <= 1) return [];
    final last = data.last;
    return [
      if (last.length > 14) last[14] else
        "",
      if (last.length > 15) last[15] else
        "",
      if (last.length > 16) last[16] else
        "",
    ];
  }

  static Future<List<double>> loadTodayRadarScores() async {
    final data = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    return radarScoresFromLatestRow(data);
  }

  static List<double> radarScoresFromLatestRow(List<List<String>> data) {
    if (data.length <= 1) return List.filled(7, 0.0);
    final last = data.last;
    return List.generate(7, (i) {
      final idx = i + 7; // 7〜13列がスコア想定
      if (last.length > idx) {
        final val = double.tryParse(last[idx]) ?? 0.0;
        return val;
      }
      return 0.0;
    });
  }

  /// 指定日数分の最新データ（ヘッダー除く）
  static Future<List<List<String>>> loadLastNDays(int days) async {
    final matrix = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    final now = DateTime.now();

    // ヘッダーを除外して日付でフィルタ
    return matrix.skip(1).where((row) {
      try {
        final date = DateFormat('yyyy/MM/dd').parse(row[0]); // 0列目が日付列
        return date.isAfter(now.subtract(Duration(days: days)));
      } catch (e) {
        return false;
      }
    }).toList();
  }

  static Future<List<Map<String, String>>> _readCsv() async {
    final data = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    return toMapList(data);
  }


  // ===== csv_loader.dart: 置換版 loadCsv(String filename) 開始 =====
  static final DateFormat _df = DateFormat('yyyy/MM/dd');

  static String _normalizeYmd(String raw) {
    final s = raw.trim().replaceAll('-', '/');
    final p = s.split('/');
    if (p.length != 3) return raw.trim();
    final y = p[0].padLeft(4, '0');
    final m = p[1].padLeft(2, '0');
    final d = p[2].padLeft(2, '0');
    return '$y/$m/$d';
  }

  static Future<List<Map<String, String>>> loadCsv(String filename) async {
    final dir = await getApplicationDocumentsDirectory();
    final path = '${dir.path}/$filename';
    final file = await LegacyDataBoundary.checkedFile(dir, filename);
    if (!await file.exists()) {
      throw Exception('CSV file not found at $path');
    }

    // 既存のロバストパーサを活用して確実に行列化
    final raw = await file.readAsString();
    final matrix = _robustCsvParse(raw);
    if (matrix.isEmpty) return [];

    // ヘッダー行（String化＆trim）
    final headers = matrix.first.map((e) => e.toString().trim()).toList();

    // データ行を Map 化（列数ズレはパディング/切り捨て）
    final out = <Map<String, String>>[];
    for (final row in matrix.skip(1)) {
      final values = row.map((e) => e.toString()).toList();
      final padded = values.length < headers.length
          ? [...values, ...List.filled(headers.length - values.length, '')]
          : values.sublist(0, headers.length);

      final m = <String, String>{};
      for (var i = 0; i < headers.length; i++) {
        m[headers[i]] = padded[i];
      }

      // 日付ゆれをここで吸収（日本語ヘッダ/英語ヘッダどちらでも）
      if (m.containsKey('日付') && m['日付']!.trim().isNotEmpty) {
        final n = _normalizeYmd(m['日付']!);
        m['日付'] = n;
        if (m.containsKey('date')) m['date'] = n;
      } else if (m.containsKey('date') && m['date']!.trim().isNotEmpty) {
        final n = _normalizeYmd(m['date']!);
        m['date'] = n;
        if (m.containsKey('日付')) m['日付'] = n;
      }

      out.add(m);
    }
    return out;
  }
// ===== csv_loader.dart: 置換版 loadCsv(String filename) 終了 =====


  // 補助：指定日付の行を取得
  static Future<List<String>?> getRowForDate(DateTime date, {bool readOnly = false}) async {
    final csvData = await CsvLoader.loadLatestCsvData(
        'HappinessLevelDB1_v2.csv', readOnly: readOnly);
    final targetDate = DateFormat('yyyy/MM/dd').format(date);
    for (var row in csvData) {
      if (row.isNotEmpty && row[0] == targetDate) {
        return row;
      }
    }
    return null;
  }

// 最新（過去）の日付のメモを取得する
  /// 当日データがなければ最新過去データを返す
  static Map<String, String>? getLatestAvailableRow(
      List<Map<String, String>> data, DateTime referenceDate) {
    for (var i = data.length - 1; i >= 0; i--) {
      final row = data[i];
      if (row.containsKey('日付') && row['日付']!.isNotEmpty) {
        return row;
      }
    }
    return null;
  }


  static Future<String> loadMemoForDate(DateTime date, {bool readOnly = false}) async {
    final row = await getRowForDate(date, readOnly: readOnly);
    return row != null && row.length > 17 ? row[17] : '';
  }


  /// ───────────────────────────────────────────────
  /// 共通ヘルパ – 空行を除外しつつ String 化
  /// ───────────────────────────────────────────────
  static List<List<String>> _sanitizeRows(List<List<dynamic>> rows) =>
      rows
          .where((r) =>
      r.isNotEmpty &&
          r.any((c) =>
          c
              .toString()
              .trim()
              .isNotEmpty)) // ← 空行フィルタ
          .map((r) => r.map((e) => e.toString()).toList())
          .toList();

  /// --------------------------------------------------
  /// ⑤ アプリ初回起動時：assets → DocumentDirectory
  /// --------------------------------------------------
  /// /// assets から初期 CSV をコピー（まだ無い場合だけ）
  Future<void> copyAssetCsvIfNotExists() async {
    print('🧪 初期CSVコピー処理を強制実行');

    try {
      final directory = await getApplicationDocumentsDirectory();
      final file = await LegacyDataBoundary.checkedFile(
        directory, 'HappinessLevelDB1_v2.csv', writes: true,
      );

      if (await file.exists()) {
        print('[CSV] already_seeded');
        return;
      }

      print('📄 CSVファイルが存在しません。assets からコピーします');
      final csvAsset = await rootBundle.loadString(
          'assets/HappinessLevelDB1_v2.csv');
      await file.writeAsString(csvAsset);
      print('[CSV] seed_completed');
    } catch (_) {
      print('[CSV] seed_failed');
    }
  }

  static List<List<String>> _robustCsvParse(String raw) {
    List<List<String>> sanitize(List<List<dynamic>> rows) =>
        rows
            .where((r) =>
        r.isNotEmpty &&
            r.any((c) => c.toString().trim().isNotEmpty))
            .map((r) =>
            r.map((e) => e.toString().replaceAll('"', '').trim()).toList())
            .toList();

    // ① まず通常のCSVパース
    try {
      final tmp = const CsvToListConverter(eol: '\n').convert(raw);
      if (tmp.length > 1) return sanitize(tmp);
    } catch (_) {
      debugPrint('⚠️ _robustCsvParse: CsvToListConverter failed');
    }

    // ② フォールバック：危険な split(",") は使わず、
    //    行単位で「ヘッダ行と同じ列数にだけ限定」して拾う
    final lines = LineSplitter.split(raw)
        .where((l) => l.trim().isNotEmpty)
        .toList();

    if (lines.isEmpty) return <List<String>>[];

    final header = lines.first.split(',').map((e) => e.trim()).toList();
    final expectedLen = header.length;

    final out = <List<String>>[header];

    for (final line in lines.skip(1)) {
      final cols = line.split(',').map((e) => e.trim()).toList();

      // 列数が大きくズレた行は壊れた可能性が高いので採用しない
      if (cols.length < expectedLen) {
        out.add([...cols, ...List.filled(expectedLen - cols.length, '')]);
      } else if (cols.length == expectedLen) {
        out.add(cols);
      } else {
        debugPrint('⚠️ _robustCsvParse: skipped malformed row with too many columns');
      }
    }

    return out
        .where((r) => r.isNotEmpty && r.any((c) => c.trim().isNotEmpty))
        .toList();
  }

  /// アプリ内で共通で使う正しいヘッダー
// CSVヘッダーを外部で使えるように公開
  static const List<String> _header = [

    '日付',
    '幸せ感レベル',
    'ストレッチ時間',
    'ウォーキング時間',
    '睡眠の質',
    '睡眠時間（時間換算）',
    '睡眠時間（分換算）',
    '睡眠時間（時間）',
    '睡眠時間（分）',
    '寝付き満足度',
    '深い睡眠感',
    '目覚め感',
    'モチベーション',
    '感謝数',
    '感謝1',
    '感謝2',
    '感謝3',
    'memo', // ← 追加
  ];

// 外部に公開する getter
  static List<String> get header => _header;

  static const Map<String, List<String>> dailyHeaderAliases = {
    '日付': ['日付', 'date', 'Date'],
    '幸せ感レベル': ['幸せ感レベル', 'score', 'スコア'],
    'ストレッチ時間': ['ストレッチ時間', 'ストレッチ', 'stretch', 'ストレッチ(分)'],
    'ウォーキング時間': ['ウォーキング時間', 'ウォーキング', 'walk', 'ウォーキング(分)'],
    '睡眠の質': ['睡眠の質', 'sleep_score', '睡眠スコア'],
    '睡眠時間（時間換算）': ['睡眠時間（時間換算）', '睡眠時間(時間換算)', '睡眠(時間)'],
    '睡眠時間（分換算）': ['睡眠時間（分換算）', '睡眠時間(分換算)', '睡眠(分)'],
    '睡眠時間（時間）': ['睡眠時間（時間）', '睡眠時間(時間)'],
    '睡眠時間（分）': ['睡眠時間（分）', '睡眠時間(分)'],
    '寝付き満足度': ['寝付き満足度', '寝つき満足度', '寝付きの満足度'],
    '深い睡眠感': ['深い睡眠感', '深い睡眠'],
    '目覚め感': ['目覚め感', '目ざめ感'],
    'モチベーション': ['モチベーション', 'motivation'],
    '感謝数': ['感謝数', 'gratitude_count'],
    '感謝1': ['感謝1', 'gratitude1'],
    '感謝2': ['感謝2', 'gratitude2'],
    '感謝3': ['感謝3', 'gratitude3'],
    'memo': ['memo', 'メモ', 'ひとことメモ', '今日のひとことメモ'],
  };

  static const _expectedLen = 18; // ← 変更

/*───────────────────────────────────────────────
  assets ➜ DocumentDirectory へ初期 CSV を撒く
───────────────────────────────────────────────*/
  Future<void> ensureCsvSeeded(String filename) async {
    print('[CSV] seed_checked'); // <- リリースでも出力される
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.checkedFile(dir, filename, writes: true);

    if (!await file.exists()) {
      print('[CSV] asset_copy_started');
      try {
        final data = await rootBundle.loadString('assets/$filename');
        await file.writeAsString(data);
        print('[CSV] asset_copy_completed');
      } catch (_) {
        print('[CSV] asset_copy_failed');
      }
    } else {
    }
  }


/*───────────────────────────────────────────────
/// ① DocumentDirectory の最新 CSV を取得（壊れていても復旧）
───────────────────────────────────────────────*/
  // ★ force を追加（既存呼び出しはそのまま動きます）
  static Future<List<List<String>>> loadLatestCsvData(
      String filename, { bool force = false, bool readOnly = false }
      ) async {

    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = await LegacyDataBoundary.checkedFile(dir, filename);
      if (await LegacyDataBoundary.managed(dir)) readOnly = true;

      if (!readOnly && !await file.exists()) {
        debugPrint('[CSV] file_missing');
        // ✅ リリースモードでも assets からコピー
        debugPrint('[CSV] asset_copy_started');
        final assetData = await rootBundle.loadString('assets/$filename');
        await file.writeAsString(assetData);
        debugPrint('[CSV] asset_copy_completed');
      } else if (!readOnly) {
        // ✅ バックアップを取る（同じ内容でもOK）
        final backupFile = DataFileBoundary(dir).file('$filename.bak');
        await backupFile.writeAsString(await file.readAsString());
      }

      // ① 読み込み + パース（空行除外付き）
      final raw = readOnly && !await file.exists()
          ? await rootBundle.loadString('assets/$filename')
          : await file.readAsString();
      final data = _robustCsvParse(raw);
      if (data.isEmpty) {
        // 空ならヘッダーのみ返す
        final fixedRows = <List<String>>[List<String>.from(_header)];

        debugPrint('✅ loadLatestCsvData rows = ${fixedRows.length}');
        return fixedRows;
      }

      // ② データ行が無ければヘッダーのみ返す
      if (data.length <= 1) {
        debugPrint('⚠️ データ行が無いため、再コピーせず空データとして扱います');
        final fixedRows = <List<String>>[List<String>.from(_header)];

        debugPrint('✅ loadLatestCsvData rows = ${fixedRows.length}');
        return fixedRows;
      }

      // ==== ここから “固定ヘッダーに名前で合わせて再マッピング” ====

      // 固定ヘッダー（出力の列順）
      final targetHeader = List<String>.from(_header);

      // 元CSVの実ヘッダー（読み取ったまま）
      final srcHeader = data.first.map((e) => e.toString().trim()).toList();

      // ヘルパ：固定名→srcHeader上のインデックス
      int findSrcIndex(String canonical) {
        final candidates = dailyHeaderAliases[canonical] ?? [canonical];
        for (final name in candidates) {
          final idx = srcHeader.indexOf(name);
          if (idx >= 0) return idx;
        }
        return -1; // 見つからない
      }

      // ヘルパ：yyyy/MM/dd へ正規化
      String normalizeYmd(String raw) {
        final s = raw.trim().replaceAll('-', '/');
        final p = s.split('/');
        if (p.length != 3) return raw.trim();
        final y = p[0].padLeft(4, '0');
        final m = p[1].padLeft(2, '0');
        final d = p[2].padLeft(2, '0');
        return '$y/$m/$d';
      }

      // ③ 固定ヘッダー + 再マッピングした行を構築
      final fixedRows = <List<String>>[];
      fixedRows.add(targetHeader);

      for (var i = 1; i < data.length; i++) {
        final row = data[i].map((e) => e.toString()).toList();
        final outRow = <String>[];

        for (final colName in targetHeader) {
          final srcIdx = findSrcIndex(colName);
          final val = (srcIdx >= 0 && srcIdx < row.length) ? row[srcIdx] : '';
          outRow.add(val);
        }

        // 日付（列0）をゼロ詰め・区切り統一
        if (outRow.isNotEmpty && outRow[0].trim().isNotEmpty) {
          outRow[0] = normalizeYmd(outRow[0]);
        }

        fixedRows.add(outRow);
      }

      // （古い挙動との互換が必要なら）長さを合わせるが、通常は targetHeader 長に揃っている
      if (_expectedLen != null && _expectedLen > 0) {
        for (var i = 0; i < fixedRows.length; i++) {
          final row = fixedRows[i];
          if (row.length < _expectedLen) {
            row.addAll(List.filled(_expectedLen - row.length, ''));
          } else if (row.length > _expectedLen) {
            fixedRows[i] = row.sublist(0, _expectedLen);
          }
        }
      }

      // debugPrint('✅ loadLatestCsvData rows = ${fixedRows.length}');
      return fixedRows;
    } catch (_) {
      debugPrint('[CSV] read_failed');
      return [];
    }
  }



  /// --------------------------------------------------
  /// ② assets 直読み（旧 loadCsvAsStringMatrix 互換）
  /// --------------------------------------------------
  Future<List<List<String>>> loadCsvAsStringMatrix(String assetPath) async =>
      loadCsvFromAssets(assetPath);

  static Future<List<List<String>>> loadCsvFromAssets(String assetPath) async {
    final raw = await rootBundle.loadString('assets/$assetPath');
    return _robustCsvParse(raw);
  }


/*───────────────────────────────────────────────
  FileSystem 読み込み（行列 → String 化・空行除外）
───────────────────────────────────────────────*/
  Future<List<List<String>>> loadCsvFromFileSystem(String filename) async {
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.checkedFile(dir, filename);

    if (!await file.exists()) return [];

    final raw = await file.readAsString();
    return _robustCsvParse(raw);
  }

  /// --------------------------------------------------
  /// ④ Map 形式で欲しい場合（TipsScreen 等の互換性）
  /// --------------------------------------------------
  static Future<List<Map<String, String>>> loadCsvAsMapList(
      String assetPath) async {
    final matrix = await CsvLoader.loadCsvFromAssets(assetPath);
    return toMapList(matrix);
  }

  static List<Map<String, String>> toMapList(List<List<String>> matrix) {
    if (matrix.isEmpty) return [];

    final header = matrix.first.map((h) => h.trim()).toList();
    return matrix.skip(1).map((row) {
      final padded = row.length < header.length
          ? [...row, ...List.filled(header.length - row.length, '')]
          : row.sublist(0, header.length);
      return Map<String, String>.fromIterables(header, padded);
    }).toList();
  }


  static Future<bool> restoreCsvFromBackup(String filename) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = await LegacyDataBoundary.checkedFile(dir, filename, writes: true);
      final backupFile = await LegacyDataBoundary.checkedFile(dir, '$filename.bak');

      if (!await backupFile.exists()) return false;

      await backupFile.copy(file.path);
      return true;
    } catch (_) {
      print('[CSV] restore_failed');
      return false;
    }
  }

  // ===============================
  // AIコメント履歴バックアップ関連
  // ===============================

  static const List<String> _aiCommentLogHeader = <String>[
    'date',
    'type',
    'comment',
    'score',
    'sleep',
    'walk',
    'gratitude1',
    'gratitude2',
    'gratitude3',
    'memo',
  ];

  static String _aiCommentHeaderLine() {
    return _aiCommentLogHeader.join(',');
  }

  static Future<File> getAiCommentBackupFile({bool createIfMissing = true}) async {
    final dir = await getApplicationDocumentsDirectory();
    await LegacyDataBoundary.requireLegacy(directory: dir);
    return _legacyAiBackup(dir, createIfMissing: createIfMissing);
  }

  static Future<File> _legacyAiBackup(Directory dir, {bool createIfMissing = true}) async {
    final file = await LegacyDataBoundary.aiFile(dir, AiHistoryStore.backupFile);
    if (!createIfMissing) return file;

    if (!(await file.exists())) {
      await file.create(recursive: true);
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
    } else {
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) {
        await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
      }
    }

    return file;
  }

  static Future<File> getAiCommentBackupPrevFile() async {
    await LegacyDataBoundary.requireLegacy();
    final dir = await getApplicationDocumentsDirectory();
    return LegacyDataBoundary.aiFile(dir, AiHistoryStore.previousBackupFile);
  }



  static bool _looksBrokenAiLogText(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return true;

    try {
      final rows = const CsvToListConverter().convert(raw, eol: '\n');
      if (rows.isEmpty) return true;

      final headers = rows.first
          .map((e) => e.toString().replaceAll('\uFEFF', '').trim().toLowerCase())
          .toList();

      final hasDate = headers.contains('date');
      final hasType = headers.contains('type');
      final hasComment = headers.contains('comment');

      if (!hasDate || !hasType || !hasComment) {
        return true;
      }

      return false;
    } catch (_) {
      return true;
    }
  }

  static Future<void> backupAiCommentLogBeforeWrite() async {
    await LegacyDataBoundary.requireLegacy();
    try {
      final logFile = await getAiCommentLogFilePathOnly();
      final backupFile = await getAiCommentBackupFile();
      final prevBackupFile = await getAiCommentBackupPrevFile();

      if (!await logFile.exists()) return;

      // 既存 backup がある場合は 1世代前に退避
      if (await backupFile.exists()) {
        final backupRaw = await backupFile.readAsString();
        if (!_looksBrokenAiLogText(backupRaw)) {
          await prevBackupFile.parent.create(recursive: true);
          await prevBackupFile.writeAsString(backupRaw, flush: true);
          debugPrint('✅ AI comment log previous backup saved');
        }
      }

      final raw = await logFile.readAsString();
      if (_looksBrokenAiLogText(raw)) {
        debugPrint('⚠️ backupAiCommentLogBeforeWrite skipped: source log looks broken');
        return;
      }

      await backupFile.parent.create(recursive: true);
      await backupFile.writeAsString(raw, flush: true);
      debugPrint('✅ AI comment log pre-write backup saved');
    } catch (_) {
      debugPrint('[AI CSV] backupAiCommentLogBeforeWrite_failed');
    }
  }
  static Future<void> backupAiCommentLogAfterWrite() async {
    await LegacyDataBoundary.requireLegacy();
    try {
      final src = await getAiCommentLogFile();
      final dst = await getAiCommentBackupFile();

      if (!await src.exists()) return;

      final raw = await src.readAsString();
      if (_looksBrokenAiLogText(raw)) {
        debugPrint('⚠️ backupAiCommentLogAfterWrite skipped: source looks broken');
        return;
      }

      await dst.writeAsString(raw, flush: true);
      debugPrint('✅ AI comment log backup updated');
    } catch (_) {
      debugPrint('[AI CSV] backupAiCommentLogAfterWrite_failed');
    }
  }

  /// Restoration/migration of old AI history is suspended until a managed
  /// restore workflow can preserve deletion intent.
  static Future<bool> legacyAiMaintenanceAllowed() async => false;

  static Future<bool> restoreAiCommentLogFromBackup() async {
    if (!await legacyAiMaintenanceAllowed()) return false;
    try {
      final logFile = await getAiCommentLogFilePathOnly();
      final backupFile = await getAiCommentBackupFile();
      final prevBackupFile = await getAiCommentBackupPrevFile();

      Future<bool> tryRestore(File source) async {
        if (!await source.exists()) return false;

        final raw = await source.readAsString();
        if (_looksBrokenAiLogText(raw)) {
          return false;
        }

        await logFile.parent.create(recursive: true);
        await logFile.writeAsString(raw, flush: true);
        return true;
      }

      if (await tryRestore(backupFile)) {
        debugPrint('✅ AI comment log restored from backup');
        return true;
      }

      if (await tryRestore(prevBackupFile)) {
        debugPrint('✅ AI comment log restored from previous backup');
        return true;
      }

      debugPrint('⚠️ restoreAiCommentLogFromBackup: no healthy backup found');
      return false;
    } catch (_) {
      debugPrint('[AI CSV] restoreAiCommentLogFromBackup_failed');
      return false;
    }
  }

  /*//一時的に置き換え
  static Future<String> _readAiCommentLogRawWithFallback() async {
    final logFile = await getAiCommentLogFilePathOnly();

    if (await logFile.exists()) {
      final raw = await logFile.readAsString();
      if (!_looksBrokenAiLogText(raw)) {
        return raw;
      }
      debugPrint('⚠️ ai_comment_log.csv looks broken. Trying backup...');
    }

    final backupFile = await getAiCommentBackupFile();
    if (await backupFile.exists()) {
      final backupRaw = await backupFile.readAsString();
      if (!_looksBrokenAiLogText(backupRaw)) {
        debugPrint('✅ backup ai_comment_log loaded successfully');
        return backupRaw;
      }
    }

    return '${_aiCommentHeaderLine()}\n';
  }
*///一時的に下記に置き換え

  static Future<String> _readAiCommentLogRawWithFallback(Directory dir) async {
    final logFile = await LegacyDataBoundary.aiFile(dir, AiHistoryStore.mainFile);

    if (await logFile.exists()) {
      final raw = await logFile.readAsString();
      if (raw.trim().isNotEmpty) {
        return raw;
      }
    }

    final backupFile = await _legacyAiBackup(dir);
    if (await backupFile.exists()) {
      final backupRaw = await backupFile.readAsString();
      if (backupRaw.trim().isNotEmpty) {
        return backupRaw;
      }
    }

    return '${_aiCommentHeaderLine()}\n';
  }


  static String _normalizeAiLogDate(String s) {
    final t = s.replaceAll('\uFEFF', '').trim();
    final m = RegExp(r'^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$').firstMatch(t);
    if (m == null) return '';
    final y = m.group(1)!;
    final mo = m.group(2)!.padLeft(2, '0');
    final d = m.group(3)!.padLeft(2, '0');
    return '$y/$mo/$d';
  }

  static bool _isValidAiLogType(String s) {
    final t = s.trim().toLowerCase();
    return t == 'daily' || t == 'weekly' || t == 'monthly';
  }

  static List<Map<String, String>> _normalizeAiCommentRows(
      List<Map<String, String>> rows,
      ) {
    final out = <Map<String, String>>[];

    for (final r in rows) {
      final date = _normalizeAiLogDate(r['date'] ?? '');
      final type = (r['type'] ?? '').trim().toLowerCase();

      if (date.isEmpty) continue;
      if (!_isValidAiLogType(type)) continue;

      out.add(<String, String>{
        'date': date,
        'type': type,
        'comment': (r['comment'] ?? '').toString(),
        'score': (r['score'] ?? '').toString(),
        'sleep': (r['sleep'] ?? '').toString(),
        'walk': (r['walk'] ?? '').toString(),
        'gratitude1': (r['gratitude1'] ?? '').toString(),
        'gratitude2': (r['gratitude2'] ?? '').toString(),
        'gratitude3': (r['gratitude3'] ?? '').toString(),
        'memo': (r['memo'] ?? '').toString(),
      });
    }

    out.sort((a, b) {
      final da = a['date']!;
      final db = b['date']!;
      final c = da.compareTo(db);
      if (c != 0) return c;

      const order = <String, int>{
        'daily': 0,
        'weekly': 1,
        'monthly': 2,
      };
      return (order[a['type']] ?? 99).compareTo(order[b['type']] ?? 99);
    });

    return out;
  }

  static Future<int> repairAiCommentLog() async {
    if (!await legacyAiMaintenanceAllowed()) return 0;
    final rows = await loadAiCommentLog();
    final normalized = _normalizeAiCommentRows(rows);
    await writeAiCommentLog(normalized);
    return normalized.length;
  }



/*//一時的に置き換える
  static Future<File> getAiCommentLogFile() async {
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.aiFile(dir, AiHistoryStore.mainFile);

    if (!(await file.exists())) {
      await file.create(recursive: true);
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
      return file;
    }

    final raw = await file.readAsString();

    // 空ファイルならヘッダーだけ入れて復旧
    if (raw.trim().isEmpty) {
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
      return file;
    }

    // 壊れていたら backup から復旧を試みる
    if (_looksBrokenAiLogText(raw)) {
      debugPrint('⚠️ ai_comment_log.csv looks broken on open. Trying backup...');
      final restored = await restoreAiCommentLogFromBackup();
      if (restored) {
        final restoredRaw = await file.readAsString();
        if (!_looksBrokenAiLogText(restoredRaw)) {
          return file;
        }
      }

      // backup でも直らない場合はヘッダーだけ残す
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
    }

    return file;
  }

  static Future<File> getAiCommentLogFilePathOnly() async {
    final dir = await getApplicationDocumentsDirectory();
    return LegacyDataBoundary.aiFile(dir, AiHistoryStore.mainFile);
  }
*/////一時的に下記コードに置き換える
  static Future<File> getAiCommentLogFile() async {
    await LegacyDataBoundary.requireLegacy();
    final dir = await getApplicationDocumentsDirectory();
    final file = await LegacyDataBoundary.aiFile(dir, AiHistoryStore.mainFile);

    if (!(await file.exists())) {
      await file.create(recursive: true);
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
      return file;
    }

    final raw = await file.readAsString();

    if (raw.trim().isEmpty) {
      await file.writeAsString('${_aiCommentHeaderLine()}\n', flush: true);
      return file;
    }

    // 一時的に自動復旧を止める
    return file;
  }

  // ✅ 追加: 指定日付・種別のAIコメントを読み込む
  static Future<Map<String, String>?> loadSavedComment(DateTime date, String type) async {
    final file = await getAiCommentLogFile();
    if (!await file.exists()) return null;

    final rows = const CsvToListConverter().convert(await file.readAsString(), eol: '\n');
    if (rows.length < 2) return null;

    // 正規化したヘッダーを作る
    final rawHeaders = rows[0].map((e) => e.toString()).toList();
    final headers = rawHeaders.map(_norm).toList();

    // 列位置（見つからなければ 0=日付,1=type,2=comment をフォールバック）
    final dateIndex    = _idx(headers, 'date', 0);
    final typeIndex    = _idx(headers, 'type', 1);
    final commentIndex = _idx(headers, 'comment', 2);

    final targetDate = DateFormat('yyyy/MM/dd').format(date);
    final targetType = type.trim().toLowerCase();

    for (int i = rows.length - 1; i >= 1; i--) {
      final row = rows[i];
      if (row.length <= commentIndex) continue;
      final savedDate = row[dateIndex].toString().trim();
      final savedType = row[typeIndex].toString().trim().toLowerCase();
      if (savedDate == targetDate && savedType == targetType) {
        return {
          'date': savedDate,
          'comment': row[commentIndex].toString(),
        };
      }
    }
    return null;
  }

  static bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }


  // ===== AIコメントCSV保存用の最低限サニタイズ =====
  static String _sanitizeAiLogCell(String value) {
    return value
        .replaceAll('\r\n', ' ')
        .replaceAll('\n', ' ')
        .replaceAll('\r', ' ')
        .replaceAll('"', "'")
        .replaceAll(',', '、')
        .trim();
  }





  // CSV → List<Map> 変換（オプション）
// CSV → List<Map> 変換（オプション）
  static List<Map<String, String>> _parseAiCommentLogForDisplay(
    String raw, {String? sourceLabel}
  ) {
    final rows = _robustCsvParse(raw);
    if (rows.length <= 1) {
      if (sourceLabel != null) debugPrint('[loadAiCommentLog:$sourceLabel] rows<=1');
      return <Map<String, String>>[];
    }

    final headers = rows.first
        .map((e) => e.toString().replaceAll('\uFEFF', '').trim().toLowerCase())
        .toList();

    final parsed = rows.skip(1).map((row) {
      final values = row.map((e) => e.toString()).toList();

      final List<String> padded = <String>[];
      if (values.length < headers.length) {
        padded.addAll(values);
        padded.addAll(List<String>.filled(headers.length - values.length, ''));
      } else {
        padded.addAll(values.sublist(0, headers.length));
      }

      final m = Map<String, String>.fromIterables(headers, padded);

      if (m.containsKey('comment')) {
        m['comment'] = CsvLoader.sanitizeCommentForDisplay(m['comment'] ?? '');
      }
      if (m.containsKey('memo')) {
        m['memo'] = (m['memo'] ?? '').toString();
      }

      return m;
    }).toList();

    final normalized = _normalizeAiCommentRows(parsed);

    if (sourceLabel == null) return normalized;

    final dailyCount =
        normalized.where((r) => (r['type'] ?? '').trim().toLowerCase() == 'daily').length;
    final weeklyCount =
        normalized.where((r) => (r['type'] ?? '').trim().toLowerCase() == 'weekly').length;
    final monthlyCount =
        normalized.where((r) => (r['type'] ?? '').trim().toLowerCase() == 'monthly').length;

    debugPrint('[loadAiCommentLog:$sourceLabel] parsed=${parsed.length} normalized=${normalized.length}');
    debugPrint('[loadAiCommentLog:$sourceLabel] daily=$dailyCount weekly=$weeklyCount monthly=$monthlyCount');

    return normalized;
  }

  // The current backup takes precedence over the previous generation.
  static Future<T> _selectAiCommentSource<T extends Object>(
    T main,
    Future<T?> Function() backup,
    Future<T?> Function() previous,
    int Function(T) rowCount,
  ) async {
    final count = rowCount(main);
    if (count >= 10) return main;
    final currentBackup = await backup();
    if (currentBackup != null && rowCount(currentBackup) > count) {
      return currentBackup;
    }
    final previousBackup = await previous();
    if (previousBackup != null && rowCount(previousBackup) > count) {
      return previousBackup;
    }
    return main;
  }

  static Future<List<Map<String, String>>> loadAiCommentLog() async {
    final dir = await getApplicationDocumentsDirectory();
    await LegacyDataBoundary.requireLegacy(directory: dir);
    final boundary = DataFileBoundary(dir);
    for (final name in [AiHistoryStore.mainFile, AiHistoryStore.backupFile,
        AiHistoryStore.previousBackupFile]) {
      await boundary.file(name).exists();
    }
    final main = _parseAiCommentLogForDisplay(
      await _readAiCommentLogRawWithFallback(dir), sourceLabel: 'main',
    );
    return _selectAiCommentSource(
      main,
      () async {
        final file = await _legacyAiBackup(dir);
        return await file.exists()
            ? _parseAiCommentLogForDisplay(await file.readAsString(), sourceLabel: 'backup')
            : null;
      },
      () async {
        final file = await LegacyDataBoundary.aiFile(dir, AiHistoryStore.previousBackupFile);
        return await file.exists()
            ? _parseAiCommentLogForDisplay(await file.readAsString(), sourceLabel: 'backup_prev')
            : null;
      },
      (rows) => rows.length,
    );
  }

  // Normalize record separators for parsing only. Quoted field contents stay intact.
  static String _normalizeAiLogSeparators(String raw) {
    final text = StringBuffer();
    var inQuotes = false;
    for (var i = 0; i < raw.length; i++) {
      final char = raw[i];
      if (char == '"') inQuotes = !inQuotes; // Escaped pairs toggle twice.
      if (char == '\r' && !inQuotes && i + 1 < raw.length && raw[i + 1] == '\n') {
        continue;
      }
      text.write(char);
    }
    return text.toString();
  }

  static List<List<dynamic>> _parseAiLogForGeneration(String raw) {
    final rows = CsvToListConverter(
      eol: '\n',
      shouldParseNumbers: false,
      allowInvalid: false,
    ).convert(_normalizeAiLogSeparators(raw));
    if (rows.isEmpty) {
      throw const FormatException('Missing AI comment history header');
    }
    final headers = rows.first.map((cell) => _norm(cell.toString())).toList();
    if (headers.toSet().length != headers.length ||
        !headers.toSet().containsAll(['date', 'type', 'comment'])) {
      throw const FormatException('Unrecognized AI comment history header');
    }
    final dateIndex = headers.indexOf('date');
    final typeIndex = headers.indexOf('type');
    rows.removeWhere((row) => row.every((cell) => cell.toString().trim().isEmpty));
    for (final row in rows.skip(1)) {
      if (row.length > headers.length || row.length <= dateIndex ||
          row.length <= typeIndex || _normalizeAiLogDate(row[dateIndex].toString()).isEmpty ||
          !_isValidAiLogType(row[typeIndex].toString())) {
        throw const FormatException('Unrecognized AI comment history row');
      }
    }
    return rows;
  }

  static String _aiLogEol(String raw) =>
      raw.split('\n').first.endsWith('\r') ? '\r\n' : '\n';

  static Map<String, String>? _findAiLogRow(
    List<List<dynamic>> rows,
    String date,
    String type,
  ) {
    final headers = rows.first.map((cell) => _norm(cell.toString())).toList();
    final dateIndex = headers.indexOf('date');
    final typeIndex = headers.indexOf('type');
    for (final row in rows.skip(1).toList().reversed) {
      if (dateIndex >= row.length || typeIndex >= row.length) continue;
      if (_normalizeAiLogDate(row[dateIndex].toString()) != date ||
          _norm(row[typeIndex].toString()) != type) {
        continue;
      }
      return {
        for (var i = 0; i < headers.length; i++)
          headers[i]: i < row.length ? row[i].toString() : '',
      };
    }
    return null;
  }

  static Future<List<int>?> _readAiHistoryBytes(File file) async {
    try {
      return await file.readAsBytes();
    } on PathNotFoundException {
      return null;
    }
  }

  static Future<List<File>> _aiHistoryFiles() async => [
    await getAiCommentLogFilePathOnly(),
    await getAiCommentBackupFile(createIfMissing: false),
    await getAiCommentBackupPrevFile(),
  ];

  static ({String raw, List<List<dynamic>> rows}) _parseAiHistorySource(List<int>? bytes) {
    final raw = utf8.decode(bytes ?? const []);
    final text = raw.trim().isEmpty ? '${_aiCommentHeaderLine()}\n' : raw;
    return (raw: text, rows: _parseAiLogForGeneration(text));
  }

  static bool _isAiHistoryPrefix(List<List<dynamic>> backup, List<List<dynamic>> main) {
    if (backup.length <= 1) return true;
    if (backup.length > main.length) return false;
    for (var i = 0; i < backup.length; i++) {
      if (!listEquals(backup[i], main[i])) return false;
    }
    return true;
  }

  /// Null means a confirmed missing key. An empty map means generation is blocked.
  /// An existing row with an empty comment still counts as saved.
  static Future<Map<String, String>?> loadAiCommentForGeneration({
    required String date,
    required String type,
  }) async {
    await LegacyDataBoundary.requireLegacy();
    try {
      final files = await _aiHistoryFiles();
      final bytes = [for (final file in files) await _readAiHistoryBytes(file)];
      return await _checkAiHistorySources(bytes, date, type);
    } on FormatException {
      return const {};
    } on FileSystemException {
      return const {};
    }
  }

  static Future<Map<String, String>?> _checkAiHistorySources(
    List<List<int>?> bytes, String date, String type,
  ) async {
    final sources = bytes.map(_parseAiHistorySource).toList();
    final main = sources.first;
    // The display loader starts with the current backup when the main file is empty.
    final useBackup = utf8.decode(bytes.first ?? const []).trim().isEmpty;
    final selected = await _selectAiCommentSource(
      useBackup ? 1 : 0,
      () async => 1,
      () async => 2,
      (index) => _parseAiCommentLogForDisplay(sources[index].raw).length,
    );
    final key = _normalizeAiLogDate(date);
    final kind = _norm(type);
    for (final index in [selected, for (var i = 0; i < sources.length; i++) if (i != selected) i]) {
      final row = _findAiLogRow(sources[index].rows, key, kind);
      if (row != null) return row;
    }
    if ((selected != 0 && sources[selected].rows.length > 1) ||
        sources.skip(1).any((source) => !_isAiHistoryPrefix(source.rows, main.rows))) {
      return const {};
    }
    return null;
  }

  /// Adds a missing key while retaining the existing CSV bytes and header.
  static Future<bool> appendAiCommentLog({
    required String date,
    required String type,
    required String comment,
    required String score,
    required String sleep,
    required String walk,
    required String gratitude1,
    required String gratitude2,
    required String gratitude3,
    required String memo,
    required AiConsentRequest consentRequest,
  }) async {
    if (consentRequest.stop != null || !consentRequest.isIsolated || !kDebugMode) return false;
    await LegacyDataBoundary.requireLegacy();
    final normalizedDate = _normalizeAiLogDate(date);
    final normalizedType = _norm(type);
    if (normalizedDate.isEmpty || !_isValidAiLogType(normalizedType)) {
      return false;
    }

    final files = await _aiHistoryFiles();
    Directory? tempDir;
    try {
      final original = [for (final file in files) await _readAiHistoryBytes(file)];
      if (await _checkAiHistorySources(original, normalizedDate, normalizedType) != null) {
        return false;
      }
      final file = files.first;
      final source = _parseAiHistorySource(original.first);
      final raw = source.raw;
      final eol = _aiLogEol(raw);
      final rows = source.rows;
      final newRow = {
        'date': normalizedDate,
        'type': normalizedType,
        'comment': comment,
        'score': score,
        'sleep': sleep,
        'walk': walk,
        'gratitude1': gratitude1,
        'gratitude2': gratitude2,
        'gratitude3': gratitude3,
        'memo': memo,
      };
      final cells = rows.first.map((header) =>
          _sanitizeAiLogCell(newRow[_norm(header.toString())] ?? '')).toList();
      final line = ListToCsvConverter(eol: eol).convert([cells]);

      final boundary = DataFileBoundary(file.parent);
      tempDir = await boundary.checkDirectory(file.parent.path).createTemp('ai-comment-');
      final tempFile = await LegacyDataBoundary.aiFile(file.parent, '${p.basename(tempDir.path)}/history.csv');
      final originalBytes = original.first;
      final prefix = utf8.decode(originalBytes ?? const []).trim().isEmpty
          ? utf8.encode(raw)
          : originalBytes!;
      final staged = [
        ...prefix,
        ...utf8.encode('${raw.endsWith('\n') ? '' : eol}$line'),
      ];
      await tempFile.writeAsBytes(staged, flush: true);
      if (!listEquals(await tempFile.readAsBytes(), staged)) return false;

      for (var i = 0; i < files.length; i++) {
        if (!listEquals(await _readAiHistoryBytes(files[i]), original[i])) {
          return false;
        }
      }
      if (consentRequest.stop != null) return false;
      await tempFile.rename(file.path);
      // Keep the existing recovery generations. Rotating them is a separate operation.
      return true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    } finally {
      try {
        if (tempDir != null) {
          await DataFileBoundary(files.first.parent).removeDirectory(tempDir);
        }
      } on FileSystemException {
        // Cleanup failure does not change the outcome of the main-file commit.
      }
    }
  }

  // ===============================
  // ⭐ Favorite Words（お気に入りのあなたの言葉）
  // 保存先: Documents/favorite_words.csv
  // 形式: createdAt,date,text
  // ===============================

  static Future<File> _favoriteWordsSource(Directory? directory) async {
    final dir = directory ?? await getApplicationDocumentsDirectory();
    return DataFileBoundary(dir).file('favorite_words.csv');
  }

  static Future<bool> canModifyFavoriteWords({Directory? directory}) async {
    try {
      final file = await _favoriteWordsSource(directory);
      await _favoriteWordsBackup(file).exists();
      if (await file.exists()) _parseFavoriteWords(await file.readAsString());
      return true;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  static File _favoriteWordsBackup(File file) =>
      DataFileBoundary(file.parent).file('favorite_words.csv.bak');

  static Future<File> getFavoriteWordsFile({Directory? directory}) async {
    final file = await _favoriteWordsSource(directory);
    if (!await file.exists()) {
      await file.writeAsString('createdAt,date,text\n');
    } else {
      // ✅ 既存ファイルが壊れている可能性に備え、ヘッダーだけの時はそのままにする（何もしない）
    }

    return file;
  }

  static Future<void> appendFavoriteWord({
    required DateTime date,
    required String text,
    Directory? directory,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;

    final source = await _favoriteWordsSource(directory);
    await _modifyFavorites(
      source,
      () => _appendFavoriteWord(source, date, trimmed),
    );
  }

  static Future<void> _appendFavoriteWord(
    File source,
    DateTime date,
    String trimmed,
  ) async {
    await _favoriteWordsBackup(source).exists();
    if (await source.exists()) _parseFavoriteWords(await source.readAsString());
    final file = await getFavoriteWordsFile(directory: source.parent);
    final createdAt = DateTime.now().toIso8601String();
    final dateStr = DateFormat('yyyy/MM/dd').format(date);

    final safeText = trimmed.replaceAll('\n', ' ').replaceAll('\r', ' ');

    final csvLineRaw = const ListToCsvConverter(eol: '\n').convert([
      [createdAt, dateStr, safeText]
    ]);

// ✅ 末尾改行を必ず付与
    final csvLine = csvLineRaw.endsWith('\n') ? csvLineRaw : '$csvLineRaw\n';

    try {
      // ✅ もし末尾が改行で終わっていないファイルなら、先に改行を足してから append
      // （過去に "...\n2026-..." の行連結が起きると、CsvToListConverter が死にます）
      if (await file.exists()) {
        final len0 = await file.length();
        if (len0 > 0) {
          final raf = await file.open(mode: FileMode.read);
          try {
            // 最後の1バイトを見る
            await raf.setPosition(len0 - 1);
            final lastByte = await raf.readByte();
            if (lastByte != 10 /* \n */) {
              await file.writeAsString('\n', mode: FileMode.append);
            }
          } finally {
            await raf.close();
          }
        }
      }

      // ✅ 本体追記
      await file.writeAsString(csvLine, mode: FileMode.append, flush: true);

      // ✅ 念のため：書けたかチェック（長さが増えているか）
      final len = await file.length();
      if (len <= 'createdAt,date,text\n'.length) {
        throw Exception('favorite_words.csv length not increased');
      }
    } catch (_) {
      rethrow;
    }


    if (kDebugMode) {
      debugPrint('[fav] saved');
    }
  }


  // ✅ favorite_words.csv を安全に読み込む（カンマ/改行混入でも壊れにくい）
// 戻り値の型は、あなたの _items に入れている型に合わせてください。
// ここでは Map<String, String> で返します（createdAt/date/text）。
  static Future<List<Map<String, String>>> loadFavoriteWords({Directory? directory}) async {
    final file = await _favoriteWordsSource(directory);
    if (!await file.exists()) return [];
    final records = _parseFavoriteWords(await file.readAsString());
    return records.map((record) => record.fields).toList()
      ..sort((a, b) => b['createdAt']!.compareTo(a['createdAt']!));
  }

  static final _quotedFavoriteText = RegExp(
    r'"((?:[^"]|"")*)"[ \t]*\r?(?=\n|$)',
  );
  static final _favoriteContinuationRow = RegExp(r'\n[^,\n]*T[^,\n]*,[^,\n]+,');

  static List<({int start, int end, Map<String, String> fields})>
      _parseFavoriteWords(String raw) {
    final items = <({int start, int end, Map<String, String> fields})>[];

    var offset = raw.startsWith('\uFEFF') ? 1 : 0;
    while (offset < raw.length) {
      final start = offset;
      final newline = raw.indexOf('\n', start);
      final end = newline < 0 ? raw.length : newline;
      final line = raw.substring(start, end);
      offset = newline < 0 ? end : end + 1;
      final s = line.trim();
      if (s.isEmpty) continue;
      if (s == 'createdAt,date,text') continue;

      // ★ 先頭2カンマだけで分割
      final i1 = s.indexOf(',');
      if (i1 < 0) throw const FormatException('Invalid favorites record');
      final i2 = s.indexOf(',', i1 + 1);
      if (i2 < 0) throw const FormatException('Invalid favorites record');

      final createdAt = s.substring(0, i1).trim();
      final date = s.substring(i1 + 1, i2).trim();
      var text = s.substring(i2 + 1).trim();

      if (!createdAt.contains('T') || date.isEmpty || text.isEmpty) {
        throw const FormatException('Invalid favorites record');
      }

      // Only decode a complete CSV field. Preserve legacy raw text otherwise.
      if (text.startsWith('"')) {
        final fieldStart =
            start + line.length - line.trimLeft().length + i2 + 1;
        final quoted = _quotedFavoriteText.matchAsPrefix(raw, fieldStart);
        if (quoted != null) {
          final encoded = quoted.group(1)!;
          if (_favoriteContinuationRow.hasMatch(encoded)) {
            throw const FormatException('Ambiguous multiline favorite record');
          }
          text = encoded.replaceAll('""', '"');
          offset = quoted.end == raw.length ? quoted.end : quoted.end + 1;
        }
      }

      items.add((
        start: start,
        end: offset,
        fields: {'createdAt': createdAt, 'date': date, 'text': text},
      ));
    }

    return items;
  }

  static final _favoriteWrites = <String>{};

  static Future<void> _modifyFavorites(
    File file,
    Future<void> Function() operation,
  ) async {
    if (!_favoriteWrites.add(file.path)) {
      throw const FileSystemException('Favorites update already in progress');
    }
    try {
      await operation();
    } finally {
      _favoriteWrites.remove(file.path);
    }
  }

  // Utf8Decoder removes an initial BOM. Preserve it in the editable view.
  static String _favoriteCsvText(List<int> bytes) {
    final text = utf8.decode(bytes);
    final hasBom = bytes.length >= 3 &&
        bytes[0] == 0xef && bytes[1] == 0xbb && bytes[2] == 0xbf;
    return hasBom ? '\uFEFF$text' : text;
  }

  static Future<void> deleteFavoriteWord({
    required String createdAt,
    Directory? directory,
  }) async {
    final file = await _favoriteWordsSource(directory);
    await _modifyFavorites(file, () async {
      final backup = _favoriteWordsBackup(file);
      await backup.exists();
      if (!await file.exists()) return;
      final bytes = await file.readAsBytes();
      final original = _favoriteCsvText(bytes);
      final records = _parseFavoriteWords(original);
      final ids = records.map((record) => record.fields['createdAt']).toList();
      if (ids.toSet().length != ids.length) {
        throw const FormatException('Duplicate favorite record ID');
      }
      final index = ids.indexOf(createdAt);
      if (index < 0) return;
      final target = records[index];
      final edited = original.replaceRange(target.start, target.end, '');
      final remaining = [...records]..removeAt(index);
      final parsed = _parseFavoriteWords(edited);
      if (parsed.length != remaining.length ||
          !Iterable<int>.generate(parsed.length).every(
            (i) => mapEquals(parsed[i].fields, remaining[i].fields),
          )) {
        throw const FormatException('Favorites boundaries changed after deletion');
      }
      await _replaceFavoriteCsv(file, backup, bytes, edited);
    });
  }

  static Future<void> repairFavoriteWordsCsvIfNeeded({
    Directory? directory,
  }) async {
    final file = await _favoriteWordsSource(directory);
    await _modifyFavorites(file, () async {
      final backup = _favoriteWordsBackup(file);
      await backup.exists();
      if (!await file.exists()) return;
      final bytes = await file.readAsBytes();
      final original = _favoriteCsvText(bytes);
      _parseFavoriteWords(original);
      const header = 'createdAt,date,text';
      final start = original.startsWith('\uFEFF') ? 1 : 0;
      final newline = original.indexOf('\n', start);
      final first = original.substring(start, newline < 0 ? null : newline);
      if (first.trim() == header) return;
      // Only restore the missing header. Leave all original bytes in place.
      final edited = original.replaceRange(start, start, '$header\n');
      await _replaceFavoriteCsv(file, backup, bytes, edited);
    });
  }

  static Future<void> _replaceFavoriteCsv(
    File file,
    File backup,
    List<int> original,
    String edited,
  ) async {
    _parseFavoriteWords(edited);
    final boundary = DataFileBoundary(file.parent);
    final stage = await boundary
        .checkDirectory(file.parent.path)
        .createTemp('.favorites-');
    final folder = p.basename(stage.path);
    final replacement = boundary.file('$folder/replacement');
    final backupCandidate = boundary.file('$folder/original');
    try {
      final editedBytes = utf8.encode(edited);
      await replacement.create(exclusive: true);
      await replacement.writeAsBytes(editedBytes, flush: true);
      if (!listEquals(await replacement.readAsBytes(), editedBytes)) {
        throw const FileSystemException('Unverified favorites replacement');
      }
      if (!await backup.exists()) {
        await backupCandidate.create(exclusive: true);
        await backupCandidate.writeAsBytes(original, flush: true);
        if (!listEquals(await backupCandidate.readAsBytes(), original)) {
          throw const FileSystemException('Favorites backup could not be verified');
        }
        if (!await backup.exists()) await backupCandidate.rename(backup.path);
      }
      if (!listEquals(await file.readAsBytes(), original)) {
        throw const FileSystemException('Favorites changed during update');
      }
      await replacement.rename(file.path);
    } finally {
      await boundary.removeDirectory(stage);
    }
  }



// コメントの表示用サニタイズ
//  - 「追伸：メモの『（未入力）』、大切にできると良さそうです。」のような
//    ワンパターン文章を削る
  // AIコメント表示前のサニタイズ（履歴も含めてすべてここを通す）
  // 追伸の「（未入力）」行や古いテンプレの末尾を整理する
  static String sanitizeCommentForDisplay(String raw) {
    if (raw.isEmpty) return raw;

    var s = raw;

    // ▼パターン1: 「追伸：……（未入力）……」の行を丸ごと削除
    final pattern1 = RegExp(
      r'^\s*追伸：.*?（未入力）.*$',
      multiLine: true,
    );
    s = s.replaceAll(pattern1, '').trim();

    // ▼パターン2:
    // 「追伸：◯◯◯大切にできると良さそうです。」系を
    // 「追伸：◯◯◯。」に整形
    final pattern2 = RegExp(
      r'追伸：([^。]*?)大切にできると良さそうです。?',
      multiLine: true,
    );

    s = s.replaceAllMapped(pattern2, (match) {
      var before = match.group(1)?.trim() ?? '';

      // 末尾が「、」「。」で終わっていたら一度削る
      before = before.replaceAll(RegExp(r'[、。]+$'), '');

      if (before.isEmpty) {
        // 何も残らなければ追伸行ごと消す
        return '';
      }

      // 「追伸：◯◯。」という形に統一
      return '追伸：$before。';
    }).trim();

    // ▼パターン3: 古い「追伸：メモの「◯◯◯」。」形式を自然な文にする
    final pattern3 = RegExp(
      r'追伸：メモの「([^」]+)」。?',
      multiLine: true,
    );
    s = s.replaceAllMapped(pattern3, (m) {
      final cue = (m.group(1) ?? '').trim();
      if (cue.isEmpty) {
        // メモが空っぽの場合は追伸まるごと削除
        return '';
      }
      return '追伸：メモの「$cue」、大事な視点ですね。';
    }).trim();

    return s;
  }






  static Future<bool> isCommentAlreadySaved({
    required String date,
    required String type,
  }) async {
    final row = await loadAiCommentForGeneration(date: date, type: type);
    return row != null && row.isNotEmpty;
  }

  static Future<String?> getSavedCommentLatest({
    required String date,
    required String type,
  }) async {
    final file = await getAiCommentLogFile();
    if (!await file.exists()) return null;

    // 末尾(=新しい)から探すことで同日重複時に“最後勝ち”
    final rows = const CsvToListConverter().convert(await file.readAsString(), eol: '\n');
    for (int i = rows.length - 1; i >= 1; i--) {
      final row = rows[i];
      if (row.length >= 3 &&
          row[0].toString().trim() == date &&
          row[1].toString().trim() == type) {
        return row[2].toString();
      }
    }
    return null;
  }
// CSVをList<Map<String, String>>形式で読み込む（ヘッダーあり）
  //CSVの全行（ヘッダー以外）を「列名 → 値」のマップ形式で扱えるようにする
  static Future<List<Map<String, String>>> loadCsvAsMaps(File file) async {
    final checked = await LegacyDataBoundary.checkedFile(file.parent, p.basename(file.path));
    final content = await checked.readAsLines();
    if (content.length < 2) return [];

    final headers = content.first.split(',');
    return content.skip(1).map((line) {
      final values = line.split(',');
      return Map.fromIterables(headers, values);
    }).toList();
  }

  static Future<DateTime?> getLatestDate(File file) async {
    if (!await file.exists()) return null;
    final rows = await file.readAsLines();
    final dateFormat = DateFormat('yyyy/MM/dd');
    List<DateTime> dates = [];

    for (final line in rows.skip(1)) {
      final values = line.split(',');
      try {
        final date = dateFormat.parse(values[0]);
        dates.add(date);
      } catch (_) {}
    }

    dates.sort((a, b) => b.compareTo(a));
    return dates.isNotEmpty ? dates.first : null;
  }

  static Future<bool> hasDataForDate(DateTime date) async {
    final rows = await loadCsvRows();
    final targetDateStr = DateFormat('yyyy/MM/dd').format(date);
    return rows.any((row) => row.isNotEmpty && row[0] == targetDateStr);
  }


  // CSV全行取得
  static Future<List<List<String>>> loadCsvRows({bool readOnly = false}) async {
    // ❷ これなら存在しなくても自動配置→読み込み
    return await loadLatestCsvData('HappinessLevelDB1_v2.csv', readOnly: readOnly);
  }

// 指定日付のデータのみ取得（DateTime引数対応）
  static Future<List<List<String>>> loadCsvDataForDate(DateTime date) async {
    final rows = await loadCsvRows();
    final dateStr = DateFormat('yyyy/MM/dd').format(date);
    return rows.where((row) => row.isNotEmpty && row[0] == dateStr).toList();
  }

  static Future<List<String>> loadGratitudeForDate(DateTime date, {bool readOnly = false}) async {
    final rows = await loadCsvRows(readOnly: readOnly);
    final targetDateStr = DateFormat('yyyy/MM/dd').format(date);
    for (final row in rows) {
      if (row.isNotEmpty && row[0] == targetDateStr) {
        return [row[14], row[15], row[16]];
      }
    }
    return [];
  }
  static Future<String> loadHappinessScoreForDate(DateTime date, {bool readOnly = false}) async {
    final rows = await loadCsvRows(readOnly: readOnly);
    final targetDateStr = DateFormat('yyyy/MM/dd').format(date);
    for (final row in rows) {
      if (row.isNotEmpty && row[0] == targetDateStr) {
        return row[1];
      }
    }
    return '';
  }
  // レーダーは「睡眠の質 / ウォーキング時間 / ストレッチ時間 / 感謝数」
  static Future<List<double>> loadRadarScoresForDate(DateTime date, {bool readOnly = false}) async {
    final rows = await loadCsvRows(readOnly: readOnly);
    final targetDateStr = DateFormat('yyyy/MM/dd').format(date);
    for (final row in rows) {
      if (row.isNotEmpty && row[0] == targetDateStr) {
        return [
          double.tryParse(row[4]) ?? 0.0, // 睡眠の質
          double.tryParse(row[3]) ?? 0.0, // ウォーキング
          double.tryParse(row[2]) ?? 0.0, // ストレッチ
        //  double.tryParse(row[13]) ?? 0.0, // 感謝件数
        ];
      }
    }
    return [];
  }

  /// {date, type, comment, ...} をキー(date+type)でUPSERTする
  /// {date, type, comment, ...} をキー(date+type)でUPSERTする
  static Future<void> upsertAiCommentLog(Map<String, String> row) async {
    await LegacyDataBoundary.requireLegacy();
    final all = await loadAiCommentLog();

    final String keyDate = _normalizeAiLogDate(row['date'] ?? '');
    final String keyType = (row['type'] ?? '').trim().toLowerCase();

    if (keyDate.isEmpty) {
      debugPrint('⚠️ upsertAiCommentLog skipped: invalid date');
      return;
    }
    if (!_isValidAiLogType(keyType)) {
      debugPrint('⚠️ upsertAiCommentLog skipped: invalid type');
      return;
    }

    final List<Map<String, String>> filtered = all.where((r) {
      final existingDate = _normalizeAiLogDate(r['date'] ?? '');
      final existingType = (r['type'] ?? '').trim().toLowerCase();
      return existingDate != keyDate || existingType != keyType;
    }).toList();

    final Map<String, String> normalizedRow = <String, String>{
      'date': keyDate,
      'type': keyType,
      'comment': (row['comment'] ?? '').toString(),
      'score': (row['score'] ?? '').toString(),
      'sleep': (row['sleep'] ?? '').toString(),
      'walk': (row['walk'] ?? '').toString(),
      'gratitude1': (row['gratitude1'] ?? '').toString(),
      'gratitude2': (row['gratitude2'] ?? '').toString(),
      'gratitude3': (row['gratitude3'] ?? '').toString(),
      'memo': (row['memo'] ?? '').toString(),
    };

    filtered.add(normalizedRow);

    await writeAiCommentLog(_normalizeAiCommentRows(filtered));
  }

  
  // 小文字ヘッダのAIコメントログ（date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo）
  // 小文字ヘッダのAIコメントログ（date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo）
  // 小文字ヘッダのAIコメントログ（date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo）
  // 小文字ヘッダのAIコメントログ（date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo）
  // 小文字ヘッダのAIコメントログ（date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo）
  static Future<void> saveAiCommentLog(List<Map<String, String>> rows) async {
    await LegacyDataBoundary.requireLegacy();
    final file = await getAiCommentLogFilePathOnly();

    await backupAiCommentLogBeforeWrite();

    final normalizedRows = _normalizeAiCommentRows(rows);

    final List<List<dynamic>> data = <List<dynamic>>[
      _aiCommentLogHeader,
      ...normalizedRows.map((r) {
        return _aiCommentLogHeader.map((h) {
          return (r[h] ?? '').toString();
        }).toList();
      }),
    ];

    final String csvText = const ListToCsvConverter().convert(data);
    final tmpFile = await LegacyDataBoundary.aiFile(file.parent, '${p.basename(file.path)}.tmp');
    await tmpFile.writeAsString(csvText, flush: true);
    await tmpFile.rename(file.path);

    await backupAiCommentLogAfterWrite();
  }

// 完全一致でその日を返す。無ければ null
  static Map<String, String>? findRowByDateExact(
      List<Map<String, String>> rows,
      DateTime date,
      ) {
    final target = DateFormat('yyyy/MM/dd').format(date);
    try {
      return rows.firstWhere(
            (r) => (r['日付'] ?? '').trim() == target,
      );
    } catch (_) {
      return null;
    }
  }
  /// メインCSV: 「日付に完全一致する1行」を返す（無ければ null）
  /// rows: List<List<dynamic>> 形式（先頭行にヘッダー想定）
  static Map<String, String>? getRowByExactDate(List<List<dynamic>> rows, DateTime d) {
    final target = DateFormat('yyyy/MM/dd').format(d);
    if (rows.isEmpty) return null;

    final header = rows.first.map((e) => e.toString()).toList();
    final idxDate = header.indexOf('日付');
    if (idxDate < 0) return null;

    for (int i = 1; i < rows.length; i++) {
      final r = rows[i];
      if (idxDate < r.length && r[idxDate].toString().trim() == target) {
        // Map<String, String> に揃える
        final m = <String, String>{};
        for (int c = 0; c < header.length && c < r.length; c++) {
          m[header[c]] = r[c].toString();
        }
        return m;
      }
    }
    return null;
  }

  static Future<bool> _waitUntilAiCommentLogWritable() async {
    const int maxRetry = 10;
    const Duration delay = Duration(milliseconds: 200);

    for (int i = 0; i < maxRetry; i++) {
      if (!_isWritingAiCommentLog) {
        return true;
      }
      await Future<void>.delayed(delay);
    }

    return !_isWritingAiCommentLog;
  }



// 小文字ヘッダのAIコメントログを上書き保存するユーティリティ
// 受け取り: rows = List<Map<String,String>>  （キーは 'date','type','comment',...）
// 小文字ヘッダのAIコメントログを上書き保存するユーティリティ
// 受け取り: rows = List<Map<String,String>>  （キーは 'date','type','comment',...）
  static Future<void> writeAiCommentLog(List<Map<String, String>> rows) async {
    await LegacyDataBoundary.requireLegacy();
    final file = await getAiCommentLogFilePathOnly();

    await backupAiCommentLogBeforeWrite();

    final normalizedRows = _normalizeAiCommentRows(rows);

    // ★ 既存ログ件数を取得
    final existingRows = await loadAiCommentLog();

    // ★ 既存が十分あるのに、新規書き込みが少なすぎる場合は中止
    if (existingRows.length >= 50 && normalizedRows.length < 10) {
      debugPrint(
        '⚠️ writeAiCommentLog aborted: suspicious shrink '
            'existing=${existingRows.length} new=${normalizedRows.length}',
      );
      return;
    }

    // ★ 半分以下に激減する場合も中止
    if (existingRows.length >= 20 &&
        normalizedRows.length < (existingRows.length / 2).floor()) {
      debugPrint(
        '⚠️ writeAiCommentLog aborted: massive shrink '
            'existing=${existingRows.length} new=${normalizedRows.length}',
      );
      return;
    }

    final List<List<dynamic>> data = <List<dynamic>>[
      _aiCommentLogHeader,
      ...normalizedRows.map((r) {
        return _aiCommentLogHeader.map((h) {
          return _sanitizeAiLogCell((r[h] ?? '').toString());
        }).toList();
      }),
    ];

    final String csvText = const ListToCsvConverter().convert(data);
    final tmpFile = await LegacyDataBoundary.aiFile(file.parent, '${p.basename(file.path)}.tmp');
    await tmpFile.writeAsString(csvText, flush: true);
    await tmpFile.rename(file.path);

    await backupAiCommentLogAfterWrite();

    debugPrint('✅ writeAiCommentLog success: wrote ${normalizedRows.length} rows');
  }



  Future<List<Map<String, dynamic>>> loadDailyRecordsInRange(
      DateTime start, DateTime end,
      ) async {
    final file = await CsvLoader.getAiCommentLogFile();
    final rows = await CsvLoader.loadCsvAsMaps(file);


 //   final file = await getCsvFile();
// final rows = await loadCsv(file);
    final s = fmtYMD(asYMD(start));
    final e = fmtYMD(asYMD(end));
    return rows.where((r) {
      final raw = (r['date'] ?? '').toString().trim();
      if (raw.isEmpty) return false;
      final d = asYMD(parseYMD(raw));
      final ds = fmtYMD(d);
      return (ds.compareTo(s) >= 0) && (ds.compareTo(e) <= 0);
    }).toList();
  }


  /// Map<String,String> 行（通常の loadCsv の戻り）から感謝数を数える
  static int gratitudeCountFromMap(Map<String, String> m) {
    int c = 0;
    for (final k in const ['感謝1', '感謝2', '感謝3']) {
      if ((m[k] ?? '').trim().isNotEmpty) c++;
    }
    return c;
  }

// 末尾に追加
  /// 感謝数を「感謝1〜3の非空数」で再計算して返す（列の揺れにも強い）
  static int gratitudeCountFromRow(Map<String, String> row) {
    final g1 = (row['感謝1'] ?? row['gratitude1'] ?? '').trim();
    final g2 = (row['感謝2'] ?? row['gratitude2'] ?? '').trim();
    final g3 = (row['感謝3'] ?? row['gratitude3'] ?? '').trim();
    return [g1, g2, g3].where((s) => s.isNotEmpty).length;
  }

  /// 指定日の行を読み、gratitudeCountFromRow で再計算して返す
  static Future<int> loadGratitudeCountForDate(DateTime date) async {
    final f = DateFormat('yyyy/MM/dd');
    final rows = await loadCsv('HappinessLevelDB1_v2.csv');
    final target = rows.firstWhere(
          (r) => (r['日付'] ?? '').trim() == f.format(date),
      orElse: () => <String, String>{},
    );
    if (target.isEmpty) return 0;
    return gratitudeCountFromRow(target);
  }
// utils/csv_loader.dart のクラス内に追加
  static List<dynamic>? pickBestRowForDate(
      List<List<dynamic>> rows,
      String ymd, // 'YYYY/MM/DD'
      ) {
    if (rows.isEmpty) return null;
    final header = rows.first.map((e) => e.toString().trim()).toList();
    final memoIdx = header.indexOf('memo');

    List<dynamic>? candidate;
    for (final raw in rows.skip(1)) {
      final r = raw.map((e) => e?.toString() ?? '').toList();
      if (r.isEmpty) continue;
      if (r[0].toString().trim() != ymd) continue;
      if (candidate == null) {
        candidate = r;
      } else if (memoIdx >= 0) {
        final curHasMemo = candidate.length > memoIdx && candidate[memoIdx].toString().trim().isNotEmpty;
        final newHasMemo = r.length > memoIdx && r[memoIdx].toString().trim().isNotEmpty;
        if (!curHasMemo && newHasMemo) candidate = r;
      }
    }
    return candidate;
  }
// 例: CsvLoader クラス内に追記
  static String _normDateStr(String s) {
    final t = s.trim().replaceAll('-', '/');
    final p = t.split('/');
    if (p.length != 3) return s.trim();
    return '${p[0].padLeft(4,'0')}/${p[1].padLeft(2,'0')}/${p[2].padLeft(2,'0')}';
  }

  /// 入力: 任意の列名Map（ja/en混在OK）
  /// 出力: 仕様で固定した“正規化キー”のMap
  ///   date, score, stretch, walk, sleep_quality, sleep_h, sleep_m,
  ///   fall_asleep, deep_sleep, wake_feel, motivation,
  ///   gratitude_count, gratitude1, gratitude2, gratitude3, memo
  static Map<String, String> normalizeRow(Map<String, String> row) {
    String pick(List<String> keys) {
      for (final k in keys) {
        final v = row[k];
        if (v != null && v.trim().isNotEmpty) return v.trim();
      }
      return '';
    }

    final m = <String, String>{
      'date'            : pick(['日付','date']),
      'score'           : pick(['幸せ感レベル','score']),
      'stretch'         : pick(['ストレッチ時間','stretch']),
      'walk'            : pick(['ウォーキング時間','walk']),
      'sleep_quality'   : pick(['睡眠の質','sleep_quality']),
      'sleep_h'         : pick(['睡眠時間（時間）','睡眠時間(時間)','睡眠時間（時）','sleep_h']),
      'sleep_m'         : pick(['睡眠時間（分）','睡眠時間(分)','sleep_m']),
      'fall_asleep'     : pick(['寝付き満足度','寝つき満足度','寝付きの満足度','fall_asleep']),
      'deep_sleep'      : pick(['深い睡眠感','deep_sleep']),
      'wake_feel'       : pick(['目覚め感','wake_feel']),
      'motivation'      : pick(['モチベーション','motivation']),
      'gratitude_count' : pick(['感謝数','gratitude_count']),
      'gratitude1'      : pick(['感謝1','gratitude1']),
      'gratitude2'      : pick(['感謝2','gratitude2']),
      'gratitude3'      : pick(['感謝3','gratitude3']),
      'memo'            : pick(['memo','メモ','今日のひとことメモ','one_line_memo']),
    };

    // 日付は yyyy/MM/dd に統一
    m['date'] = _normDateStr(m['date'] ?? '');

    // 感謝数は“空でない感謝の数”に再計算（0/1/2/3）
    final g1 = m['gratitude1']?.trim() ?? '';
    final g2 = m['gratitude2']?.trim() ?? '';
    final g3 = m['gratitude3']?.trim() ?? '';
    final cnt = [g1,g2,g3].where((e) => e.isNotEmpty).length;
    m['gratitude_count'] = cnt.toString();

    return m;
  }
  /// 既存CSVに対して、取り込みCSVを「空で上書きしない」方針で安全マージします。
  /// - 既存に無い日付は新規追加
  /// - 既存にある日付はフィールド毎に非空優先（空文字は上書きしない）
  /// - 感謝数は 感謝1〜3 の非空件数から再計算
  /// - 最終的に公式ヘッダ順＆日付昇順で保存
  static Future<void> importCsvSafely(File pickedFile) async {
    await LegacyDataBoundary.requireLegacy();
    // ★ 関数の先頭ログ（リクエストされた “開始ログ”）
    debugPrint('[IMPORT] safe_merge_started');

    // 1) 取り込むCSVを Map<List> に（列名ゆれに強い）
    final importedMaps = await loadCsvAsMaps(pickedFile);
    if (importedMaps.isEmpty) {
      debugPrint('[IMPORT] no rows in picked file');
      return;
    }

    // 2) 既存CSVを読み出して Map に（公式ヘッダ順に近づける）
    final existingMatrix = await loadLatestCsvData('HappinessLevelDB1_v2.csv');
    final csvText = const ListToCsvConverter().convert(
      mergeDailyImport(existingMatrix, importedMaps),
    );
    final file = await getCsvFile();
    await file.writeAsString(csvText, flush: true);final tmpFile = DataFileBoundary(file.parent).file('${p.basename(file.path)}.tmp');
    await tmpFile.writeAsString(csvText, flush: true);
    await tmpFile.rename(file.path);
    debugPrint('[IMPORT] importCsvSafely: done');
  }

  static List<List<String>> mergeDailyImport(
    List<List<String>> existingMatrix,
    List<Map<String, String>> importedMaps,
  ) {
    final existingHeader = existingMatrix.isNotEmpty
        ? existingMatrix.first.map((e) => e.toString()).toList()
        : header;
    final existingRows = <Map<String, String>>[];

    for (final row in existingMatrix.skip(1)) {
      final m = <String, String>{};
      for (int i = 0; i < existingHeader.length && i < row.length; i++) {
        m[existingHeader[i]] = row[i].toString();
      }
      final ymd = (m['日付'] ?? '').trim();
      if (ymd.isNotEmpty) {
        existingRows.add(m);
      }
    }

    // 3) 日付正規化ヘルパ（yyyy/MM/dd）
    String _normYmd(String s) {
      final t = s.trim();
      if (t.isEmpty) return '';
      final only = t.replaceAll(RegExp(r'[^0-9]'), '');
      if (only.length < 8) return t; // どうしても無理なら原文
      final y = only.substring(0, 4);
      final m = only.substring(4, 6);
      final d = only.substring(6, 8);
      return '$y/$m/$d';
    }

    // 4) 既存を日付キーで索引化
    final byDate = <String, Map<String, String>>{};
    for (final r in existingRows) {
      final key = _normYmd(r['日付'] ?? '');
      if (key.isEmpty) continue;
      byDate[key] = {
        for (final h in header) h: (r[h] ?? '').toString(),
        '日付': key,
      };
    }

    // 5) 取り込み側：正規化（あなたの normalizeRow を再利用）
    Map<String, String> _toCanon(Map<String, String> raw) {
      final n = normalizeRow(raw); // date, score, stretch, walk, sleep_quality, memo, gratitude1..3 など
      return <String, String>{
        '日付'                 : (n['date'] ?? '').toString(),
        '幸せ感レベル'         : (n['score'] ?? '').toString(),
        'ストレッチ時間'       : (n['stretch'] ?? '').toString(),
        'ウォーキング時間'     : (n['walk'] ?? '').toString(),
        '睡眠の質'             : (n['sleep_quality'] ?? '').toString(),
        '睡眠時間（時間換算）' : (n['sleep_h'] ?? '').toString(),
        '睡眠時間（分換算）'   : (n['sleep_m'] ?? '').toString(),
        '睡眠時間（時間）'     : (n['sleep_h'] ?? '').toString(),  // 旧列互換（残してOK）
        '睡眠時間（分）'       : (n['sleep_m'] ?? '').toString(),
        '寝付き満足度'         : (n['fall_asleep'] ?? '').toString(),
        '深い睡眠感'           : (n['deep_sleep'] ?? '').toString(),
        '目覚め感'             : (n['wake_feel'] ?? '').toString(),
        'モチベーション'       : (n['motivation'] ?? '').toString(),
        '感謝数'               : (n['gratitude_count'] ?? '').toString(),
        '感謝1'                : (n['gratitude1'] ?? '').toString(),
        '感謝2'                : (n['gratitude2'] ?? '').toString(),
        '感謝3'                : (n['gratitude3'] ?? '').toString(),
        'memo'                 : (n['memo'] ?? '').toString(),
      };
    }

    // 6) マージ規則（空文字で既存を潰さない／memo/感謝は情報量多い方）
    Map<String, String> _mergeRow(Map<String, String> base, Map<String, String> inc) {
      final out = Map<String, String>.from(base);
      for (final k in header) {
        final cur = (out[k] ?? '').trim();
        final add = (inc[k] ?? '').trim();
        if (add.isEmpty) {
          // 空は上書き禁止
          continue;
        }
        if (k == 'memo') {
          if (add.length > cur.length) out[k] = add;
        } else if (k == '感謝1' || k == '感謝2' || k == '感謝3') {
          if (cur.isEmpty || add.length > cur.length) out[k] = add;
        } else {
          if (cur.isEmpty) out[k] = add;
        }
      }
      // 感謝数を再計算
      out['感謝数'] = gratitudeCountFromRow(out).toString();
      return out;
    }

    // 7) 取り込みCSVを既存へ反映（空で上書きしない・未指定は触らない）
        for (final raw in importedMaps) {
          // 列名ゆれ→正規化（ja/en混在OK）
          final incCanon = _toCanon(raw);
          // 取り込み側の値で「null/''/'-'」はすべて空文字に統一しておく
          incCanon.updateAll((k, v) => _isEmptyCell(v) ? '' : v.trim());

          final ymd = _normYmd(incCanon['日付'] ?? '');
          if (ymd.isEmpty) continue;

          final exists = byDate.containsKey(ymd);
          if (!exists) {
            // 新規追加：公式ヘッダ順だけを埋め、空は ''（'-' は使わない）
            final added = <String, String>{ for (final h in header) h: (incCanon[h] ?? '') };
            added['日付'] = ymd;
            // 感謝数は感謝1〜3の非空件数から再計算
            added['感謝数'] = gratitudeCountFromRow(added).toString();
            byDate[ymd] = added;
            debugPrint('[IMPORT] row_added');
            continue;
          }

          // 既存あり → フィールド単位で「空で上書きしない」マージ
          final dst = byDate[ymd]!;
          for (final key in header) {
            final incoming = (incCanon[key] ?? '');
            final current  = (dst[key] ?? '');
            dst[key] = _preferNonEmpty(current, incoming);
          }
          // 感謝数は感謝1〜3の内容から再計算（全て空のときだけ 0）
          dst['感謝数'] = gratitudeCountFromRow(dst).toString();
          debugPrint('[IMPORT] row_merged');
        }

    // 8) 日付昇順で整形→保存
    final dates = byDate.keys.toList()..sort();
    final rows = <List<String>>[List<String>.from(header)];
    for (final d in dates) {
      final m = byDate[d]!;
      rows.add(header.map((h) => (m[h] ?? '').toString()).toList());
    }

    return rows;
  }

  /// 既存 ai_comment_log.csv の後処理（安全停止版）
  /// 現在は multiline CSV を壊すリスクがあるため無効化
  static Future<int> fixAiLogTailPhrases() async {
    debugPrint('⚠️ fixAiLogTailPhrases is disabled to avoid breaking multiline CSV.');
    return 0;
  }


// --- isolate で CSV を読む（UIブロック回避） ---
  Future<void> backupAiCommentLog() async {
    await LegacyDataBoundary.requireLegacy();
    final file = await getAiCommentLogFile();
    final backup = await getAiCommentBackupFile();

    if (await file.exists()) {
      await file.copy(backup.path);
      debugPrint("AI comment log backup created");
    }
  }
  static Future<File> getAiCommentLogFilePathOnly() async {
    await LegacyDataBoundary.requireLegacy();
    final dir = await getApplicationDocumentsDirectory();
    return LegacyDataBoundary.aiFile(dir, AiHistoryStore.mainFile);
  }


}

