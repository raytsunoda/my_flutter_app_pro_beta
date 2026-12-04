import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../models/reflection_record.dart';
import '../services/reflection_repository.dart';
import '../services/reflection_search_service.dart';
import 'one_day_view.dart';

enum _SourceFilter { all, gratitude, memo, ai, favorite }

enum _PeriodFilter { all, oneMonth, threeMonths, oneYear, custom }

class ReflectionSearchScreen extends StatefulWidget {
  final ReflectionRepository repository;
  final void Function(BuildContext, ReflectionRecord)? onOpenDay;

  const ReflectionSearchScreen({
    super.key,
    this.repository = const ReflectionRepository(),
    this.onOpenDay,
  });

  @override
  State<ReflectionSearchScreen> createState() => _ReflectionSearchScreenState();
}

class _ReflectionSearchScreenState extends State<ReflectionSearchScreen> {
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

  bool get _isJa => Localizations.localeOf(context).languageCode == 'ja';

  String _tr(String ja, String en) => _isJa ? ja : en;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_runSearch);
    _load();
  }

  @override
  void dispose() {
    _controller.removeListener(_runSearch);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });

    try {
      final result = await widget.repository.load();

      if (!mounted) return;

      setState(() {
        _records = result.records;
        _failedSources = result.failedSources;
        _csvData = result.csvData;
        _recordedDates =
            _csvData.map((row) => row['日付']).whereType<String>().toSet();
        _savedAiDailyComments = result.savedAiDailyComments;
        _loading = false;
      });

      _runSearch();
    } catch (_) {
      if (!mounted) return;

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
    final now = DateTime.now();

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
      _ => DateTime.now(),
    };
  }

  void _runSearch() {
    if (!mounted) return;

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
      _isJa ? 'yyyy/MM/dd' : 'MMM d, yyyy',
      _isJa ? 'ja' : 'en',
    ).format(date);
  }

  String _sourceLabel(_SourceFilter source) {
    return switch (source) {
      _SourceFilter.all => _tr('すべて', 'All sources'),
      _SourceFilter.gratitude => _tr('感謝の言葉', 'Gratitude'),
      _SourceFilter.memo => _tr('メモ', 'Notes'),
      _SourceFilter.ai => _tr('AIコメント', 'AI comments'),
      _SourceFilter.favorite => _tr('お気に入りの言葉', 'Favorites'),
    };
  }

  String _periodLabel(_PeriodFilter period) {
    return switch (period) {
      _PeriodFilter.all => _tr('全期間', 'All time'),
      _PeriodFilter.oneMonth => _tr('過去1か月', 'Past month'),
      _PeriodFilter.threeMonths => _tr('過去3か月', 'Past 3 months'),
      _PeriodFilter.oneYear => _tr('過去1年', 'Past year'),
      _PeriodFilter.custom => _tr('期間を指定', 'Custom range'),
    };
  }

  String _recordLabel(ReflectionRecord record) {
    return switch (record.source) {
      ReflectionSource.gratitude => _tr('感謝の言葉', 'Gratitude'),
      ReflectionSource.memo => _tr('メモ', 'Note'),
      ReflectionSource.aiDaily => _tr('AIコメント・1日', 'AI comment · Daily'),
      ReflectionSource.aiWeekly => _tr('AIコメント・1週', 'AI comment · Weekly'),
      ReflectionSource.aiMonthly => _tr('AIコメント・1か月', 'AI comment · Monthly'),
      ReflectionSource.favoriteWord => _tr('お気に入りの言葉', 'Favorite words'),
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
      final now = DateTime.now();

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

      if (!mounted || range == null) return;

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

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_tr('コピーしました', 'Copied to clipboard'))),
    );
  }

  bool _canOpenDay(ReflectionRecord record) {
    if (record.source != ReflectionSource.gratitude &&
        record.source != ReflectionSource.memo &&
        record.source != ReflectionSource.aiDaily) {
      return false;
    }

    return _recordedDates.contains(_ymd.format(record.date));
  }

  void _openDay(ReflectionRecord record) {
    final onOpenDay = widget.onOpenDay;
    if (onOpenDay != null) {
      onOpenDay(context, record);
      return;
    }

    FocusScope.of(context).unfocus();
    final dateKey = _ymd.format(record.date);
    // A matching older comment should display when its own result is opened.
    final comments =
        record.source == ReflectionSource.aiDaily
            ? {..._savedAiDailyComments, dateKey: record.text}
            : _savedAiDailyComments;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (_) => OneDayView(
              csvData: _csvData,
              selectedDate: record.date,
              savedAiDailyComments: comments,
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
            hintText: _tr('キーワードを入力', 'Enter keywords'),
            prefixIcon: const Icon(Icons.search),
            suffixIcon:
                _controller.text.isEmpty
                    ? null
                    : IconButton(
                      tooltip: _tr('クリア', 'Clear'),
                      icon: const Icon(Icons.clear),
                      onPressed: _controller.clear,
                    ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _tr(
            '複数の言葉はスペースで区切って入力できます。',
            'Separate multiple keywords with spaces.',
          ),
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        SegmentedButton<ReflectionSearchMode>(
          segments: [
            ButtonSegment(
              value: ReflectionSearchMode.and,
              label: Text(_tr('すべて (AND)', 'All (AND)')),
            ),
            ButtonSegment(
              value: ReflectionSearchMode.or,
              label: Text(_tr('いずれか (OR)', 'Any (OR)')),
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
            labelText: _tr('検索対象', 'Search source'),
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
            labelText: _tr('検索期間', 'Date range'),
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
                '${_dateLabel(_customRange!.start)}'
                ' – ${_dateLabel(_customRange!.end)}',
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildRecord(ReflectionRecord record) {
    final colors = Theme.of(context).colorScheme;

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
                  tooltip: _tr('コピー', 'Copy'),
                  icon: const Icon(Icons.copy_outlined),
                  onPressed: () => _copy(record.text),
                ),
              ],
            ),
            Text(
              _dateLabel(record.date),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            SelectableText.rich(
              _highlightedText(record.text),
              style: TextStyle(
                fontSize: 16,
                height: 1.6,
                color: colors.onSurface,
              ),
            ),
            if (_canOpenDay(record))
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => _openDay(record),
                  icon: const Icon(Icons.insert_chart_outlined),
                  label: Text(_tr('1日グラフを見る', 'View 1-day graph')),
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
        title: Text(_tr('幸せ感の再発見', 'Rediscover Your Happiness')),
        actions: [
          IconButton(
            tooltip: _tr('再読み込み', 'Reload'),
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
                      _tr(
                        '振り返ることで、見えてくる幸せ感。',
                        'Discover happiness through reflection.',
                      ),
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
                      const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: CircularProgressIndicator(),
                        ),
                      )
                    else if (_loadFailed)
                      _buildMessage(
                        Icons.error_outline,
                        _tr('記録を読み込めませんでした', 'Unable to load records'),
                        _tr('再読み込みをお試しください。', 'Please try reloading.'),
                      )
                    else ...[
                      if (_failedSources.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            _tr(
                              '一部の記録を読み込めませんでした。'
                                  '読み込めた記録のみ表示します。',
                              'Some records could not be loaded. '
                                  'Available records are shown.',
                            ),
                            style: TextStyle(color: colors.error),
                          ),
                        ),
                      if (!hasQuery)
                        _buildMessage(
                          Icons.auto_stories_outlined,
                          _tr(
                            '過去の自分の言葉に、もう一度出会う。',
                            'Reconnect with your own words.',
                          ),
                          _tr(
                            '思い浮かんだ言葉から、'
                                'これまでの記録を振り返ってみましょう。',
                            'Enter a keyword to explore '
                                'your past reflections.',
                          ),
                        )
                      else ...[
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            _tr(
                              '検索結果：${_results.length}件',
                              '${_results.length} results',
                            ),
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        if (_results.isEmpty)
                          _buildMessage(
                            Icons.search_off,
                            _tr('該当する記録がありません', 'No matching records'),
                            _tr(
                              '別の言葉や検索条件で'
                                  'お試しください。',
                              'Try different keywords or filters.',
                            ),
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
