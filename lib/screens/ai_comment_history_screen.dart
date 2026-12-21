import '../services/managed_product_platform.dart';
import '../utils/csv_loader.dart';
import '../services/ai_consent.dart';
import '../widgets/ai_privacy_controls.dart';
import '../gen_l10n/app_localizations.dart';
import '../l10n/ai_result_message.dart';
import '../l10n/ai_period_coverage.dart';
import '../services/ai_history_generation_service.dart';
import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/ai_comment_service.dart';
import '../services/ai_history_store.dart';
import 'package:my_flutter_app_pro/l10n/strings.dart';
import '../ui/app_theme_colors.dart';

class AiCommentHistoryScreen extends StatelessWidget {
  final int initialTab;
  final ManagedAiHistoryReader? aiHistoryReader;
  const AiCommentHistoryScreen({
    Key? key, this.initialTab = 0, this.aiHistoryReader,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final resolved = ManagedAppScope.resolve(context, aiHistoryReader, (scope) => scope.reader);
    if (resolved.blocked) return ManagedAppScope.unavailable(context);
    return _AiCommentHistoryScreenContent(
      scope: resolved.scope,
      key: ObjectKey(resolved.scope),
      aiHistoryReader: resolved.value,
      initialTab: initialTab,
    );
  }
}

class _AiCommentHistoryScreenContent extends StatefulWidget {
  const _AiCommentHistoryScreenContent({super.key, required this.scope, required this.aiHistoryReader, required this.initialTab});
  final ManagedAiHistoryReader? aiHistoryReader;
  final int initialTab;
  final ManagedAppData? scope;

  @override
  State<_AiCommentHistoryScreenContent> createState() => _AiCommentHistoryScreenState();
}

class _AiCommentHistoryScreenState extends State<_AiCommentHistoryScreenContent>
    with SingleTickerProviderStateMixin {
  bool get _isCurrent =>
      mounted && ManagedAppScope.stillCurrent(context, widget.scope);

  late final TabController _tab;

  // サービス層の出力差異に耐えるため dynamic で統一
  List<Map<String, dynamic>> _daily = [];
  List<Map<String, dynamic>> _weekly = [];
  List<Map<String, dynamic>> _monthly = [];

  bool _isLoading = false;
  int _managedReadRequest = 0;
  bool _managedUnavailable = false;
  bool _routeApplied = false; // pushNamed の arguments を一度だけ適用
  bool _confirmingGeneration = false;
  bool _deleting = false;
  ManagedAiHistoryView? _managedView;

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 3, vsync: this, initialIndex: widget.initialTab);
    widget.aiHistoryReader?.changes.addListener(_onManagedHistoryChange);
    _reloadAllFromLog();
  }

  int _parseIndexFromArgs(Object? args) {
    if (args == null) return -1;
    if (args is int) return (args >= 0 && args <= 2) ? args : -1;

    if (args is String) {
      final s = args.toLowerCase();
      if (s.startsWith('week')) return 1;
      if (s.startsWith('month')) return 2;
      if (s == '0' || s.startsWith('day') || s == 'daily' || s.contains('日次')) return 0;
      final n = int.tryParse(s);
      if (n != null && n >= 0 && n <= 2) return n;
      return -1;
    }

    if (args is Map) {
      final v = args['tab'] ?? args['initialTab'] ?? args['index'];
      return _parseIndexFromArgs(v);
    }
    return -1;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // pushNamed の arguments を一度だけ適用
    final args = ModalRoute.of(context)?.settings.arguments;
    final idx = _parseIndexFromArgs(args);
    if (!_routeApplied && idx != -1 && _tab.index != idx) {
      _routeApplied = true;
      _tab.animateTo(idx);
    }
  }

  @override
  void dispose() {
    widget.aiHistoryReader?.changes.removeListener(_onManagedHistoryChange);
    _tab.dispose();
    super.dispose();
  }

// ===== 置換開始: _reloadAllFromLog をこの実装に差し替え =====
  @override
  void didUpdateWidget(_AiCommentHistoryScreenContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.aiHistoryReader, widget.aiHistoryReader)) {
      oldWidget.aiHistoryReader?.changes.removeListener(_onManagedHistoryChange);
      widget.aiHistoryReader?.changes.addListener(_onManagedHistoryChange);
      _onManagedHistoryChange();
    }
  }

  void _onManagedHistoryChange() {
    final reader = widget.aiHistoryReader;
    if (!_isCurrent) return;
    if (reader != null) {
      setState(() {
        _managedView = null;
        _daily = [];
        _weekly = [];
        _monthly = [];
        _isLoading = true;
      });
    }
    _reloadAllFromLog();
  }

  Future<void> _reloadManagedHistory(ManagedAiHistoryReader reader) async {
    if (!_isCurrent || reader.updating) return;
    final scope = widget.scope;
    final request = ++_managedReadRequest;
    final now = scope?.now();
    final view = await reader.read();
    if (!_isCurrent || request != _managedReadRequest || !reader.isCurrent(view)) return;
    final daily = await AiCommentService.loadDailyHistoryStrict(history: view);
    if (!_isCurrent) return;
    final monthly = await AiCommentService.loadMonthlyHistoryStrict(history: view, now: now);
    if (!_isCurrent) return;
    List<Map<String, dynamic>> weekly;
    try {
      final dailyRows = await scope?.loadDaily();
      if (!_isCurrent) return;
      weekly = dailyRows == null
          ? await AiCommentService.loadWeeklyHistoryStrict(history: view, now: now)
          : await AiCommentService.loadWeeklyHistoryWithEmptySundays(
              history: view, dailyRows: dailyRows, now: now,
            );
    } on Exception {
      if (!_isCurrent) return;
      weekly = await AiCommentService.loadWeeklyHistoryStrict(history: view, now: now);
    }
    final offers = view.available && scope != null
        ? await Future.wait([
            scope.firstPeriodOffer('weekly'),
            scope.firstPeriodOffer('monthly'),
          ])
        : const <AiPeriodCoverage?>[null, null];
    if (!_isCurrent || request != _managedReadRequest ||
        !identical(reader, widget.aiHistoryReader) || !reader.isCurrent(view)) return;
    setState(() {
      _managedView = view;
      _daily = daily;
      _weekly = weekly;
      _monthly = monthly;
      _firstWeeklyOffer = offers[0];
      _firstMonthlyOffer = offers[1];
      _managedUnavailable = !view.available;
      _isLoading = false;
    });
  }

  Future<void> _generateFirstPeriod(
    ManagedAppData scope,
    String type,
    AiPeriodCoverage offer,
  ) async {
    if (!_isCurrent || _confirmingGeneration || !_backfillConnected) return;
    setState(() => _confirmingGeneration = true);
    try {
      final request = await requestAiUse(context);
      if (request == null || !_isCurrent || request.stop != null ||
          await scope.firstPeriodOffer(type) != offer || !_isCurrent) return;
      final day = DateTime.parse(offer.end.replaceAll('/', '-'));
      final result = await request.run(() => scope.withGeneration(
        (service) => type == 'weekly'
            ? service.ensureWeekly(day) : service.ensureMonthly(day),
        canStart: () => _isCurrent && _backfillConnected,
      ));
      if (!_isCurrent || request.stop != null) return;
      final message = aiResultMessage(AppLocalizations.of(context), result);
      if (message != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
      await _reloadAllFromLog();
    } catch (_) {
      if (_isCurrent) {
        final t = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t.aiResultUnavailable)),
        );
      }
    } finally {
      if (_isCurrent) setState(() => _confirmingGeneration = false);
    }
  }

  AiPeriodCoverage? _firstWeeklyOffer;
  AiPeriodCoverage? _firstMonthlyOffer;

  Widget _firstPeriodAction(String type, ManagedAppData scope) {
          final offer = type == 'weekly' ? _firstWeeklyOffer : _firstMonthlyOffer;
          if (_managedView?.available != true || offer == null) {
            return const SizedBox.shrink();
          }
          final t = AppLocalizations.of(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(formatAiPeriodCoverage(t, offer)),
              if (_backfillConnected)
                OutlinedButton(
                  onPressed: _confirmingGeneration ? null
                      : () => _generateFirstPeriod(scope, type, offer),
                  child: Text(type == 'weekly' ? t.aiGenerateWeekly : t.aiGenerateMonthly),
                ),
            ],
          );
  }

  Future<void> _reloadAllFromLog() async {
    if (!_isCurrent) return;
    final reader = widget.aiHistoryReader;
    if (reader != null) {
      await _reloadManagedHistory(reader);
      return;
    }
    setState(() => _isLoading = true);

    // 1) 日次・月次は従来の厳密ローダを使用
    final daily   = await AiCommentService.loadDailyHistoryStrict();
    if (!_isCurrent) return;
    final monthly = await AiCommentService.loadMonthlyHistoryStrict();
    if (!_isCurrent) return;

    // 2) 週次は「空の週も取得」版で読み込み
    final wkAll = await AiCommentService.loadWeeklyHistoryWithEmptySundays();

    // 当日を含む直近の日曜日（以降＝未来）は切り捨て
    DateTime _prevOrSameSunday(DateTime d) {
      final back = d.weekday % 7;
      final localMidnight = DateTime(d.year, d.month, d.day);
      return localMidnight.subtract(Duration(days: back));
    }
    final cutoff = _prevOrSameSunday(DateTime.now());

    DateTime? _parseYmd(String ymd) {
      if (ymd.isEmpty) return null;

      // すべて / 区切りに正規化
      ymd = ymd.replaceAll('-', '/');

      final p = ymd.split('/');
      if (p.length != 3) return null;

      final y = int.tryParse(p[0]);
      final m = int.tryParse(p[1]);
      final d = int.tryParse(p[2]);
      if (y == null || m == null || d == null) return null;

      return DateTime(y, m, d);
    }


    final weekly = wkAll.where((r) {
      final dt = _parseYmd((r['date'] ?? '').toString());
      return dt != null && !dt.isAfter(cutoff);
    }).toList()
      ..sort((a, b) {
        final adt = _parseYmd((a['date'] ?? '').toString()) ?? DateTime(1900);
        final bdt = _parseYmd((b['date'] ?? '').toString()) ?? DateTime(1900);
        return bdt.compareTo(adt);
      });

    if (!_isCurrent) return;
    setState(() {
      _daily   = daily;
      _weekly  = weekly.map((e) => Map<String, dynamic>.from(e)).toList();
      _monthly = monthly;
      _isLoading = false;
    });

    final weeklySavedCount = _weekly.where((r) {
      final c = (r['comment'] ?? '').toString().trim();
      return c.isNotEmpty;
    }).length;
    final weeklyVisibleCount = _weekly.length;

    debugPrint(
      '[history] daily=${_daily.length}, '
          'weeklySaved=$weeklySavedCount, weeklyVisible=$weeklyVisibleCount, '
          'monthly=${_monthly.length}',
    );
  }
// ===== 置換終了 =====




  bool get _backfillConnected => ManagedProductScope.of(context) == null ||
      (widget.scope?.verifiedGenerationConnected == true && widget.scope?.isPro() == true);

  Future<void> _backfillCurrentTab() async {
    if (!_isCurrent || _confirmingGeneration || !_backfillConnected) return;
    setState(() => _confirmingGeneration = true);
    try {
      await _confirmBackfill();
    } catch (_) {
      if (_isCurrent) {
        final t = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.aiResultUnavailable)));
      }
    } finally {
      if (_isCurrent) setState(() {
        _confirmingGeneration = false;
        _isLoading = false;
      });
    }
  }

  Future<void> _confirmBackfill() async {
    if (!_isCurrent) return;
    final managed = ManagedAppScope.of(context);
    if (widget.aiHistoryReader != null && managed == null) return;
    final s = S.of(context);
    final idx = _tab.index;
    final type = ['daily', 'weekly', 'monthly'][idx];
    final plan = await managed?.planBackfill(type);
    final dates = plan?.dates;
    final legacyStatus = managed == null && !AiConsentRequest.allowsLegacyFixture
        ? await _legacyBackfillStatus(type)
        : AiGenerationEligibility.notReady;
    if (!_isCurrent || !ManagedAppScope.stillCurrent(context, managed)) return;
    final t = AppLocalizations.of(context);
    if (managed == null && !AiConsentRequest.allowsLegacyFixture ||
        dates?.isEmpty == true) {
      if (plan?.unavailable == true || legacyStatus == AiGenerationEligibility.unavailable) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t.aiHistoryUnavailable)),
        );
      } else if (plan?.held == true || legacyStatus == AiGenerationEligibility.held) {
        await showPreviousAiComments(context);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t.aiNoBackfillCandidates)),
        );
      }
      return;
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        // title: Text('${labels[idx]}の欠け分を補完'),
        // content: const Text('不足しているAIコメントを一括生成します（APIコストあり）。続行しますか？'),
        title: Text(idx == 0 ? s.backfillTitleDaily : idx == 1 ? s.backfillTitleWeekly : s.backfillTitleMonthly),
        content: Text(dates == null ? s.backfillBody :
          '${t.aiEligibleBackfillCount(dates.length)}\n\n${s.backfillBody}'),

        actions: [
          // TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('キャンセル')),
          // ElevatedButton(onPressed: () => Navigator.pop(context, true), child: const Text('実行する')),

        TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(s.cancel)),
        ElevatedButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(s.run)),


        ],
      ),
    );
    if (ok != true || !_isCurrent ||
        !ManagedAppScope.stillCurrent(context, managed)) return;
    final request = await requestAiUse(context);
    if (request == null || !_isCurrent ||
        !ManagedAppScope.stillCurrent(context, managed)) return;
    await request.run(() => _performBackfill(idx, managed, dates));
  }

  Future<AiGenerationEligibility> _legacyBackfillStatus(String type) async {
    final rows = await CsvLoader.loadLatestCsvData(
      'HappinessLevelDB1_v2.csv', readOnly: true,
    );
    if (!_isCurrent) return AiGenerationEligibility.notReady;
    for (final day in aiHistoryBackfillDates(
      rows.map((row) => row.map((value) => value.toString()).toList()).toList(),
      type,
    )) {
      if (!_isCurrent) return AiGenerationEligibility.notReady;
      final key = '${day.year.toString().padLeft(4, '0')}/${day.month.toString().padLeft(2, '0')}/${day.day.toString().padLeft(2, '0')}';
      final saved = await CsvLoader.loadAiCommentForGeneration(date: key, type: type);
      if (saved == null) return AiGenerationEligibility.held;
      if (saved.isEmpty) return AiGenerationEligibility.unavailable;
    }
    return AiGenerationEligibility.notReady;
  }

  Future<void> _performBackfill(int idx, ManagedAppData? managed, List<DateTime>? dates) async {
    final s = S.of(context);

    setState(() => _isLoading = true);
    int added = 0;
    AiHistoryGenerationResult? failure;
    AiHistoryGenerationResult? cleanup;
    void observe(AiHistoryGenerationResult result) {
      switch (result.status) {
        case AiHistoryGenerationStatus.communicationFailed:
        case AiHistoryGenerationStatus.generationUnavailable:
        case AiHistoryGenerationStatus.failedBeforeReplacement:
          failure ??= result;
        case AiHistoryGenerationStatus.responseUnknown:
        case AiHistoryGenerationStatus.recoveryRequired:
          // A batch with an unverified save should not invite a blind retry.
          failure = result;
        case AiHistoryGenerationStatus.committedPendingCleanup:
          cleanup ??= result;
        default:
          break;
      }
    }

    if (managed != null) {
      if (!_isCurrent) return;
      final type = ['daily', 'weekly', 'monthly'][idx];
      added = await managed.backfill(
        type,
        dates!,
        canStart: () => _isCurrent,
        onResult: observe,
      );
    } else if (idx == 0) {
      added = await AiCommentService.backfillDailyMissing(onResult: observe);
    } else if (idx == 1) {
      added = await AiCommentService.backfillWeeklyMissing(onResult: observe);
    } else {
      added = await AiCommentService.backfillMonthlyMissing(onResult: observe);
    }

    if (!_isCurrent) return;
    await _reloadAllFromLog();
    if (!_isCurrent || AiConsentRequest.current?.stop != null) return;
    final doneMessage = idx == 0
        ? '${s.tabDaily}${s.backfillDoneSuffix(added)}'
        : idx == 1
        ? '${s.tabWeekly}${s.backfillDoneSuffix(added)}'
        : '${s.tabMonthly}${s.backfillDoneSuffix(added)}';

    final l10n = AppLocalizations.of(context);
    final message = [
      doneMessage,
      aiResultMessage(l10n, failure),
      aiResultMessage(l10n, cleanup),
    ].whereType<String>().join('\n');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _copyComment(AiHistoryKey key, String body) async {
    if (!_isCurrent) return;
    final reader = widget.aiHistoryReader;
    final shown = _managedView;
    if (reader == null || shown == null || !reader.isCurrent(shown)) return;
    final current = await reader.read();
    if (!_isCurrent || !identical(reader, widget.aiHistoryReader) ||
        !reader.isCurrent(shown) ||
        current.classifyKey(key.date, key.type) != AiHistoryKeyStatus.saved ||
        current.savedComment(key.date, key.type, preferredText: body) != body) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: body));
  }

  Future<void> _deleteComment(AiHistoryKey key, ManagedAiHistoryView view) async {
    final scope = widget.scope;
    if (!_isCurrent || _deleting || scope == null ||
        !identical(view, _managedView)) return;
    setState(() => _deleting = true);
    final t = AppLocalizations.of(context);
    try {
      var answered = false;
      void answer(BuildContext dialogContext, bool confirmed) {
        if (answered) return;
        answered = true;
        Navigator.pop(dialogContext, confirmed);
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          title: Text(t.aiDeleteCommentTitle),
          content: Text(t.aiDeleteCommentBody),
          actions: [
            TextButton(
              onPressed: () => answer(dialogContext, false),
              child: Text(S.of(dialogContext).cancel),
            ),
            TextButton(
              onPressed: () => answer(dialogContext, true),
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(dialogContext).colorScheme.error,
              ),
              child: Text(t.aiDeleteCommentAction),
            ),
          ],
        ),
      );
      if (confirmed != true || !_isCurrent ||
          ModalRoute.of(context)?.isCurrent == false) return;
      final outcome = await scope.writer.deleteViewedComment(view, key);
      if (!_isCurrent) return;
      var message = switch (outcome) {
        AiHistoryCommitStatus.blocked => t.aiDeleteCommentChanged,
        AiHistoryCommitStatus.failedBeforeReplacement => t.aiDeleteCommentFailed,
        _ => t.aiDeleteCommentUnverified,
      };
      if (outcome == AiHistoryCommitStatus.committed ||
          outcome == AiHistoryCommitStatus.committedPendingCleanup) {
        final current = await scope.reader.read();
        if (!_isCurrent) return;
        if (current.classifyKey(key.date, key.type) == AiHistoryKeyStatus.deleted) {
          message = t.aiDeleteCommentDone;
        }
      }
      _showDeletionMessage(message);
    } on Exception {
      _showDeletionMessage(t.aiDeleteCommentUnverified);
    } on StateError {
      _showDeletionMessage(t.aiDeleteCommentUnverified);
    } finally {
      if (_isCurrent) setState(() => _deleting = false);
    }
  }

  void _showDeletionMessage(String message) {
    if (!_isCurrent || ModalRoute.of(context)?.isCurrent == false) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _card({
    required String kind,
    required String type,
    required dynamic date,
    required dynamic body,
    String emptyMessage = 'コメントが保存されていません',
  }) {
    final subtitle = (date ?? '').toString().trim();
    final raw = (body ?? '').toString();
    final text = raw.trim();
    final target = normalizeAiHistoryKey(subtitle, type);
    final view = _managedView;
    final t = AppLocalizations.of(context);
    final coverage = view?.periodCoverage(subtitle, type);
    final canDelete = widget.scope != null && view != null && target != null &&
        view.classifyKey(target.date, target.type) == AiHistoryKeyStatus.saved &&
        view.rows.where((row) =>
            row['date'] == target.date && row['type'] == target.type).length == 1 &&
        view.savedComment(target.date, target.type) == raw;
    final icon =
    kind == S.of(context).tabDaily
        ? '🧡'
        : kind == S.of(context).tabWeekly
        ? '🗓'
        : '📅';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      margin: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
      decoration: BoxDecoration(
        color: AppThemeColors.surface(context, Colors.white),
        borderRadius: BorderRadius.circular(14),
        boxShadow: const [
          BoxShadow(
            blurRadius: 10,
            spreadRadius: 0,
            offset: Offset(0, 2),
            color: Color(0x14000000),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(icon, style: const TextStyle(fontSize: 16)),
              const SizedBox(width: 6),
              Text(
                kind,
                style: TextStyle(
                  fontSize: 13,
                  color: AppThemeColors.secondary(context, Colors.black54),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          if (coverage != null) Text(formatAiPeriodCoverage(t, coverage)),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.greenAccent.withOpacity(0.06),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              text.isNotEmpty ? text : emptyMessage,
              style: const TextStyle(
                fontSize: 14,
                height: 1.5,
              ),
            ),
          ),
          if (widget.scope != null && text.isNotEmpty && target != null)
            Wrap(
              children: [
                IconButton(
                  tooltip: t.aiCopyComment,
                  icon: const Icon(Icons.copy),
                  onPressed: _deleting ? null : () => _copyComment(target, raw),
                ),
                if (canDelete)
                  IconButton(
                    tooltip: t.aiDeleteCommentAction,
                    icon: const Icon(Icons.delete_outline),
                    onPressed: _deleting ? null : () => _deleteComment(target, view),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _tabHeaderButtons([String? type]) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AiPrivacyStatus(savedNotice: true),
        if (type != null && widget.scope != null)
          _firstPeriodAction(type, widget.scope!),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            OutlinedButton.icon(
              onPressed: _isLoading ? null : _reloadAllFromLog,
              icon: const Icon(Icons.refresh),
              label: Text(S.of(context).reload),
            ),
            if (_backfillConnected)
            ElevatedButton.icon(
              onPressed: _isLoading || _confirmingGeneration ? null : _backfillCurrentTab,
              icon: const Icon(Icons.construction),
              label: Text(S.of(context).backfill),
            ),
          ],
        ),
      ],
    ),
  );

  Widget _dailyTab() => Column(
    children: [
      _tabHeaderButtons(),
      Expanded(
        child: _daily.isEmpty
        //    ? const Center(child: Text('コメントが保存されていません'))
            ? Center(child: Text(S.of(context).emptyDaily))
            : ListView.builder(
          itemCount: _daily.length,
          itemBuilder: (_, i) {
            final r = _daily[i];
          //  return _card(kind: '日次', date: r['date'], body: r['comment']);
            return _card(
              kind: S.of(context).tabDaily,
              type: 'daily',
              date: r['date'],
              body: r['comment'],
            );
          },
        ),
      ),
    ],
  );

  Widget _weeklyTab() => Column(
    children: [
      _tabHeaderButtons('weekly'),
      Expanded(
        child: _weekly.isEmpty
        //    ? const Center(child: Text('この週のコメントは保存されていません'))
            ? Center(child: Text(S.of(context).emptyWeekly))
            : ListView.builder(
          itemCount: _weekly.length,
          itemBuilder: (_, i) {
            final r = _weekly[i];
            // return _card(kind: '週次', date: r['date'], body: r['comment'],
            //     emptyMessage: 'この週のコメントは保存されていません');
            return _card(
              kind: S.of(context).tabWeekly,
              type: 'weekly',
              date: r['date'],
              body: r['comment'],
              emptyMessage: S.of(context).emptyWeekly,
            );
          },
        ),
      ),
    ],
  );

  Widget _monthlyTab() => Column(
    children: [
      _tabHeaderButtons('monthly'),
      Expanded(
        child: _monthly.isEmpty
          //  ? const Center(child: Text('この月のコメントは保存されていません'))
            ? Center(child: Text(S.of(context).emptyMonthly))
            : ListView.builder(
          itemCount: _monthly.length,
          itemBuilder: (_, i) {
            final r = _monthly[i];
          //   return _card(kind: '月次', date: r['date'], body: r['comment'],
          //       emptyMessage: 'この月のコメントは保存されていません');
            return _card(
              kind: S.of(context).tabMonthly,
              type: 'monthly',
              date: r['date'],
              body: r['comment'],
              emptyMessage: S.of(context).emptyMonthly,
            );

           },
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(
        //title: const Text('AIコメント履歴'),
        title: Text(AppLocalizations.of(context).aiSavedComments),
        bottom: TabBar(
          controller: _tab,
         // tabs: const [Tab(text: '日次'), Tab(text: '週次'), Tab(text: '月次')],
            tabs: [Tab(text: s.tabDaily), Tab(text: s.tabWeekly), Tab(text: s.tabMonthly)],
        ),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : widget.aiHistoryReader != null && _managedUnavailable
              ? Center(child: Text(AppLocalizations.of(context).aiHistoryUnavailable))
              : TabBarView(
        controller: _tab,
        children: [
          _dailyTab(),
          _weeklyTab(),
          _monthlyTab(),
        ],
      ),
    );
  }
}
