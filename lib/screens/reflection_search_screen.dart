import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../gen_l10n/app_localizations.dart';
import '../l10n/ai_period_coverage.dart';
import '../models/reflection_record.dart';
import '../services/reflection_repository.dart';
import '../services/ai_history_store.dart';
import '../services/reflection_search_service.dart';
import 'one_day_view.dart';

enum _SourceFilter { all, gratitude, memo, ai, favorite }

enum _PeriodFilter { all, oneMonth, threeMonths, oneYear, custom }

class ReflectionSearchScreen extends StatelessWidget {
  final ReflectionRepository? repository;
  final void Function(BuildContext, ReflectionRecord)? onOpenDay;
  final DateTime Function() now;

  const ReflectionSearchScreen({
    super.key,
    this.repository,
    this.onOpenDay,
    this.now = DateTime.now,
  });

  @override
  Widget build(BuildContext context) {
    final resolved = ManagedAppScope.resolve(
      context, repository,
      (scope) => repository?.includeAi == false
          ? ReflectionRepository(
              documentsDirectory: scope.store.directory,
              aiHistoryReader: scope.reader,
              includeAi: false,
            )
          : scope.reflection,
      accepts: (scope, supplied) => supplied.canBindTo(scope.store.directory, scope.reader),
    );
    final scope = resolved.scope;
    if (resolved.blocked || (scope != null && onOpenDay != null)) {
      return ManagedAppScope.unavailable(context);
    }
    return _ReflectionSearchContent(
      scope: scope,
      key: ValueKey((scope, resolved.value?.includeAi)),
      repository: resolved.value ?? const ReflectionRepository(),
      now: scope?.now ?? now,
      onOpenDay: onOpenDay,
    );
  }
}

class _ReflectionSearchContent extends StatefulWidget {
  const _ReflectionSearchContent({
    super.key, required this.scope, required this.repository, required this.now, this.onOpenDay,
  });
  final ReflectionRepository repository;
  final void Function(BuildContext, ReflectionRecord)? onOpenDay;
  final DateTime Function() now;

  final ManagedAppData? scope;

  @override
  State<_ReflectionSearchContent> createState() => _ReflectionSearchScreenState();
}

class _ReflectionSearchScreenState extends State<_ReflectionSearchContent> {
  bool get _isCurrent =>
      mounted && ManagedAppScope.stillCurrent(context, widget.scope);

  final _controller = TextEditingController();
  final _service = const ReflectionSearchService();
  final _ymd = DateFormat('yyyy/MM/dd');

  List<ReflectionRecord> _records = [];
  List<ReflectionRecord> _results = [];
  List<String> _failedSources = [];
  List<Map<String, String>> _csvData = const [];
  Set<String> _recordedDates = const {};
  Map<String, String> _savedAiDailyComments = const {};

  ReflectionSearchMode _mode = ReflectionSearchMode.and;
  _SourceFilter _source = _SourceFilter.all;
  _PeriodFilter _period = _PeriodFilter.all;

  DateTimeRange? _customRange;

  bool _loading = true;
  bool _loadFailed = false;
  int _aiReadRequest = 0;
  ManagedAiHistoryReader? get _aiReader => widget.repository.aiHistoryReader;

  AppLocalizations get _l10n => AppLocalizations.of(context);

  @override
  void initState() {
    super.initState();
    _controller.addListener(_runSearch);
    _aiReader?.changes.addListener(_onAiHistoryChange);
    _load();
  }

  @override
  void dispose() {
    _aiReader?.changes.removeListener(_onAiHistoryChange);
    _controller.removeListener(_runSearch);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_ReflectionSearchContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldReader = oldWidget.repository.aiHistoryReader;
    if (!identical(oldReader, _aiReader)) {
      oldReader?.changes.removeListener(_onAiHistoryChange);
      _aiReader?.changes.addListener(_onAiHistoryChange);
      _onAiHistoryChange();
    }
  }

  static bool _isAi(ReflectionRecord record) => switch (record.source) {
    ReflectionSource.aiDaily ||
    ReflectionSource.aiWeekly ||
    ReflectionSource.aiMonthly => true,
    _ => false,
  };

  void _onAiHistoryChange() {
    if (!_isCurrent) return;
    final request = ++_aiReadRequest;
    _records = _records.where((record) => !_isAi(record)).toList();
    _savedAiDailyComments = const {};
    _runSearch();
    final reader = _aiReader;
    if (reader != null && !reader.updating) {
      _refreshManagedAi(reader, request);
    }
  }

  Future<void> _refreshManagedAi(
    ManagedAiHistoryReader reader,
    int request,
  ) async {
    final view = await reader.read();
    if (!_isCurrent ||
        request != _aiReadRequest ||
        !identical(reader, _aiReader) ||
        !reader.isCurrent(view))
      return;
    final ai =
        view.available
            ? ReflectionRepository.managedAiRecords(view)
            : const <ReflectionRecord>[];
    _records = [..._records.where((record) => !_isAi(record)), ...ai];
    _failedSources = [
      ..._failedSources.where(
        (source) => source != ReflectionRepository.aiFile,
      ),
      if (!view.available) ReflectionRepository.aiFile,
    ];
    _runSearch();
  }

  bool _stillVisible(
    ReflectionRecord record,
    ManagedAiHistoryReader reader,
    ManagedAiHistoryView view,
  ) =>
      _isCurrent &&
      identical(reader, _aiReader) &&
      reader.isCurrent(view) &&
      ReflectionRepository.managedAiRecords(view).any(
        (current) =>
            current.date == record.date &&
            current.source == record.source &&
            current.text == record.text,
      );

  Future<void> _load() async {
    if (!_isCurrent) return;
    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      final result = await widget.repository.load();

      if (!_isCurrent) return;

      final reader = _aiReader;
      final view = result.managedAiView;
      final fresh = reader == null || (view != null && reader.isCurrent(view));
      setState(() {
        _records =
            fresh
                ? result.records
                : result.records.where((record) => !_isAi(record)).toList();
        _failedSources = result.failedSources;
        _csvData = result.csvData;
        _recordedDates =
            _csvData.map((row) => row['日付']).whereType<String>().toSet();
        _savedAiDailyComments =
            reader == null ? result.savedAiDailyComments : const {};
        _loading = false;
      });

      _runSearch();
      if (!fresh && !reader.updating) {
        _refreshManagedAi(reader, ++_aiReadRequest);
      }
    } catch (_) {
      if (!_isCurrent) return;

      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  Set<ReflectionSource>? _selectedSources() {
    return switch (_source) {
      _SourceFilter.all => null,
      _SourceFilter.gratitude => {ReflectionSource.gratitude},
      _SourceFilter.memo => {ReflectionSource.memo},
      _SourceFilter.ai => {
        ReflectionSource.aiDaily,
        ReflectionSource.aiWeekly,
        ReflectionSource.aiMonthly,
      },
      _SourceFilter.favorite => {ReflectionSource.favoriteWord},
    };
  }

  DateTime _monthsAgo(DateTime date, int months) {
    final target = DateTime(date.year, date.month - months, 1);

    final lastDay = DateTime(target.year, target.month + 1, 0).day;

    return DateTime(
      target.year,
      target.month,
      date.day > lastDay ? lastDay : date.day,
    );
  }

  DateTime? _fromDate() {
    final now = widget.now();

    return switch (_period) {
      _PeriodFilter.all => null,
      _PeriodFilter.oneMonth => _monthsAgo(now, 1),
      _PeriodFilter.threeMonths => _monthsAgo(now, 3),
      _PeriodFilter.oneYear => _monthsAgo(now, 12),
      _PeriodFilter.custom => _customRange?.start,
    };
  }

  DateTime? _toDate() {
    return switch (_period) {
      _PeriodFilter.all => null,
      _PeriodFilter.custom => _customRange?.end,
      _ => widget.now(),
    };
  }

  void _runSearch() {
    if (!_isCurrent) return;

    final results = _service.search(
      records: _records,
      query: _controller.text,
      mode: _mode,
      sources: _selectedSources(),
      from: _fromDate(),
      to: _toDate(),
    );

    setState(() {
      _results = results;
    });
  }

  String _dateLabel(DateTime date) {
    return DateFormat(
      _l10n.reflectionSearchDatePattern,
      _l10n.localeName,
    ).format(date);
  }

  String _sourceLabel(_SourceFilter source) {
    return switch (source) {
      _SourceFilter.all => _l10n.reflectionSearchSourceAll,
      _SourceFilter.gratitude => _l10n.reflectionSearchGratitude,
      _SourceFilter.memo => _l10n.reflectionSearchSourceNotes,
      _SourceFilter.ai => _l10n.reflectionSearchSourceAi,
      _SourceFilter.favorite => _l10n.reflectionSearchSourceFavorites,
    };
  }

  String _periodLabel(_PeriodFilter period) {
    return switch (period) {
      _PeriodFilter.all => _l10n.reflectionSearchPeriodAll,
      _PeriodFilter.oneMonth => _l10n.reflectionSearchPeriodOneMonth,
      _PeriodFilter.threeMonths => _l10n.reflectionSearchPeriodThreeMonths,
      _PeriodFilter.oneYear => _l10n.reflectionSearchPeriodOneYear,
      _PeriodFilter.custom => _l10n.reflectionSearchPeriodCustom,
    };
  }

  String _recordLabel(ReflectionRecord record) {
    return switch (record.source) {
      ReflectionSource.gratitude => _l10n.reflectionSearchGratitude,
      ReflectionSource.memo => _l10n.reflectionSearchResultNote,
      ReflectionSource.aiDaily => _l10n.reflectionSearchResultDailyAi,
      ReflectionSource.aiWeekly => _l10n.reflectionSearchResultWeeklyAi,
      ReflectionSource.aiMonthly => _l10n.reflectionSearchResultMonthlyAi,
      ReflectionSource.favoriteWord => _l10n.reflectionSearchResultFavorite,
    };
  }

  IconData _recordIcon(ReflectionSource source) {
    return switch (source) {
      ReflectionSource.gratitude => Icons.favorite_border,
      ReflectionSource.memo => Icons.edit_note,
      ReflectionSource.aiDaily => Icons.auto_awesome,
      ReflectionSource.aiWeekly => Icons.date_range,
      ReflectionSource.aiMonthly => Icons.calendar_month,
      ReflectionSource.favoriteWord => Icons.star_border,
    };
  }

  Future<void> _selectPeriod(_PeriodFilter? value) async {
    if (value == null) return;

    if (value == _PeriodFilter.custom) {
      final now = widget.now();

      var firstDate = DateTime(2000);
      var lastDate = DateTime(now.year, now.month, now.day);

      for (final record in _records) {
        if (record.date.isBefore(firstDate)) {
          firstDate = record.date;
        }

        if (record.date.isAfter(lastDate)) {
          lastDate = record.date;
        }
      }

      final range = await showDateRangePicker(
        context: context,
        firstDate: firstDate,
        lastDate: lastDate,
        initialDateRange: _customRange,
      );

      if (!_isCurrent || range == null) return;

      setState(() {
        _customRange = range;
        _period = value;
      });
    } else {
      setState(() {
        _period = value;
      });
    }

    _runSearch();
  }

  TextSpan _highlightedText(String text) {
    final keywords = _service.tokenize(_controller.text);
    final colors = Theme.of(context).colorScheme;

    if (keywords.isEmpty) {
      return TextSpan(text: text);
    }

    keywords.sort((a, b) => b.length.compareTo(a.length));

    final pattern = RegExp(
      keywords.map(RegExp.escape).join('|'),
      caseSensitive: false,
      unicode: true,
    );

    final spans = <TextSpan>[];
    var position = 0;

    for (final match in pattern.allMatches(text)) {
      if (match.start > position) {
        spans.add(TextSpan(text: text.substring(position, match.start)));
      }

      spans.add(
        TextSpan(
          text: match.group(0),
          style: TextStyle(
            backgroundColor: colors.tertiaryContainer,
            color: colors.onTertiaryContainer,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

      position = match.end;
    }

    if (position < text.length) {
      spans.add(TextSpan(text: text.substring(position)));
    }

    return TextSpan(children: spans);
  }

  Future<void> _copy(ReflectionRecord record) async {
    if (!_isCurrent) return;
    final reader = _aiReader;
    if (reader != null && _isAi(record)) {
      final view = await reader.read();
      if (!_stillVisible(record, reader, view)) return;
    }
    await Clipboard.setData(ClipboardData(text: record.text));

    if (!_isCurrent) return;

    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(_l10n.reflectionSearchCopied)));
  }

  bool _canOpenDay(ReflectionRecord record) {
    if (record.source != ReflectionSource.gratitude &&
        record.source != ReflectionSource.memo &&
        record.source != ReflectionSource.aiDaily) {
      return false;
    }

    return _recordedDates.contains(_ymd.format(record.date));
  }

  Future<void> _openDay(ReflectionRecord record) async {
    if (!_isCurrent) return;
    final reader = _aiReader;
    if (reader != null && _isAi(record)) {
      final view = await reader.read();
      if (!_stillVisible(record, reader, view)) return;
    }
    final onOpenDay = widget.onOpenDay;
    if (onOpenDay != null) {
      onOpenDay(context, record);
      return;
    }

    FocusScope.of(context).unfocus();
    final dateKey = _ymd.format(record.date);
    final csvData = _csvData;
    final rowIndex = record.dailyRowIndex;
    final selectedRow =
        rowIndex != null && rowIndex >= 0 && rowIndex < csvData.length
            ? csvData[rowIndex]
            : null;
    // A matching older comment should display when its own result is opened.
    final comments =
        record.source == ReflectionSource.aiDaily
            ? {..._savedAiDailyComments, dateKey: record.text}
            : _savedAiDailyComments;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (_) => OneDayView(
              csvData: csvData,
              selectedRow: selectedRow,
              selectedDate: record.date,
              savedAiDailyComments: reader == null ? comments : const {},
              aiHistoryReader: reader,
              preferredSavedAiText:
                  record.source == ReflectionSource.aiDaily
                      ? record.text
                      : null,
            ),
      ),
    );
  }

  Widget _buildFilters() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _controller,
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _runSearch(),
          decoration: InputDecoration(
            hintText: _l10n.reflectionSearchHint,
            prefixIcon: const Icon(Icons.search),
            suffixIcon:
                _controller.text.isEmpty
                    ? null
                    : IconButton(
                      tooltip: _l10n.reflectionSearchClear,
                      icon: const Icon(Icons.clear),
                      onPressed: _controller.clear,
                    ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _l10n.reflectionSearchKeywordHelp,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        SegmentedButton<ReflectionSearchMode>(
          segments: [
            ButtonSegment(
              value: ReflectionSearchMode.and,
              label: Text(_l10n.reflectionSearchModeAnd),
            ),
            ButtonSegment(
              value: ReflectionSearchMode.or,
              label: Text(_l10n.reflectionSearchModeOr),
            ),
          ],
          selected: {_mode},
          onSelectionChanged: (values) {
            setState(() => _mode = values.first);
            _runSearch();
          },
          showSelectedIcon: false,
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<_SourceFilter>(
          initialValue: _source,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _l10n.reflectionSearchSourceLabel,
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final source in _SourceFilter.values)
              if (widget.repository.includeAi || source != _SourceFilter.ai)
                DropdownMenuItem(
                  value: source,
                  child: Text(_sourceLabel(source)),
                ),
          ],
          onChanged: (value) {
            if (value == null) return;
            setState(() => _source = value);
            _runSearch();
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<_PeriodFilter>(
          key: ValueKey(_period),
          initialValue: _period,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: _l10n.reflectionSearchPeriodLabel,
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final period in _PeriodFilter.values)
              DropdownMenuItem(
                value: period,
                child: Text(_periodLabel(period)),
              ),
          ],
          onChanged: _selectPeriod,
        ),
        if (_period == _PeriodFilter.custom && _customRange != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton(
              onPressed: () => _selectPeriod(_PeriodFilter.custom),
              child: Text(
                _l10n.reflectionSearchDateRange(
                  _dateLabel(_customRange!.start),
                  _dateLabel(_customRange!.end),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildRecord(ReflectionRecord record) {
    final colors = Theme.of(context).colorScheme;

    final text = _highlightedText(record.text);
    final bodyStyle = TextStyle(fontSize: 16, height: 1.6, color: colors.onSurface);
    return Card(
      color: colors.surfaceContainerLow,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  _recordIcon(record.source),
                  size: 20,
                  color: colors.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _recordLabel(record),
                    style: TextStyle(
                      color: colors.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: MaterialLocalizations.of(context).copyButtonLabel,
                  icon: const Icon(Icons.copy_outlined),
                  onPressed: () => _copy(record),
                ),
              ],
            ),
            Text(
              _dateLabel(record.date),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (record.aiPeriodCoverage case final coverage?)
              Text(formatAiPeriodCoverage(_l10n, coverage)),
            const SizedBox(height: 12),
            if (_aiReader != null && _isAi(record))
              // The platform selection menu would bypass the verified copy action.
              Text.rich(text, style: bodyStyle)
            else
              SelectableText.rich(text, style: bodyStyle),
            if (_canOpenDay(record))
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => _openDay(record),
                  icon: const Icon(Icons.insert_chart_outlined),
                  label: Text(_l10n.reflectionSearchOpenDayGraph),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessage(IconData icon, String title, String message) {
    final colors = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 32),
      child: Column(
        children: [
          Icon(icon, size: 44, color: colors.onSurfaceVariant),
          const SizedBox(height: 16),
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasQuery = _service.tokenize(_controller.text).isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: Text(_l10n.reflectionSearchTitle),
        actions: [
          IconButton(
            tooltip: _l10n.favoriteWordsReload,
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView.builder(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.all(16),
              itemCount:
                  1 +
                  (!_loading && !_loadFailed && hasQuery ? _results.length : 0),
              itemBuilder: (context, index) {
                if (index > 0) {
                  return _buildRecord(_results[index - 1]);
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _l10n.reflectionSearchIntro,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 16,
                        color: colors.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 20),
                    _buildFilters(),
                    const SizedBox(height: 20),
                    if (_loading)
                      Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: CircularProgressIndicator(
                            semanticsLabel: _l10n.reflectionSearchLoading,
                          ),
                        ),
                      )
                    else if (_loadFailed)
                      _buildMessage(
                        Icons.error_outline,
                        _l10n.reflectionSearchLoadFailedTitle,
                        _l10n.reflectionSearchLoadFailedBody,
                      )
                    else ...[
                      if (_failedSources.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            _l10n.reflectionSearchPartialLoadWarning,
                            style: TextStyle(color: colors.error),
                          ),
                        ),
                      if (!hasQuery)
                        _buildMessage(
                          Icons.auto_stories_outlined,
                          _l10n.reflectionSearchPromptTitle,
                          _l10n.reflectionSearchPromptBody,
                        )
                      else ...[
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            _l10n.reflectionSearchResultCount(_results.length),
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        if (_results.isEmpty)
                          _buildMessage(
                            Icons.search_off,
                            _l10n.reflectionSearchNoResultsTitle,
                            _l10n.reflectionSearchNoResultsBody,
                          ),
                      ],
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
