import 'package:intl/intl.dart';

import '../gen_l10n/app_localizations.dart';
import '../services/ai_history_store.dart';

String formatAiPeriodCoverage(AppLocalizations strings, AiPeriodCoverage coverage) {
  final format = DateFormat.yMMMd(strings.localeName);
  String date(String value) => format.format(DateTime.parse(value.replaceAll('/', '-')));
  return '${date(coverage.start)} – ${date(coverage.end)}\n'
      '${strings.aiPeriodRecordedDays(coverage.days)}';
}
