import '../models/reflection_record.dart';

class ReflectionSearchService {
  const ReflectionSearchService();

  List<String> tokenize(String query) {
    return query
        .trim()
        .toLowerCase()
        .split(RegExp(r'[\s\u3000]+'))
        .where((word) => word.isNotEmpty)
        .toSet()
        .toList(growable: false);
  }

  List<ReflectionRecord> search({
    required Iterable<ReflectionRecord> records,
    required String query,
    ReflectionSearchMode mode = ReflectionSearchMode.and,
    Set<ReflectionSource>? sources,
    DateTime? from,
    DateTime? to,
  }) {
    final keywords = tokenize(query);

    if (keywords.isEmpty) {
      return <ReflectionRecord>[];
    }

    DateTime dayOnly(DateTime date) =>
        DateTime(date.year, date.month, date.day);

    final start = from == null ? null : dayOnly(from);
    final end = to == null ? null : dayOnly(to);

    final results = <ReflectionRecord>[];
    final seen = <(DateTime, ReflectionSource, String)>{};

    for (final record in records) {
      if (sources != null && !sources.contains(record.source)) {
        continue;
      }

      final date = dayOnly(record.date);

      if (start != null && date.isBefore(start)) {
        continue;
      }

      if (end != null && date.isAfter(end)) {
        continue;
      }

      final text = record.text.trim();

      if (text.isEmpty) {
        continue;
      }

      final normalized = text.toLowerCase();

      final matches =
          mode == ReflectionSearchMode.and
              ? keywords.every(normalized.contains)
              : keywords.any(normalized.contains);

      if (!matches) {
        continue;
      }

      final key = (date, record.source, text);

      if (seen.add(key)) {
        results.add(record);
      }
    }

    results.sort((a, b) {
      final byDate = dayOnly(b.date).compareTo(dayOnly(a.date));

      if (byDate != 0) {
        return byDate;
      }

      final bySource = a.source.index.compareTo(b.source.index);

      if (bySource != 0) {
        return bySource;
      }

      return a.id.compareTo(b.id);
    });

    return results;
  }
}
