import '../services/managed_product_platform.dart';
import '../services/ai_consent.dart';
import '../widgets/ai_privacy_controls.dart';
import '../services/purchase_service.dart';
import '../gen_l10n/app_localizations.dart';
import '../l10n/ai_result_message.dart';
import '../l10n/ai_period_coverage.dart';
import '../services/ai_history_generation_service.dart';
import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'dart:ui';

import '../services/ai_comment_service.dart';
import '../services/ai_history_store.dart';
//import '../utils/csv_loader.dart';
import '../utils/date_utils.dart';
import 'ai_comment_history_screen.dart';
//import 'package:my_flutter_app_pro/l10n/strings_ja.dart';
import 'package:my_flutter_app_pro/widgets/safety_notice.dart';
import 'dart:async';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:my_flutter_app_pro/l10n/strings.dart';
import '../ui/app_theme_colors.dart';


DateTime _computePrevMonthEnd(DateTime latestDate) {
  final prevMonth = (latestDate.month == 1)
      ? DateTime(latestDate.year - 1, 12, 1)
      : DateTime(latestDate.year, latestDate.month - 1, 1);
  return DateTime(prevMonth.year, prevMonth.month + 1, 0);
}

String _fmt(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}/${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')}';

DateTime _parseYmd(String s) => DateFormat('yyyy/MM/dd').parseStrict(s);

// 余分な空白/全角空白/BOM を除去して小文字化
String _normKey(String s) => s
    .replaceAll('\ufeff', '')                // BOM
    .replaceAll(RegExp(r'[\s\u3000]'), '')   // 半角/全角スペース等
    .toLowerCase();

// 行から候補キーにマッチする値を取得（キーは正規化して比較）
String? _getByKeys(Map<String, String> row, List<String> candidates) {
  for (final k in row.keys) {
    final nk = _normKey(k);
    for (final c in candidates) {
      final nc = _normKey(c);
      if (nk == nc || nk.contains(nc)) {
        final v = (row[k] ?? '').toString().trim();
        if (v.isNotEmpty) return v;
      }
    }
  }
  return null;
}





class AIPartnerScreen extends StatelessWidget {

  final ManagedAiHistoryReader? aiHistoryReader;
  const AIPartnerScreen({super.key, this.aiHistoryReader});
  @override
  Widget build(BuildContext context) {
    final resolved = ManagedAppScope.resolve(context, aiHistoryReader, (scope) => scope.reader);
    if (resolved.blocked) return ManagedAppScope.unavailable(context);
    return _AIPartnerScreenContent(
      scope: resolved.scope,
      key: ObjectKey(resolved.scope),
      aiHistoryReader: resolved.value,
    );
  }
}

class _AIPartnerScreenContent extends StatefulWidget {
  const _AIPartnerScreenContent({super.key, required this.scope, required this.aiHistoryReader});
  final ManagedAiHistoryReader? aiHistoryReader;
  final ManagedAppData? scope;

  @override
  State<_AIPartnerScreenContent> createState() => _AIPartnerScreenState();
}

class _AIPartnerScreenState extends State<_AIPartnerScreenContent> {
  bool get _isCurrent =>
      mounted && ManagedAppScope.stillCurrent(context, widget.scope);

    // ローカライズ文字列をどこからでも取れるようにする
//    S get s => S.of(context);
  // ---- State ----
  final DateFormat _f = DateFormat('yyyy/MM/dd');
 // String _todayStr = DateFormat('yyyy/MM/dd').format(DateTime.now());

  Map<String, String>? _todayRow; // 今日のCSV行（厳密一致）
  // 画面上部の「今日のひとことメモ」専用の表示用テキスト
  //String _memoText = s.memoNone;
  String _memoText = '';
  bool _memoLoaded = false; // ← 追加していない場合は必ず追加

  bool _memoLoadRequested = false; // ★追加：buildからの多重予約防止

  //late final String _todayStr;            // 'yyyy/MM/dd' 固定文字列
  //String aiResponse = s.thinking;
  String aiResponse = '';
  int _managedReadRequest = 0;
  String? _weeklyMessage;
  String? _monthlyMessage;
  bool _dailyMissing = false;
  bool _dailyHeld = false;
  bool _weeklyMissing = false;
  bool _monthlyMissing = false;
  bool _generating = false;

  bool? _hasTodayDaily; // null=判定中 / true=保存済み / false=未保存
  bool _hasFetchedWeekly = false;
  bool _hasFetchedMonthly = false;

  bool _showWeekly = false;
  bool _showMonthly = false;

  bool _stringsInitialized = false;

  // 週次プレビュー（“月曜0:00解禁の直前日曜”のみ）
  Map<String, dynamic>? _weeklyPreview;
      // l10n（context依存）を安全に扱う
      late S _s;
      bool _sReady = false;
      S get s => _sReady ? _s : S(const Locale('en'));

      @override
      void didChangeDependencies() {
          super.didChangeDependencies();
          _s = S.of(context);
          _sReady = true;
          // 初期文言が空ならローカライズを適用
          if (_memoText.isEmpty) _memoText = s.memoNone;
          if (aiResponse.isEmpty) aiResponse = s.thinking;
        }




  // ---- helpers ----
  String _sanitize(String? v) => (v ?? '').replaceAll('\u3000', ' ').trim();

  // ❶ 文字列の掃除（BOM・全角空白なども除去）
  String _clean(String? s) {
    if (s == null) return '';
    return s
        .replaceAll('\uFEFF', '')     // BOM
        .replaceAll('\u200B', '')     // ゼロ幅
        .replaceAll(RegExp(r'^[\s\u3000]+|[\s\u3000]+$'), '') // 前後の半角/全角空白
        .trim();
  }
  // ❹ 表示直前の最終サニタイズ（BOM/ゼロ幅/連続句読点/「追伸：」など整形）
  String _sanitizeForDisplay(String? s) {
    var t = (s ?? '');

    // 制御文字・BOM・ゼロ幅
    t = t.replaceAll('\uFEFF', '').replaceAll('\u200B', '');

    // 連続した句読点を絞る（、、、、 → 、 / 。。。。 → 。 / …… → …）
    t = t.replaceAll(RegExp(r'、{2,}'), '、');
    t = t.replaceAll(RegExp(r'。{2,}'), '。');
    t = t.replaceAll(RegExp(r'…{2,}'), '…');

    // 「追伸：」の前後の余分な読点や空白を整理
    t = t.replaceAll(RegExp(r'追伸\s*[:：]\s*[、\s]*'), '追伸：');

    // 最後に全体の前後空白を除去
    return t.trim();
  }




// ❷ 当日を yyyy/MM/dd で
  String get _todayStr => DateFormat('yyyy/MM/dd').format(DateTime.now());

  // ❸ 列名ゆらぎ対応で「メモ列」を拾う
  String _pickMemo(Map<String, String> row) {
    final v = _getByKeys(row, [
      'memo', 'メモ', '今日のひとことメモ', '今日のひとこととメモ', 'todayMemo', '今日のメモ'
    ]);
    return v ?? '';
  }


// ❹ 日付列ゆらぎも吸収して「その日」を厳密一致で探す
  Map<String, String>? _findRowForDate(List<Map<String, String>> csv, DateTime d) {
    final target = _todayStr; // ここでは当日を探す
    for (final r in csv) {
      final dateStr = _clean(r['日付'] ?? r['date']);
      if (dateStr == target) return r;
    }
    return null;
  }

  // CSVから今日の行を厳密一致で取得（引数は日付だけ）
  // ===== ai_partner_screen.dart: 置換版 _findRowStrict 開始 =====
  Future<Map<String, String>?> _findRowStrict(String ymd) async {
    if (!_isCurrent) return null;
    String norm(String s) {
      final t = s.trim().replaceAll('-', '/');
      final p = t.split('/');
      if (p.length != 3) return s.trim();
      return '${p[0].padLeft(4, '0')}/${p[1].padLeft(2, '0')}/${p[2].padLeft(2, '0')}';
    }

    final key = norm(ymd);
    final data = widget.scope;
    final rows = data == null
        ? await CsvLoader.loadCsv('HappinessLevelDB1_v2.csv')
        : CsvLoader.toMapList(await data.loadDaily());
    if (!_isCurrent) return null;
    for (final r in rows) {
      final raw = (r['日付'] ?? r['date'] ?? '').toString();
      if (norm(raw) == key) {

        return r;
      }
    }

    return null;
  }


  // 今日のメモだけを**最優先**で State に反映
  // ※既存の _loadTodayMemoFirst() をこの実装で「丸ごと置換」してください。
  Future<void> _loadTodayMemoFirst() async {
    // // 重複呼び出しガード（ログで3回呼ばれていたため）
    // if (_memoLoaded) return;
    // 重複呼び出しガード：予約済み/実行済みなら何もしない
    if (!_isCurrent || _memoLoaded) return;
    try {
      final ymd = _fmt(widget.scope?.now() ?? DateTime.now());
      final row = await _findRowStrict(ymd);
      if (!_isCurrent) return;

      setState(() {
        _todayRow = row;
        final memo = row == null ? '' : _pickMemo(row);
        _memoText = memo.isNotEmpty ? memo : s.memoNone;
        _memoLoaded = true;
        _memoLoadRequested = false; // ★追加：成功後は解除（次回画面再生成でも安定）
      });

    } catch (_) {
      if (!_isCurrent) return;
      debugPrint('[AI] latest_entry_read_failed');
      setState(() {
        _memoText = s.memoNone;
        _memoLoaded = true;
        _memoLoadRequested = false; // ★追加：失敗時も解除
      });
    }
  }



  bool _hasAnyInput(Map<String, String> row) {
    String s(String? v) => (v ?? '').trim();
    double n(String? v) => double.tryParse((v ?? '').toString()) ?? 0;

    return s(row['memo']).isNotEmpty ||
        s(row['感謝1']).isNotEmpty ||
        s(row['感謝2']).isNotEmpty ||
        s(row['感謝3']).isNotEmpty ||
        n(row['幸せ感レベル']) > 0 ||
        n(row['睡眠の質']) > 0 ||
        n(row['ストレッチ時間']) > 0 ||
        n(row['ウォーキング時間']) > 0;
  }

  bool isWeeklyActionAllowed(DateTime now) {
    // 週次は“毎週月曜”に生成可（UIの有効/無効に使用）
    return now.weekday == DateTime.monday;
  }

  bool isMonthlyActionAllowed(DateTime now) {
    // 月次は月初の暦日を判定する（時刻は比較しない）。
    final gate = DateTime(now.year, now.month, 1, 10);
    return (now.year == gate.year && now.month == gate.month && now.day == 1);
  }

  // “週次プレビュー”として見せる基準日（日曜は1週前を返す → 当日(日)は解禁前なので見せない）
  DateTime _visibleSunday(DateTime now) {
    final base = DateTime(now.year, now.month, now.day);
    final wd = base.weekday % 7; // Sun=0
    final delta = (wd == 0) ? 7 : wd; // 日曜=7日戻す / それ以外=直近日曜まで戻す
    return base.subtract(Duration(days: delta));
  }

  double _d(dynamic v) {
    if (v == null) return 0;
    final s = v.toString().trim();
    if (s.isEmpty) return 0;
    return double.tryParse(s) ?? 0;
  }

  @override
  void initState() {
    super.initState();
    widget.aiHistoryReader?.changes.addListener(_onManagedHistoryChange);

    // 1) まずメモを確定
    _loadTodayMemoFirst();


    // 3) AIコメントの取得（この中で _memoText を絶対に setState しないこと）
    _readPartner();
  }

    // @override
    // void didChangeDependencies() {
    //     super.didChangeDependencies();
    //     if (_stringsInitialized) return;
    //     _stringsInitialized = true;
    //
    //     // フィールド初期化では context が使えないのでここで入れる
    //     if (_memoText.trim().isEmpty) _memoText = s.memoNone;
    //     if (aiResponse.trim().isEmpty) aiResponse = s.thinking;
    //   }


  @override
  void didUpdateWidget(_AIPartnerScreenContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.aiHistoryReader, widget.aiHistoryReader)) {
      oldWidget.aiHistoryReader?.changes.removeListener(_onManagedHistoryChange);
      widget.aiHistoryReader?.changes.addListener(_onManagedHistoryChange);
      _onManagedHistoryChange();
    }
  }

  @override
  void dispose() {
    widget.aiHistoryReader?.changes.removeListener(_onManagedHistoryChange);
    super.dispose();
  }

  void _onManagedHistoryChange() {
    if (!_isCurrent) return;
    final reader = widget.aiHistoryReader;
    if (reader != null) _refreshManagedPartner(reader);
  }

  Future<void> _refreshManagedPartner(ManagedAiHistoryReader reader) async {
    if (!_isCurrent) return;
    final request = ++_managedReadRequest;
    setState(() {
      aiResponse = s.aiNone;
      _hasTodayDaily = null;
      _dailyMissing = _dailyHeld = _weeklyMissing = _monthlyMissing = false;
      _weeklyPreview = null;
      _weeklyMessage = null;
      _monthlyMessage = null;
    });
    if (reader.updating) return;
    final view = await reader.read();
    if (!_isCurrent || request != _managedReadRequest ||
        !identical(reader, widget.aiHistoryReader) || !reader.isCurrent(view)) return;
    final now = ManagedAppScope.of(context)?.now() ?? DateTime.now();
    final today = _fmt(now);
    final visibleSunday = _fmt(_visibleSunday(now));
    final selectedSunday = _fmt(asYMD(now).subtract(Duration(days: now.weekday % 7)));
    final month = _fmt(DateTime(now.year, now.month, 0));
    final daily = view.savedComment(today, 'daily');
    final preview = view.savedComment(visibleSunday, 'weekly');
    final dailyEligibility = await _eligibility(today, 'daily');
    final weeklyMissing = await _missing(selectedSunday, 'weekly');
    final monthlyMissing = await _missing(month, 'monthly');
    if (!_isCurrent || request != _managedReadRequest || !reader.isCurrent(view)) return;
    setState(() {
      _dailyMissing = dailyEligibility == AiGenerationEligibility.allowed;
      _dailyHeld = dailyEligibility == AiGenerationEligibility.held;
      _weeklyMissing = weeklyMissing;
      _monthlyMissing = monthlyMissing;
      _hasTodayDaily = view.classifyKey(today, 'daily') == AiHistoryKeyStatus.saved;
      aiResponse = !view.available ? AppLocalizations.of(context).aiHistoryUnavailable
          : daily?.trim().isNotEmpty == true ? daily! : s.aiNone;
      _weeklyPreview = preview == null ? null : {'date': visibleSunday, 'comment': preview};
      if (_showWeekly) {
        final weekly = view.savedComment(selectedSunday, 'weekly');
        final coverage = view.periodCoverage(selectedSunday, 'weekly');
        _weeklyMessage = coverage == null
            ? '${s.weeklyTarget(selectedSunday)}\n${weekly ?? s.weeklyCommentMissing}'
            : '${formatAiPeriodCoverage(AppLocalizations.of(context), coverage)}\n$weekly';
        _hasFetchedWeekly = true;
      }
      if (_showMonthly) {
        final monthly = view.savedComment(month, 'monthly');
        final coverage = view.periodCoverage(month, 'monthly');
        _monthlyMessage = coverage == null
            ? '${s.monthlyTarget(month)}\n${monthly ?? s.monthlyCommentMissing}'
            : '${formatAiPeriodCoverage(AppLocalizations.of(context), coverage)}\n$monthly';
        _hasFetchedMonthly = true;
      }
    });
  }

  DateTime get _now => widget.scope?.now() ?? DateTime.now();

  DateTime _targetDate(String type, DateTime now) => switch (type) {
    'weekly' => asYMD(now).subtract(Duration(days: now.weekday % 7)),
    'monthly' => DateTime(now.year, now.month, 0),
    _ => now,
  };

  Future<void> _readPartner() async {
    if (!_isCurrent) return;
    final reader = widget.aiHistoryReader;
    if (reader != null) return _refreshManagedPartner(reader);
    final revision = ++_managedReadRequest;
    final now = _now;
    final today = _fmt(now);
    final sunday = _fmt(_targetDate('weekly', now));
    final month = _fmt(_targetDate('monthly', now));
    final previewDate = _fmt(_visibleSunday(now));
    try {
      final daily = await AiCommentService.getSavedComment(date: today, type: 'daily');
      final preview = await AiCommentService.getSavedComment(date: previewDate, type: 'weekly');
      final weekly = await AiCommentService.getSavedComment(date: sunday, type: 'weekly');
      final monthly = await AiCommentService.getSavedComment(date: month, type: 'monthly');
      final dailyEligibility = await _eligibility(today, 'daily');
      final weeklyGap = await _missing(sunday, 'weekly');
      final monthlyGap = await _missing(month, 'monthly');
      if (!_isCurrent || revision != _managedReadRequest) return;
      setState(() {
        aiResponse = daily ?? s.aiNone;
        _hasTodayDaily = daily != null;
        _dailyMissing = dailyEligibility == AiGenerationEligibility.allowed;
        _dailyHeld = dailyEligibility == AiGenerationEligibility.held;
        _weeklyMissing = weeklyGap;
        _monthlyMissing = monthlyGap;
        _weeklyPreview = preview == null ? null : {'date': previewDate, 'comment': preview};
        _weeklyMessage = '${s.weeklyTarget(sunday)}\n${weekly ?? s.weeklyCommentMissing}';
        _monthlyMessage = '${s.monthlyTarget(month)}\n${monthly ?? s.monthlyCommentMissing}';
        _hasFetchedWeekly = _hasFetchedMonthly = true;
      });
    } catch (_) {
      if (!_isCurrent || revision != _managedReadRequest) return;
      setState(() {
        _dailyMissing = _dailyHeld = _weeklyMissing = _monthlyMissing = false;
      });
    }
  }

  Future<bool> _missing(String date, String type) async =>
      await _eligibility(date, type) == AiGenerationEligibility.allowed;

  Future<AiGenerationEligibility> _eligibility(String date, String type) async {
    if (!_isCurrent) return AiGenerationEligibility.unavailable;
    try {
      final data = widget.scope;
      if (data != null) return await data.generationEligibility(date, type);
      final row = await CsvLoader.loadAiCommentForGeneration(date: date, type: type);
      if (row != null) {
        return row.isEmpty ? AiGenerationEligibility.unavailable : AiGenerationEligibility.saved;
      }
      return AiConsentRequest.allowsLegacyFixture
          ? AiGenerationEligibility.allowed : AiGenerationEligibility.held;
    } on Exception {
      return AiGenerationEligibility.unavailable;
    } on StateError {
      return AiGenerationEligibility.unavailable;
    }
  }

  bool get _canGenerate => (ManagedProductScope.of(context) == null || widget.scope?.verifiedGenerationConnected == true) &&
      (widget.scope?.isPro() ?? PurchaseService.I.isProEffective);

  Future<void> _generate(String type) async {
    if (!_isCurrent || _generating || !_canGenerate) return;
    final now = _now;
    final target = _targetDate(type, now);
    final scope = widget.scope;
    setState(() => _generating = true);
    try {
      if (!await _missing(_fmt(target), type) || !_isCurrent) return;
      final offer = type == 'daily' ? null : await scope?.firstPeriodOffer(type);
      if (!_isCurrent) return;
      if (offer != null && offer.end == _fmt(target)) {
        final t = AppLocalizations.of(context);
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: Text(type == 'weekly' ? t.aiGenerateWeekly : t.aiGenerateMonthly),
            content: Text(formatAiPeriodCoverage(t, offer)),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog), child: Text(t.cancel)),
              TextButton(onPressed: () => Navigator.pop(dialog, true), child: Text(t.ok)),
            ],
          ),
        );
        if (confirmed != true || !_isCurrent || await scope?.firstPeriodOffer(type) != offer ||
            !_isCurrent) return;
      }
      final request = await requestAiUse(context);
      if (request == null || request.stop != null || !_isCurrent || !_canGenerate ||
          _fmt(_targetDate(type, _now)) != _fmt(target)) return;
      final result = await request.run(() async {
        if (scope != null) {
          return scope.withGeneration(
            (service) => switch (type) {
              'weekly' => service.ensureWeekly(target),
              'monthly' => service.ensureMonthly(target),
              _ => service.ensureDaily(target),
            },
            canStart: () => _isCurrent,
          );
        }
        return switch (type) {
          'weekly' => AiCommentService.ensureWeeklySaved(target),
          'monthly' => AiCommentService.ensureMonthlySaved(target),
          _ => AiCommentService.ensureDailySavedForDate(target),
        };
      });
      if (!_isCurrent || request.stop != null) return;
      _showResultNotice(result);
      if (type == 'weekly') setState(() => _showWeekly = true);
      if (type == 'monthly') setState(() => _showMonthly = true);
      await _readPartner();
    } catch (_) {
      if (_isCurrent) _showResultNotice(
        const AiHistoryGenerationResult(AiHistoryGenerationStatus.generationUnavailable),
      );
    } finally {
      if (_isCurrent) setState(() => _generating = false);
    }
  }

  void _showResultNotice(AiHistoryGenerationResult? result) {
    if (!_isCurrent) return;
    final notice = aiResultMessage(AppLocalizations.of(context), result);
    if (notice != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
    }
  }


  // 月次：保存済みの先月末を読む（無ければ案内）
  Future<void> _loadMonthlyPreview() async {
    if (!_isCurrent) return;
    final reader = widget.aiHistoryReader;
    if (reader != null) {
      await _refreshManagedPartner(reader);
      return;
    }
    setState(() {
      _hasFetchedMonthly = false;
      _monthlyMessage = null;
    });

    final rec = await AiCommentService.findLastMonthEomRecord();
    if (!_isCurrent) return;

    if (rec != null) {
      final ymd = (rec['date'] ?? '').toString();
      final body = (rec['comment'] ?? '').toString();
      setState(() {
       // _monthlyMessage = '（対象月末日: $ymd）\n$body';
        _monthlyMessage = '${s.monthlyTarget(ymd)}\n$body';

        _hasFetchedMonthly = true;
      });
    } else {
      setState(() {
        //_monthlyMessage = '（対象月末日: 先月末）\n※まだ保存済みの月次コメントがありません。';
        _monthlyMessage =
        '${s.monthlyTarget(s.isJa ? "先月末" : "last month end")}\n'
            '${s.monthlyCommentMissing}';
        _hasFetchedMonthly = true;
      });
    }
  }

  // ---- UI ----
  Widget _buildCommentBox(String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: AppThemeColors.adaptive(context, const Color(0xFFE8F5E9), const Color(0xFF23382D)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: const TextStyle(fontSize: 14),
        softWrap: true,
        overflow: TextOverflow.visible,
        maxLines: null,
      ),
    );
  }
  @override
  Widget build(BuildContext context) {
 //   final s = S.of(context);
    final s = this.s;
    // // 👇 初回だけ、描画直後に今日のメモを必ず読み込む
    // if (!_memoLoaded) {
    //   _memoLoaded = true;
    //   WidgetsBinding.instance.addPostFrameCallback((_) => _loadTodayMemoFirst());
    // }
// 👇 初回だけ、描画直後に今日のメモを必ず読み込む（フラグを先にtrueにしない）
    if (!_memoLoaded && !_memoLoadRequested) {
      _memoLoadRequested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadTodayMemoFirst());
    }

    final now = _now;
    final canGenerateWeekly = isWeeklyActionAllowed(now);   // 注記表示用
    final canGenerateMonthly = isMonthlyActionAllowed(now); // 注記表示用

    // 👇 画面表示用（空/未設定なら J.memoNone を出す）
    final String displayMemo = _memoText.trim().isEmpty ? s.memoNone : _memoText.trim();

    return Scaffold(
  //    appBar: AppBar(title: const Text('💛AIパートナー')),
      //appBar: AppBar(title: Text(s.aiPartnerTitle)),
      appBar: AppBar(
        title: Row(
          children: [
            const Text('💛'),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                s.aiPartnerTitle,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),

      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          const SafetyNotice(),                   // ★ 注意喚起（先頭に1回だけ）
          const SizedBox(height: 12),
          // ✅ 今日のひとことメモ：_memoText だけを見る（CSV は一切触らない）
        //  _buildCommentBox('📝 今日のひとことメモ:\n$displayMemo'),
          _buildCommentBox('${s.todayMemoTitle}\n$displayMemo'),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 12),
            child: InkWell(
              onTap: () => _showFavoriteWordDialog(context),
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: AppThemeColors.adaptive(context, const Color(0xFFF4F0FA), const Color(0xFF2B2535)),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: AppThemeColors.adaptive(context, const Color(0xFF6A5AE0), const Color(0xFFC4B5FD)),
                    width: 2,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.star_border, color: AppThemeColors.adaptive(context, Colors.deepPurple, const Color(0xFFC4B5FD))),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.saveFavoriteWord,
                        style: TextStyle(
                          color: AppThemeColors.adaptive(context, Colors.deepPurple, const Color(0xFFC4B5FD)),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // ✅ AI パートナーのひとこと（表示時サニタイズを最終適用）
          //_buildCommentBox('💛 AIパートナーからのひとこと\n\n${_sanitizeForDisplay(aiResponse)}'),
          aiCard(
            s.aiPartnerCommentTitle,
            _sanitizeForDisplay(aiResponse),
          ),
          // ✅ タイムアウト時は、その場で再試行できるようにする（Releaseでも表示）
          //         if (aiResponse.trim().startsWith('⚠️'))
          //           _sectionDivider("⭐ あなたの言葉"),
          //           SizedBox(
          //             width: double.infinity,
          //             child: Padding(
          //               padding: const EdgeInsets.symmetric(vertical: 6),
          //               child: OutlinedButton.icon(
          //                 onPressed: () => _showFavoriteWordDialog(context),
          //                 icon: const Icon(Icons.star_outline),
          //                 label: Text(
          //                   s.saveFavoriteWord,
          //                   style: const TextStyle(fontWeight: FontWeight.w600),
          //                 ),
          //                 style: OutlinedButton.styleFrom(
          //                   padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
          //                   alignment: Alignment.centerLeft,
          //                   backgroundColor: const Color(0xFFF6F4FF),
          //                   side: const BorderSide(
          //                     color: Color(0xFF7B6EF6),
          //                     width: 2,
          //                   ),
          //                   shape: RoundedRectangleBorder(
          //                     borderRadius: BorderRadius.circular(12),
          //                   ),
          //                 ),
          //               ),
          //             ),
          //           ),


          // --- 週次プレビュー（公開済みの最新日曜のみ） ---
          if (_weeklyPreview != null) ...[
         //   _sectionDivider('AIコメント（週次プレビュー）'),
            _sectionDivider(s.weeklyPreviewSection),

            _buildCommentBox(
           //   '（対象週末日: ${_weeklyPreview!['date']}）\n'
              '${s.weeklyTarget((_weeklyPreview!['date'] ?? '').toString())}\n'

                  '${(_weeklyPreview!['comment'] ?? '').toString()}',
            ),
          ],

          const SizedBox(height: 4),
          const AiPrivacyStatus(savedNotice: true),
          if (_dailyHeld && _hasTodayDaily != true && _todayRow != null)
            TextButton(onPressed: () => showPreviousAiComments(context),
              child: Text(AppLocalizations.of(context).aiPreviousTitle)),
          _buildDailyActionRowForToday(),

          const SizedBox(height: 8),

          // --- 下部アクションエリア（週次／月次／履歴） ---
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppThemeColors.surface(context, Colors.white),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppThemeColors.border(context, Colors.grey.shade300)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.06),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Icon(Icons.tune, size: 18),
                    const SizedBox(width: 6),
                    Text(
                  //    '操作メニュー',
                      s.menuTitle,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // 週次（毎週月曜のみ生成可）
                OutlinedButton.icon(
                  onPressed: () async {
                    setState(() => _showWeekly = true);
                    await _readPartner();
                  },
                  icon: const Icon(Icons.calendar_view_week),
               //   label: const Text('週次のふりかえり'),
                  label: Text(s.weeklyButton),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    textStyle: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),

                if (_weeklyMissing && canGenerateWeekly && _canGenerate)
                  _buildGenerateButton('weekly', AppLocalizations.of(context).aiGenerateWeekly),

                if (!canGenerateWeekly)
                  Padding(
                    padding: const EdgeInsets.only(top: 6, left: 4),
                    child: Text(
                      s.weeklyNote,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppThemeColors.secondary(context, Colors.black54),
                      ),
                    ),
                  ),

                const SizedBox(height: 10),

                // 月次（注記付きで常時閲覧可）
                OutlinedButton.icon(
                  onPressed: () async {
                    setState(() => _showMonthly = true);
                    await _loadMonthlyPreview();
                    if (!_isCurrent) return;
                    setState(() {});
                  },
                  icon: const Icon(Icons.calendar_month),
                  label: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.monthlyButton,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.isJa ? '月ごとの変化をまとめて確認' : 'See your monthly progress',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                    alignment: Alignment.centerLeft,
                  ),
                ),
                if (_monthlyMissing && canGenerateMonthly && _canGenerate)
                  _buildGenerateButton('monthly', AppLocalizations.of(context).aiGenerateMonthly),

                if (!canGenerateMonthly)
                  Padding(
                    padding: const EdgeInsets.only(top: 6, left: 4),
                    child: Text(
                      s.monthlyNote,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppThemeColors.secondary(context, Colors.black54),
                      ),
                    ),
                  ),

                Padding(
                  padding: const EdgeInsets.only(top: 10, left: 4),
                  child: Text(
                    s.firstPeriodNote,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppThemeColors.secondary(context, Colors.black54),
                    ),
                  ),
                ),
                const SizedBox(height: 14),

                // 履歴（強調）
                ElevatedButton.icon(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(builder: (context) => AiCommentHistoryScreen(aiHistoryReader: ManagedAppScope.of(context)?.reader)),
                    );
                  },
                  icon: const Icon(Icons.history),
                 // label: const Text('🗂 コメント履歴を見る'),
                  label: Text(s.historyButton),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    textStyle: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ),

          // --- 既存の表示（週次／月次コメント） ---
          if (_showWeekly && _hasFetchedWeekly && _weeklyMessage != null) ...[
           // _sectionDivider('AIコメント（週次のふりかえり）'),
            _sectionDivider(s.weeklySection),
            aiCard(
              s.weeklySection,
              _weeklyMessage!,
            ),
          ],
          if (_showMonthly && _hasFetchedMonthly && _monthlyMessage != null) ...[
          //  _sectionDivider('AIコメント（月次のふりかえり）'),
            _sectionDivider(s.monthlySection),
            aiCard(
              s.monthlySection,
              _monthlyMessage!,
            ),
          ],

        ],
      ),
    );
  }




  Widget _buildDailyActionRowForToday() {
    if (_hasTodayDaily == true) {
      return Text(s.dailyAlreadySaved, style: Theme.of(context).textTheme.bodySmall);
    }
    final row = _todayRow;
    if (!_dailyMissing || !_canGenerate || row == null || !_hasAnyInput(row)) {
      return const SizedBox.shrink();
    }
    return _buildGenerateButton('daily', AppLocalizations.of(context).aiGenerateDaily);
  }

  Widget _buildGenerateButton(String type, String label) => FilledButton.icon(
    onPressed: _generating ? null : () => _generate(type),
    icon: const Icon(Icons.smart_toy),
    label: Text(label),
  );

  Widget _sectionDivider(String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 8),
      child: Row(
        children: [
          const Expanded(child: Divider(thickness: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(text, style: Theme.of(context).textTheme.labelLarge),
          ),
          const Expanded(child: Divider(thickness: 1)),
        ],
      ),
    );
  }

  Future<void> _showFavoriteWordDialog(BuildContext context) async {
    if (!_isCurrent) return;
    final controller = TextEditingController();

    // 画面側の「表示対象日」を優先（_todayStr は既存変数）
    DateTime date = DateTime.now();
    try {
      final s = _todayStr; // yyyy/MM/dd 想定
      final parts = s.split('/');
      if (parts.length == 3) {
        date = DateTime(
          int.parse(parts[0]),
          int.parse(parts[1]),
          int.parse(parts[2]),
        );
      }
    } catch (_) {}

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
        //  title: const Text('お気に入りのあなたの言葉'),
          title: Text(s.favoriteDialogTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
            //  const Text('（40文字以内）'),
              Text(s.favoriteLimit),
              const SizedBox(height: 8),
              TextField(
                controller: controller,
                maxLength: 100,
                maxLines: 2,
               //  decoration: const InputDecoration(
               // //   hintText: '例：私は私のペースで大丈夫',
               //    hintText: null,
               //  ),
                decoration: InputDecoration(
                  hintText: s.favoriteHint,
                ),

              ),
              const SizedBox(height: 6),
              // const Text(
              //   '※ 今日のメモの中から、\n　残しておきたいあなたの言葉があれば書いてください',
              //   style: TextStyle(fontSize: 12),
              // ),
              Text(s.favoriteHelp, style: const TextStyle(fontSize: 12)),
            ],
          ),
          actions: [
            // ✅ キャンセルは「×で閉じるだけ」
            IconButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              icon: const Icon(Icons.close),
             // tooltip: '閉じる',
              tooltip: s.close,
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(dialogContext, true),
            //  child: const Text('保存'),
              child: Text(s.save),
            ),
          ],
        );
      },
    );

    if (saved != true || !_isCurrent) return;

    final text = controller.text.trim();
    if (text.isEmpty) return;




    try {
      await CsvLoader.appendFavoriteWord(
        date: date,
        text: text,
        directory: widget.scope?.store.directory,
      );
    } catch (e) {
      if (!_isCurrent) return;
      ScaffoldMessenger.of(context).showSnackBar(
      //  SnackBar(content: Text('⚠️ 保存に失敗しました: $e')),
        SnackBar(content: Text(s.favoriteSaveFailed('$e'))),
      );
      return;
    }

    if (!_isCurrent) return;
    ScaffoldMessenger.of(context).showSnackBar(
    //  const SnackBar(content: Text('⭐ お気に入りに保存しました')),
      SnackBar(content: Text(s.favoriteSaved)),
    );
  }
}

Widget aiCard(String title, String text) {
  return Builder(
    builder: (context) => Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppThemeColors.surface(context, const Color(0xFFF5F7FB)),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppThemeColors.border(context, const Color(0xFFE0E0E0))),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: AppThemeColors.primary(context, const Color(0xFF333333)),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            text,
            style: const TextStyle(
              fontSize: 15,
              height: 1.5,
            ),
          ),
        ],
      ),
    ),
  );
}
