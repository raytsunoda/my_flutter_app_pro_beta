import '../services/managed_app_data.dart';
import 'dart:math';
import 'package:unorm_dart/unorm_dart.dart' as unorm;
import 'package:flutter/material.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import '../ui/app_theme_colors.dart';

class TipsScreen extends StatefulWidget {
  const TipsScreen({super.key});

  @override
  State<TipsScreen> createState() => _TipsScreenState();
}

class _TipsScreenState extends State<TipsScreen> {
  late List<Map<String, String>> _allTips = [];
  late List<Map<String, String>> _currentTips = [];
  late List<int> _steps = [0, 0, 0];

  bool _lastIsRestart = false;
  bool _lastIsLowSleep = false;
  bool _lastIsLowMood = false;

  final _random = Random();
  String _language = 'ja';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = Localizations.localeOf(context).languageCode;
    if (_language != language) {
      _language = language;
      if (_allTips.isNotEmpty) {
        _shuffleAndPick();
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _loadCsv();
  }


  Future<void> _loadCsv() async {
    final managed = ManagedAppScope.of(context);
    final data = await CsvLoader.loadCsvAsMapList('daily_insights.csv');
    if (data.isEmpty) return;

    final csvMatrix = managed == null
        ? await CsvLoader.loadLatestCsvData('HappinessLevelDB1_v2.csv')
        : await managed.loadDaily();
    final radar = CsvLoader.radarScoresFromLatestRow(csvMatrix);

    final isRestart = _isRestartUser(csvMatrix);
    final isLowSleep = _isLowSleep(radar);
    final isLowMood = _isLowMood(csvMatrix);

    debugPrint('🟣 isRestart=$isRestart, isLowSleep=$isLowSleep, isLowMood=$isLowMood');

    if (!mounted) return;

    setState(() {
      _allTips = data;
      _lastIsRestart = isRestart;
      _lastIsLowSleep = isLowSleep;
      _lastIsLowMood = isLowMood;

      _pickTipsByCondition(
        isRestart: _lastIsRestart,
        isLowSleep: _lastIsLowSleep,
        isLowMood: _lastIsLowMood,
      );
    });
  }
  bool _isRestartUser(List<List<String>> csvMatrix) {
    if (csvMatrix.length <= 2) return false;

    try {
      final rows = csvMatrix.skip(1).toList();
      if (rows.length < 2) return false;

      final lastDate = DateTime.parse(
        rows.last[0].replaceAll('/', '-'),
      );
      final prevDate = DateTime.parse(
        rows[rows.length - 2][0].replaceAll('/', '-'),
      );

      return lastDate.difference(prevDate).inDays >= 3;
    } catch (_) {
      return false;
    }
  }

  bool _isLowSleep(List<double> radar) {
    if (radar.isEmpty) return false;
    return radar[0] <= 2.0;
  }

  bool _isLowMood(List<List<String>> csvMatrix) {
    if (csvMatrix.length <= 1) return false;

    try {
      final lastRow = csvMatrix.last;
      if (lastRow.length < 2) return false;

      final mood = double.tryParse(lastRow[1]) ?? 0;
      return mood <= 2.0;
    } catch (_) {
      return false;
    }
  }


  void _shuffleAndPick() {
    _pickTipsByCondition(
      isRestart: _lastIsRestart,
      isLowSleep: _lastIsLowSleep,
      isLowMood: _lastIsLowMood,
    );
  }


  void _pickTipsByCondition({
    required bool isRestart,
    required bool isLowSleep,
    required bool isLowMood,
  }) {
    List<Map<String, String>> primary = [];
    List<Map<String, String>> fallbackAny = [];

    if (isRestart) {
      primary = _allTips
          .where((tip) => (tip['restart_state'] ?? 'any') == 'yes')
          .toList();

      fallbackAny = _allTips.where((tip) {
        return (tip['restart_state'] ?? 'any') == 'any';
      }).toList();
    } else if (isLowSleep) {
      primary = _allTips
          .where((tip) => (tip['sleep_state'] ?? 'any') == 'low')
          .toList();

      fallbackAny = _allTips.where((tip) {
        return (tip['sleep_state'] ?? 'any') == 'any';
      }).toList();
    } else if (isLowMood) {
      primary = _allTips
          .where((tip) => (tip['mood_state'] ?? 'any') == 'low')
          .toList();

      fallbackAny = _allTips.where((tip) {
        return (tip['mood_state'] ?? 'any') == 'any';
      }).toList();
    } else {
      primary = _allTips.where((tip) {
        final mood = tip['mood_state'] ?? 'any';
        final sleep = tip['sleep_state'] ?? 'any';
        final restart = tip['restart_state'] ?? 'any';

        return mood == 'any' && sleep == 'any' && restart == 'any';
      }).toList();
    }

    primary.shuffle(_random);
    fallbackAny.shuffle(_random);

    final keys = <String>{};
    final selected = <Map<String, String>>[];

    void addUnique(Iterable<Map<String, String>> candidates) {
      for (final tip in candidates) {
        if (selected.length >= 3) break;

        var key = unorm.nfkc(_textForStep(tip, 0));
        if (_language == 'ja') {
          key = key.replaceAll('、', '');
        }
        key = key.replaceAll(RegExp(r'\s+'), ' ').trim();

        if (keys.add(key)) {
          selected.add(tip);
        }
      }
    }

    addUnique(primary);
    addUnique(fallbackAny);

    if (selected.length < 3) {
      final extra = [..._allTips]..shuffle(_random);
      addUnique(extra);
    }

    _currentTips = selected;
    _steps = List<int>.filled(_currentTips.length, 0);

    debugPrint('🟣 isRestart=$isRestart, isLowSleep=$isLowSleep, isLowMood=$isLowMood');
    debugPrint('🟢 selected tip ids = ${_currentTips.map((e) => e['id']).toList()}');
    debugPrint('🟢 selected categories = ${_currentTips.map((e) => e['category']).toList()}');
    debugPrint('🟢 selected restart_state = ${_currentTips.map((e) => e['restart_state']).toList()}');
    debugPrint('🟢 selected sleep_state = ${_currentTips.map((e) => e['sleep_state']).toList()}');
    debugPrint('🟢 selected mood_state = ${_currentTips.map((e) => e['mood_state']).toList()}');
  }



  void _nextStep(int idx) {
    setState(() => _steps[idx] = (_steps[idx] + 1) % 3);
  }

  String _textForStep(Map<String, String> tip, int step) {
    final lang = _language;
    final isEn = lang == 'en';

    switch (step) {
      case 0:
        return isEn
            ? (tip['negative_en'] ??
            tip['negative'] ??
            tip['ネガ'] ??
            tip['ネガティブ表現'] ??
            AppLocalizations.of(context)!.tipsMissingNegative)
            : (tip['negative_ja'] ??
            tip['negative'] ??
            tip['ネガ'] ??
            tip['ネガティブ表現'] ??
            AppLocalizations.of(context)!.tipsMissingNegative);

      case 1:
        return isEn
            ? (tip['positive_en'] ??
            tip['positive'] ??
            tip['ポジ'] ??
            tip['ポジティブ表現'] ??
            AppLocalizations.of(context)!.tipsMissingPositive)
            : (tip['positive_ja'] ??
            tip['positive'] ??
            tip['ポジ'] ??
            tip['ポジティブ表現'] ??
            AppLocalizations.of(context)!.tipsMissingPositive);

      case 2:
        return isEn
            ? (tip['episode_en'] ??
            tip['episode'] ??
            tip['エピソード'] ??
            AppLocalizations.of(context)!.tipsMissingEpisode)
            : (tip['episode_ja'] ??
            tip['episode'] ??
            tip['エピソード'] ??
            AppLocalizations.of(context)!.tipsMissingEpisode);

      default:
        return '';
    }
  }

  Color _colorForStep(int step) {
    return AppThemeColors.tipCard(context, step);
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;

    return Scaffold(
      backgroundColor: AppThemeColors.isDark(context)
          ? Theme.of(context).scaffoldBackgroundColor
          : Colors.lightBlue.shade50,
      appBar: AppBar(
        //title: const Text('気持ちが少し楽になるヒント'),
        title: Text(t.tipsTitle),
        backgroundColor: AppThemeColors.adaptive(context, Colors.teal.shade400, Colors.teal.shade800),
      ),
      body: _currentTips.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
        itemCount: _currentTips.length,
        separatorBuilder: (_, __) => const SizedBox(height: 16),
        itemBuilder: (context, idx) {
          final tip = _currentTips[idx];
          final step = _steps[idx];

          return InkWell(
            onTap: () => _nextStep(idx),
            borderRadius: BorderRadius.circular(16),
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: _colorForStep(step),
                borderRadius: BorderRadius.circular(16),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black12,
                    blurRadius: 6,
                    offset: Offset(2, 2),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                //  Text('No.${tip['No.'] ?? '-'}',
                //  Text('${t.tipsNoPrefix}${tip['No.'] ?? '-'}',
                  Text('${t.tipsNoPrefix}${tip['id'] ?? tip['No.'] ?? '-'}',
                    style: TextStyle(
                          fontSize: 12, color: AppThemeColors.secondary(context, Colors.grey))),
                  const SizedBox(height: 8),
                  Text(
                    _textForStep(tip, step),
                    style: const TextStyle(
                      fontSize: 16,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.bottomRight,
                    child: Text(
                      switch (step) {
                        // 0 => 'タップしてポジ表現へ ▶️',
                        // 1 => 'タップしてエピソードへ ▶️',
                        // 2 => 'タップしてネガ表現に戻る 🔄',
                        0 => t.tipsTapToPositive,
                        1 => t.tipsTapToEpisode,
                        2 => t.tipsTapToNegative,
                        _ => ''
                      },
                      style: TextStyle(
                        fontSize: 12,
                        color: AppThemeColors.adaptive(context, Colors.teal.shade600, Colors.teal.shade200),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      floatingActionButton: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: ElevatedButton.icon(
          icon: const Icon(Icons.refresh),
          //label: const Text('次の3件を見る'),
          label: Text(t.tipsNext3),
          style: ElevatedButton.styleFrom(
            minimumSize: const Size.fromHeight(52),
            backgroundColor: AppThemeColors.adaptive(context, Colors.teal.shade400, Colors.teal.shade800),
            foregroundColor: Colors.white,
          ),
          onPressed: () => setState(_shuffleAndPick),
        ),
      ),
    );
  }
}
