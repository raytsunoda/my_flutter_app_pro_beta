import '../services/managed_product_platform.dart';
import '../services/ai_consent.dart';
import '../widgets/ai_privacy_controls.dart';
import '../l10n/ai_result_message.dart';
import '../services/managed_app_data.dart';
import '../services/ai_history_store.dart';
import '../services/ai_history_generation_service.dart';
import '../utils/csv_loader.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:csv/csv.dart';
import '../screens/one_day_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../gen_l10n/app_localizations.dart';
//import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import '../services/ai_comment_service.dart';
import 'dart:async';
import '../ui/app_theme_colors.dart';


class ManualInputView extends StatefulWidget {
  final VoidCallback? onSaved;
  final List<List<dynamic>>? csvData;
  final Map<String, dynamic>? selectedRow;

  const ManualInputView({
    super.key,
    this.onSaved,
    required this.csvData,
    required this.selectedRow,
  });

  @override
  State<ManualInputView> createState() => _ManualInputViewState();
}

class _ManualInputViewState extends State<ManualInputView> {
  DateTime selectedDate = DateTime.now();
  int stretchDuration = 0;
  int walkingDuration = 0;
  double sleepQuality = 0.0;
  int sleepHours = 0;
  int sleepMinutes = 0;
  int fallingAsleepSatisfaction = 0;
  int deepSleepFeeling = 0;
  int wakeUpFeeling = 0;
  int motivation = 0;
  int threeAppreciations = 0;

  final appreciation1Controller = TextEditingController();
  final appreciation2Controller = TextEditingController();
  final appreciation3Controller = TextEditingController();

  bool isConfirmed = false;

  bool _isSaving = false;

  String _loadingMessage = '';
  Timer? _loadingTimer;


  String get _draftKey =>
      'daily_draft_${DateFormat('yyyy-MM-dd').format(selectedDate)}';

  @override
  void initState() {
    super.initState();
    _loadDraft();
  }

  Future<void> _saveDraft() async {
    final managed = ManagedAppScope.of(context);

    final draft = <String, dynamic>{
      'stretchDuration': stretchDuration,
      'walkingDuration': walkingDuration,
      'sleepQuality': sleepQuality,
      'sleepHours': sleepHours,
      'sleepMinutes': sleepMinutes,
      'fallingAsleepSatisfaction': fallingAsleepSatisfaction,
      'deepSleepFeeling': deepSleepFeeling,
      'wakeUpFeeling': wakeUpFeeling,
      'motivation': motivation,
      'threeAppreciations': threeAppreciations,
      'appreciation1': appreciation1Controller.text,
      'appreciation2': appreciation2Controller.text,
      'appreciation3': appreciation3Controller.text,
      'memo': memoController.text,
    };

    final encoded = jsonEncode(draft);
    final key = _draftKey;
    final product = ManagedProductScope.of(context);
    if (product != null) {
      final prefs = await ManagedProductScope.preferences(context);
      if (prefs == null || !mounted || key != _draftKey) return;
      await prefs.setString(key, encoded);
    } else if (managed != null) {
      managed.drafts[_draftKey] = encoded;
    } else {
      await (await SharedPreferences.getInstance()).setString(_draftKey, encoded);
    }
  }

  Future<void> _loadDraft() async {
    final managed = ManagedAppScope.of(context);
    final key = _draftKey;
    final prefs = await ManagedProductScope.preferences(context);
    final raw = prefs?.getString(key) ?? (prefs == null ? managed?.drafts[key] : null);
    if (!mounted || key != _draftKey || !ManagedAppScope.stillCurrent(context, managed)) return;

    if (raw == null || raw.isEmpty) return;

    try {
      final draft = jsonDecode(raw) as Map<String, dynamic>;

      if (!mounted) return;

      setState(() {
        stretchDuration = draft['stretchDuration'] ?? stretchDuration;
        walkingDuration = draft['walkingDuration'] ?? walkingDuration;
        sleepQuality =
            (draft['sleepQuality'] as num?)?.toDouble() ?? sleepQuality;
        sleepHours = draft['sleepHours'] ?? sleepHours;
        sleepMinutes = draft['sleepMinutes'] ?? sleepMinutes;
        fallingAsleepSatisfaction =
            draft['fallingAsleepSatisfaction'] ?? fallingAsleepSatisfaction;
        deepSleepFeeling = draft['deepSleepFeeling'] ?? deepSleepFeeling;
        wakeUpFeeling = draft['wakeUpFeeling'] ?? wakeUpFeeling;
        motivation = draft['motivation'] ?? motivation;
        threeAppreciations =
            draft['threeAppreciations'] ?? threeAppreciations;

        appreciation1Controller.text = draft['appreciation1'] ?? '';
        appreciation2Controller.text = draft['appreciation2'] ?? '';
        appreciation3Controller.text = draft['appreciation3'] ?? '';
        memoController.text = draft['memo'] ?? '';
        memoCharCount = memoController.text.length;
      });
    } catch (_) {
      debugPrint('[draft] load_failed');
    }
  }

  Future<void> _clearDraft(String key) async {
    final managed = ManagedAppScope.of(context);
    final product = ManagedProductScope.of(context);
    if (product != null) {
      final prefs = await ManagedProductScope.preferences(context);
      await prefs?.remove(key);
    } else if (managed != null) {
      managed.drafts.remove(key);
    } else {
      await (await SharedPreferences.getInstance()).remove(key);
    }
  }

  void _resetDraftFields() {
    setState(() {
      stretchDuration = 0;
      walkingDuration = 0;
      sleepQuality = 0.0;
      sleepHours = 0;
      sleepMinutes = 0;
      fallingAsleepSatisfaction = 0;
      deepSleepFeeling = 0;
      wakeUpFeeling = 0;
      motivation = 0;
      threeAppreciations = 0;

      appreciation1Controller.clear();
      appreciation2Controller.clear();
      appreciation3Controller.clear();
      memoController.clear();
      memoCharCount = 0;

      isConfirmed = false;
    });
  }



  Future<void> saveEntry() async {
    if (_isSaving) return;

    final t = AppLocalizations.of(context)!;

    setState(() {
      _isSaving = true;
    });
    _loadingMessage = t.aiThinking;

    _loadingTimer?.cancel();
    _loadingTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isSaving) {
        setState(() {
          _loadingMessage = t.aiGeneratingMessage;
        });
      }
    });

    try {

    final t = AppLocalizations.of(context)!; // ✅ 追加：saveEntry内でも使えるように
    final managed = ManagedAppScope.of(context);
    final request = managed == null
        ? AiConsentRequest.legacy()
        : AiConsentRequest.capture(managed.consent);
    final version = await managed?.daily.readDailyVersion();
    if (!mounted) return;
    final file = managed == null ? await CsvLoader.getCsvFile() : null;
    List<List<dynamic>> csvData = [];

    // ──────────────────────────────
    // ① ファイルが無ければ初期化（ヘッダー付き）
    // ──────────────────────────────
    if (file != null && !await file.exists()) {
      csvData.add([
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
      ]);
      await file.writeAsString(
        const ListToCsvConverter(eol: '\n').convert(csvData),
      );
    }

    // ──────────────────────────────
    // ② 読み込み & 列数補正
    // ──────────────────────────────
    if (file == null) {
      csvData = version == null
          ? [List<dynamic>.of(CsvLoader.header)]
          : List<List<dynamic>>.of(ManagedAppData.decodeDaily(version.bytes));
    } else {
      final content = await file.readAsString();
      csvData = const CsvToListConverter(eol: '\n').convert(content);
    }
    const expectedLen = 18; // ← 感謝3つ + メモで1列増える

    // ヘッダー補正
    if (csvData.isEmpty || csvData.first.length != expectedLen) {
      debugPrint('🔧 ヘッダーを再生成');
      if (csvData.isNotEmpty) csvData.removeAt(0);
      csvData.insert(0, [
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
        'memo',
      ]);
    }

    // データ行補正
    for (int i = 1; i < csvData.length; i++) {
      if (csvData[i].length > expectedLen) {
        csvData[i] = csvData[i].sublist(0, expectedLen);
      } else if (csvData[i].length < expectedLen) {
        csvData[i] = [
          ...csvData[i],
          ...List.filled(expectedLen - csvData[i].length, ''),
        ];
      }
    }

    // ──────────────────────────────
    // ③ 上書き確認
    // ──────────────────────────────
    final formattedDate = DateFormat('yyyy/MM/dd').format(selectedDate);
    final existingIndex = csvData.indexWhere(
      (row) => row.isNotEmpty && (managed == null
          ? row[0].toString().trim()
          : normalizeAiHistoryKey(row[0].toString(), 'daily')?.date) == formattedDate,
    );
    if (existingIndex != -1) {
      final overwrite = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final t = AppLocalizations.of(ctx)!;

          return AlertDialog(
            title: Text(t.dateDuplicateTitle),
            content: Text(t.dateDuplicateMessage),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(t.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(t.overwrite),
              ),
            ],
          );
        },
      );

      if (overwrite != true) return;
      csvData.removeAt(existingIndex);
    }

    // ──────────────────────────────
    // ④ 計算ロジック（修正版）
    // ──────────────────────────────
    if (!mounted || !ManagedAppScope.stillCurrent(context, managed)) return;
    final prefs = await ManagedProductScope.preferences(context);
    if (!mounted || !ManagedAppScope.stillCurrent(context, managed)) return;
    final wStretch = prefs?.getDouble('weightStretch') ?? 0.1;
    final wWalking = prefs?.getDouble('weightWalking') ?? 0.3;
    final wSleep = prefs?.getDouble('weightSleep') ?? 0.3;
    final wAppreciation = prefs?.getDouble('weightAppreciation') ?? 0.3;

    final sleepMinutesTotal = sleepHours * 60 + sleepMinutes;
    final sleepHoursTotal = sleepMinutesTotal / 60.0;

    // 句読点/改行をCSV互換に整える
    String _sanitize(String txt) =>
        txt.replaceAll(RegExp(r'[\r\n]'), ' ').replaceAll(',', '、');

    // 感謝テキスト（3本に揃える）
    final appreciationList = [
      _sanitize(appreciation1Controller.text.trim()),
      _sanitize(appreciation2Controller.text.trim()),
      _sanitize(appreciation3Controller.text.trim()),
    ]..length = 3;

    threeAppreciations = appreciationList.where((e) => e.isNotEmpty).length;

    // 0.0〜1.0に正規化 → 100点満点へ変換するヘルパ
    double _pct(double v) {
      final n = v.isNaN ? 0.0 : v;
      final clamped = n.clamp(0.0, 1.0);
      return clamped * 100.0;
    }

    // 睡眠の質 = 5要素を各20%で合算（最大100）
    final sleepQualityFactor1 = _pct(sleepHoursTotal / 8.0) * 0.2; // 目標8h
    final sleepQualityFactor2 = _pct(fallingAsleepSatisfaction / 5) * 0.2;
    final sleepQualityFactor3 = _pct(deepSleepFeeling / 5) * 0.2;
    final sleepQualityFactor4 = _pct(wakeUpFeeling / 5) * 0.2;
    final sleepQualityFactor5 = _pct(motivation / 5) * 0.2;

    sleepQuality = (sleepQualityFactor1 +
            sleepQualityFactor2 +
            sleepQualityFactor3 +
            sleepQualityFactor4 +
            sleepQualityFactor5)
        .clamp(0.0, 100.0);

    // レーダー用の各サブスコア（重みは設定に依存）
    final stretchScore = (stretchDuration / 30.0) * wStretch * 100.0;
    final walkingScore = (walkingDuration / 90.0) * wWalking * 100.0;
    final sleepScore = (sleepQuality / 100.0) * wSleep * 100.0;
    final appreciationScore =
        (threeAppreciations / 3.0) * wAppreciation * 100.0;

    // 幸せ感レベル（0〜100想定）
    final happinessLevel = (stretchScore +
            walkingScore +
            sleepScore +
            appreciationScore)
        .clamp(0.0, 100.0);

    // メモ（200字・CSV安全化）
    final memo = _sanitize(memoController.text.trim());

    // 保存行（ヘッダー18列に揃える）
    final newRow = [
      formattedDate,
      happinessLevel.toStringAsFixed(1),
      stretchDuration,
      walkingDuration,
      sleepQuality.toStringAsFixed(1),
      sleepHoursTotal.toStringAsFixed(1),
      sleepMinutesTotal,
      sleepHours,
      sleepMinutes,
      fallingAsleepSatisfaction,
      deepSleepFeeling,
      wakeUpFeeling,
      motivation,
      threeAppreciations,
      ...appreciationList,
      memo, // 18列目
    ];

    // 列数チェック（ヘッダーと同数=18）
    if (csvData.isNotEmpty && csvData[0].length != newRow.length) {
      debugPrint("⚠️ 列数が合いません: ${csvData[0].length} vs ${newRow.length}");
    }
    if (newRow.length != expectedLen) {
      debugPrint('❌ newRow 列数異常: ${newRow.length}');
      ScaffoldMessenger.of(context).showSnackBar(
        //  const SnackBar(content: Text('保存に失敗しました（列数が異常です）')),
        SnackBar(content: Text(t.saveFailedColumnMismatch)),
      );
      return;
    }

    // ──────────────────────────────
    // ⑤ 保存・画面遷移
    // ──────────────────────────────
    csvData.add(newRow);
    final csvContent =
    const ListToCsvConverter(eol: '\n').convert(csvData);
    if (file == null) {
      final outcome = await managed!.daily.saveDaily(
        (current) => ManagedAppData.encodeDaily(csvData, preserving: current),
        expected: version,
        createIfMissing: version == null,
        missingOnly: version == null,
        nativeInputDate: formattedDate,
      );
      if (!outcome.committed) {
        if (mounted && ManagedAppScope.stillCurrent(context, managed)) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(t.reflectionSearchLoadFailedBody)),
          );
        }
        return;
      }
    } else {
      await file.writeAsString(csvContent);
    }

// 正式保存に成功したので、この日の下書きを削除
    if (!mounted || !ManagedAppScope.stillCurrent(context, managed)) return;
    try {
      final savedDay = DateFormat('yyyy/MM/dd').parseStrict(formattedDate);
      await _clearDraft('daily_draft_${DateFormat('yyyy-MM-dd').format(savedDay)}');
    } on Exception {
      debugPrint('[draft] committed_daily_cleanup_failed');
    }

    if (!mounted || !ManagedAppScope.stillCurrent(context, managed)) return;

    final generationConnected = ManagedProductScope.of(context) == null ||
        (managed?.verifiedGenerationConnected == true && request.stop == null);
    String initialAiDailyText = '';
    AiHistoryGenerationResult? aiResult;
    if (generationConnected) {
    try {
      final savedDate = DateFormat('yyyy/MM/dd').parseStrict(formattedDate);
      aiResult = await request.run(() => managed == null
          ? AiCommentService.ensureDailySaved(savedDate)
          : managed.withGeneration(
              (service) => service.afterDailyEntrySaved(savedDate),
              canStart: () =>
                  mounted && ManagedAppScope.stillCurrent(context, managed),
            ));
    } catch (_) {
      aiResult = const AiHistoryGenerationResult(
        AiHistoryGenerationStatus.generationUnavailable,
      );
    }

    }
    if (!mounted || !ManagedAppScope.stillCurrent(context, managed)) return;
    if (managed == null && aiResult?.isSaved == true) {
      initialAiDailyText = aiResult?.comment?.trim() ?? '';
    }
    final notice = aiResultMessage(
      AppLocalizations.of(context), aiResult, dailyRecordCommitted: true,
    );
    if (notice != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
    }

    final updatedCsv = csvData;

    // ▼▼▼ ここから差し替え：OneDayView に渡す Map を “渡す一覧から日付で引き直す” ▼▼▼
    final headers = updatedCsv.first.map((e) => e.toString()).toList();

    final mappedList =
        updatedCsv
            .skip(1)
            .map(
              (row) => Map<String, String>.fromIterables(
                headers,
                row.map((e) => e.toString()),
              ),
            )
            .toList();

    // newRow で保存した日付文字列（あなたのCSVはキーが「日付」になっている）
    final savedDateStr = newRow.first.toString();

    // 一覧から同日付の行を引き直す（＝保存直後でも memo を確実に含むrowを渡す）
    Map<String, String> selected = mappedList.lastWhere(
      (m) => (m['日付'] ?? '') == savedDateStr,
      orElse: () {
        // 念のため fallback（ここに来るのは想定外）
        return Map<String, String>.fromIterables(
          headers,
          newRow.map((e) => e.toString()),
        );
      },
    );

    // 念のため memo を上書き（UI入力→保存直後の表示を確実に一致させる）
    selected['memo'] = memoController.text.trim();

    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder:
            (_) => OneDayView(
              csvData: mappedList,
              selectedRow: selected,
              selectedDate: DateFormat('yyyy/MM/dd').parseStrict(formattedDate),
              initialAiDailyText: initialAiDailyText,
              aiHistoryReader: managed?.reader,
            ),
      ),
    );
    // ▲▲▲ ここまで差し替え ▲▲▲
    } finally {
      _loadingTimer?.cancel();

      if (mounted) {
        setState(() {
          _isSaving = false;
        });
      }
    }
 // }
    }

  // ❶ State追加
  final memoController = TextEditingController();
  int memoCharCount = 0;

  @override
  void dispose() {
    appreciation1Controller.dispose();
    appreciation2Controller.dispose();
    appreciation3Controller.dispose();
    memoController.dispose(); // ← 追加
    super.dispose();
  }

  Widget buildDropdown(
    String label,
    int value,
    List<int> options,
    Function(int?) onChanged,
  ) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label),
        DropdownButton<int>(
          value: value,
          items:
              options
                  .map((e) => DropdownMenuItem(value: e, child: Text("$e")))
                  .toList(),
          onChanged: onChanged,
        ),
      ],
    );
  }

  Widget buildTextField(String label, TextEditingController controller) {
    return TextField(
      controller: controller,
      decoration: InputDecoration(labelText: label),
      textInputAction: TextInputAction.next,
      onChanged: (_) {
        _saveDraft();
      },
    );
  }

  @override
  Widget build(BuildContext context) {

    final t = AppLocalizations.of(context)!;

    final memoMaxLength =
    Localizations.localeOf(context).languageCode == 'ja' ? 200 : 400;

    final dateStr = DateFormat('yyyy/MM/dd').format(selectedDate);

    if (widget.csvData == null || widget.csvData!.length <= 1) {
      return Scaffold(
        //appBar: AppBar(title: const Text('📝 毎日の入力画面')),
        appBar: AppBar(title: Text('📝 ${t.dailyInputTitle}')),

        //body: const Center(child: Text('⚠️ データがありません。入力してください。')),
        body: Center(child: Text(t.noDataPleaseInput)),
      );
    }

    return Scaffold(
      //appBar: AppBar(title: const Text('📝 毎日の入力画面')),
      appBar: AppBar(title: Text(t.dailyInputTitle)),
      body: Stack(
        children: [


//      body:

      SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    //  const Text('📅 日付を選択:'),
                    Text(t.selectDateLabel),

                    Text(dateStr),
                  ],
                ),
                ElevatedButton(
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: selectedDate,
                      firstDate: DateTime(2020),
                      lastDate: DateTime.now(),
                    );
                    if (picked != null) {
                      // 現在表示中の日付の入力途中データを念のため保存
                      await _saveDraft();

                      setState(() => selectedDate = picked);

                      // 前の日の入力内容を画面から消してから、
                      // 選択した日の下書きがあれば復元
                      _resetDraftFields();
                      await _loadDraft();
                    }
                  },
                  // child: const Text("日付を選ぶ"),
                  child: Text(t.pickDate),
                ),
              ],
            ),
            const Divider(),
            //buildDropdown("🧘 昨日のストレッチ（分）", stretchDuration, [0, 10, 20, 30], (val) => setState(() => stretchDuration = val!)),
            buildDropdown(
              t.stretchYesterdayMinutes,
              stretchDuration,
              [0, 10, 20, 30],
                  (val) {
                setState(() => stretchDuration = val!);
                _saveDraft();
              },
            ),

            //buildDropdown("🚶 昨日のウォーキング（分）", walkingDuration, List.generate(10, (i) => i * 10), (val) => setState(() => walkingDuration = val!)),
            buildDropdown(
              t.walkingYesterdayMinutes,
              walkingDuration,
              List.generate(10, (i) => i * 10),
                  (val) {
                setState(() => walkingDuration = val!);
                _saveDraft();
              },
            ),
            // buildDropdown("😴 睡眠時間（時間）", sleepHours, List.generate(13, (i) => i), (val) => setState(() => sleepHours = val!)),
            // buildDropdown("😴 睡眠時間（分）", sleepMinutes, [0, 10, 20, 30, 40, 50], (val) => setState(() => sleepMinutes = val!)),
            // buildDropdown("😴 寝付きの満足度", fallingAsleepSatisfaction, List.generate(6, (i) => i), (val) => setState(() => fallingAsleepSatisfaction = val!)),
            // buildDropdown("😴 深い睡眠感", deepSleepFeeling, List.generate(6, (i) => i), (val) => setState(() => deepSleepFeeling = val!)),
            // buildDropdown("😴 目覚め感", wakeUpFeeling, List.generate(6, (i) => i), (val) => setState(() => wakeUpFeeling = val!)),
            // buildDropdown("😄 モチベーション", motivation, List.generate(6, (i) => i), (val) => setState(() => motivation = val!)),
            buildDropdown(
              "😴 ${t.sleepHoursLabel}",
              sleepHours,
              List.generate(13, (i) => i),
                  (val) {
                setState(() => sleepHours = val!);
                _saveDraft();
              },
            ),
            buildDropdown(
              "😴 ${t.sleepMinutesLabel}",
              sleepMinutes,
              [0, 10, 20, 30, 40, 50],
                  (val) {
                setState(() => sleepMinutes = val!);
                _saveDraft();
              },

            ),
            buildDropdown(
              "😴 ${t.sleepFallingAsleepLabel}",
              fallingAsleepSatisfaction,
              List.generate(6, (i) => i),
                  (val) {
                setState(() => fallingAsleepSatisfaction

                = val!);
                _saveDraft();
              },
            ),
            buildDropdown(
              "😴 ${t.sleepDeepLabel}",
              deepSleepFeeling,
              List.generate(6, (i) => i),
                  (val) {
                setState(() => deepSleepFeeling = val!);
                _saveDraft();
              },
            ),
            buildDropdown(
              "😴 ${t.sleepWakeupLabel}",
              wakeUpFeeling,
              List.generate(6, (i) => i),
                  (val) {
                setState(() => wakeUpFeeling = val!);
                _saveDraft();
              },
            ),
            buildDropdown(
              "😄 ${t.motivationLabel}",
              motivation,
              List.generate(6, (i) => i),
                  (val) {
                setState(() => motivation = val!);
                _saveDraft();
              },

            ),

            const Divider(),
            //const Text("🙏 3つの感謝（日本語入力）"),
            Text(t.gratitudeSectionTitle),

            // buildTextField("感謝 1", appreciation1Controller),
            // buildTextField("感謝 2", appreciation2Controller),
            // buildTextField("感謝 3", appreciation3Controller),
            buildTextField(t.gratitude1, appreciation1Controller),
            buildTextField(t.gratitude2, appreciation2Controller),
            buildTextField(t.gratitude3, appreciation3Controller),

            const Divider(),
            Text(
              '🌱 ${t.memoSectionTitle}',

              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            TextField(
              controller: memoController,
              maxLength: memoMaxLength,
              maxLines: 3,
              onChanged: (text) {
                setState(() => memoCharCount = text.length);
                _saveDraft();
              },
              // decoration: const InputDecoration(
              //   hintText: '例：昨日より少し元気が出た気がします🌱',
              //   border: OutlineInputBorder(),
              decoration: InputDecoration(
                hintText: t.memoPlaceholder,
                border: const OutlineInputBorder(),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                //  '$memoCharCount / 200文字',
                Localizations.localeOf(context).languageCode == 'ja'
                    ? '$memoCharCount / $memoMaxLength文字'
                    : '$memoCharCount/$memoMaxLength',

                style: TextStyle(fontSize: 12),
              ),
            ),

            const SizedBox(height: 16),
            const AiPrivacyStatus(),
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.spaceEvenly,
              spacing: 8,
              runSpacing: 6,
              children: [
                ElevatedButton(
                  onPressed: () async {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder:
                          (ctx) => AlertDialog(
                            // title: const Text("確認"),
                            // content: const Text("この内容で保存してよろしいですか？"),
                            // actions: [
                            //   TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text("キャンセル")),
                            //   TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text("OK")),
                            // ],
                            title: Text(t.confirmTitle),
                            content: Text(t.confirmSaveMessage),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: Text(t.cancel),
                              ),
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: Text(t.ok),
                              ),
                            ],
                          ),
                    );
                    if (confirmed == true) setState(() => isConfirmed = true);
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.orange,
                  ),
                  child: //const Text("確認"),
                      Text(t.confirmTitle),
                ),
                ElevatedButton(
                  onPressed: (isConfirmed && !_isSaving) ? saveEntry : null,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: (isConfirmed && !_isSaving)
                        ? Colors.green
                        : Colors.grey,
                  ),
                  child: _isSaving
                      ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                      : Text(t.save),
                ),


                ElevatedButton(
                  onPressed: () => Navigator.pop(context),
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                  child: //const Text("閉じる"),
                      Text(t.close),
                ),
              ],
            ),
          ],
        ),
      ),

    if (_isSaving)
    Positioned.fill(
      child: Container(
        color: Colors.black.withOpacity(0.18),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(
                _loadingMessage,

                style: TextStyle(
                  fontSize: 16,
                  color: AppThemeColors.primary(context, Colors.black87),
                  fontWeight: FontWeight.w600,
                ),
              ),
              SizedBox(height: 6),
              Text(
                t.aiAnalyzing,
                style: TextStyle(fontSize: 13, color: AppThemeColors.secondary(context, Colors.black54)),
              ),

            ],
          ),
        ),
      ),
    ),
    ],
    ),




    );
  }
}
