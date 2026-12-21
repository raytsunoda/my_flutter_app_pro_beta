import '../services/ai_history_store.dart' show AiPeriodCoverage;

enum ReflectionSource {
  gratitude,
  memo,
  aiDaily,
  aiWeekly,
  aiMonthly,
  favoriteWord,
}

class ReflectionRecord {
  final String id;
  final DateTime date;
  final ReflectionSource source;
  final String text;
  final int? gratitudeNumber;
  final double? happinessScore;
  final AiPeriodCoverage? aiPeriodCoverage;

  /// Index into the daily rows of the same repository snapshot.
  final int? dailyRowIndex;

  const ReflectionRecord({
    required this.id,
    required this.date,
    required this.source,
    required this.text,
    this.gratitudeNumber,
    this.happinessScore,
    this.aiPeriodCoverage,
    this.dailyRowIndex,
  });
}

enum ReflectionSearchMode { and, or }
