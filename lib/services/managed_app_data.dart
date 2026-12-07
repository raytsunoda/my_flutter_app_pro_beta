import 'ai_consent.dart';
import 'ai_local_address.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

import '../gen_l10n/app_localizations.dart';
import 'package:path/path.dart' as p;

import '../utils/csv_loader.dart';
import 'ai_history_generation_service.dart';
import 'ai_history_store.dart';
import 'reflection_repository.dart';
import 'legacy_import_service.dart';
import 'legacy_data_boundary.dart';
import 'data_file_boundary.dart';

/// This stage can only compose an explicitly injected temporary data area.
final class ManagedAppData {
  ManagedAppData._(
    this.store,
    this.markers,
    this.generate,
    this.now,
    this.isPro,
    this.pickCsv,
    this.shareCsv,
    this.consent,
    AiLocalAddressSource? localAddress,
  ) {
    writer = AiHistoryWriter(store, markers);
    daily = DailyAiDeletionService(writer);
    reader = ManagedAiHistoryReader(store, markers);
    generation = AiHistoryGenerationService(writer, generate, consent: consent, localAddress: localAddress);
  }

  static Future<ManagedAppData> forTesting({
    required Directory directory,
    bool enforceGenerationPolicy = true,
    bool verifiedFreshInstallation = false,
    AiConsentService? consent,
    AiLocalAddressSource? localAddress,
    required AiHistoryMarkerStore markers,
    required AiHistoryGenerate generate,
    required DateTime Function() now,
    required bool Function() isPro,
    required Future<List<int>?> Function() pickCsv,
    required Future<void> Function(List<int>) shareCsv,
  }) async {
    if (!kDebugMode) {
      throw UnsupportedError('Synthetic managed data requires a debug build');
    }
    if (consent != null && !consent.usesIsolatedStore) {
      throw ArgumentError('An isolated consent owner is required');
    }
    final root = await Directory.systemTemp.resolveSymbolicLinks();
    final target =
        DataFileBoundary(directory).checkDirectory(directory.path).path;
    if (!p.isWithin(root, target)) {
      throw ArgumentError('An isolated temporary directory is required');
    }
    // Do not accept linked content that could lead the injected runtime out of
    // this area, including links planted in a pre-existing recovery bundle.
    if (await Directory(
      target,
    ).list(recursive: true, followLinks: false).any((entry) => entry is Link)) {
      throw ArgumentError('Linked entries are not allowed in the test area');
    }
    LegacyDataBoundary.claimCanonicalArea(target);
    return ManagedAppData._(
      AiHistoryStore(Directory(target),
        generationClock: enforceGenerationPolicy ? now : null,
        verifiedFreshInstallation: verifiedFreshInstallation,
      ),
      markers,
      generate,
      now,
      isPro,
      pickCsv,
      shareCsv,
      consent,
      localAddress,
    );
  }

  final AiConsentService? consent;
  final AiHistoryStore store;
  final AiHistoryMarkerStore markers;
  final AiHistoryGenerate generate;
  final DateTime Function() now;
  final bool Function() isPro;
  final Future<List<int>?> Function() pickCsv;
  final Future<void> Function(List<int>) shareCsv;

  final drafts = <String, String>{};

  late final AiHistoryWriter writer;
  late final DailyAiDeletionService daily;
  late final ManagedAiHistoryReader reader;
  late final AiHistoryGenerationService generation;
  Future<bool>? _startup;

  late final ReflectionRepository reflection = ReflectionRepository(
    documentsDirectory: store.directory,
    aiHistoryReader: reader,
  );

  Future<bool> start() => _startup ??= _start();

  Future<bool> _start() async {
    try {
      if (!await writer.bindWriteOwner()) return false;
      // Resolve daily-side evidence first; the generation service owns the
      // single AI journal recovery and initialization pass.
      final deletion = await daily.reconcileAfterRestart(recoverAi: false);
      if (deletion.daily == DailyDeletionStatus.unknown) return false;
      final status = await generation.start();
      if (status != AiHistoryCommitStatus.committed) return false;
      if ((await daily.listRestorePoints()).isEmpty) {
        await daily.saveDaily(
          (_) => encodeDaily([CsvLoader.header]),
          createIfMissing: true,
          missingOnly: true,
        );
      }
      final verified = await daily.inspectPendingDeletion();
      return verified.daily != DailyDeletionStatus.unknown &&
          verified.ai != LinkedAiDeletionStatus.unknown;
    } on Exception {
      return false;
    } on StateError {
      return false;
    }
  }

  Future<AiHistoryGenerationResult?> withGeneration(
    Future<AiHistoryGenerationResult> Function(AiHistoryGenerationService)
    action, {
    bool Function()? canStart,
  }) => generation.withRequest(() async {
    if (!isPro() || !await start() || canStart?.call() == false) return null;
    return action(generation);
  });

  Future<AiGenerationEligibility> generationEligibility(String day, String type) =>
      writer.generationEligibility(day, type);

  Future<({List<DateTime> dates, bool held, bool unavailable})> planBackfill(String type) async {
    final rows = await loadDaily();
    final dates = <DateTime>[];
    var held = false;
    var unavailable = false;
    for (final day in aiHistoryBackfillDates(rows, type)) {
      final key = '${day.year.toString().padLeft(4, '0')}/${day.month.toString().padLeft(2, '0')}/${day.day.toString().padLeft(2, '0')}';
      final result = await writer.generationEligibility(key, type);
      held |= result == AiGenerationEligibility.held;
      unavailable |= result == AiGenerationEligibility.unavailable;
      if (result == AiGenerationEligibility.allowed) dates.add(day);
    }
    return (dates: dates, held: held, unavailable: unavailable);
  }

  Future<int> backfill(
    String type,
    Iterable<DateTime> dates, {
    bool Function()? canStart,
    void Function(AiHistoryGenerationResult)? onResult,
  }) => generation.withRequest(() async =>
      isPro() && await start() && canStart?.call() != false
          ? generation.backfill(type, dates, onResult: onResult)
          : 0);

  Future<DailyWriteResult> importDaily(List<int> bytes) {
    final rows = decodeDaily(bytes);
    if (rows.isEmpty ||
        !rows.first.any(
          (col) => col.trim() == '日付' || col.trim().toLowerCase() == 'date',
        )) {
      throw const FormatException('Unrecognized daily import');
    }
    if (rows.first.any((col) => col.trim().toLowerCase() == 'comment')) {
      throw const FormatException('AI exports are not daily records');
    }
    final imported = CsvLoader.toMapList(rows);
    return daily.saveDaily(
      (current) => encodeDaily(
        CsvLoader.mergeDailyImport(
          current.isEmpty ? [CsvLoader.header] : decodeDaily(current),
          imported,
        ),
        preserving: current,
      ),
      createIfMissing: true,
    );
  }

  Future<ImportSummary> importLegacyDaily(
    List<int> bytes, {
    required bool overwrite,
  }) {
    final rows = decodeDaily(bytes);
    if (rows.isEmpty ||
        rows.first.any((cell) => cell.trim().toLowerCase() == 'comment')) {
      throw const FormatException('Not a daily record');
    }
    return LegacyImportService.importFromBytes(
      Uint8List.fromList(bytes),
      overwrite: overwrite,
      managedDaily: daily,
    );
  }

  Future<List<List<String>>> loadDaily() async {
    final version = await daily.readDailyVersion();
    return version == null ? [] : decodeDaily(version.bytes);
  }

  static List<List<String>> decodeDaily(List<int> bytes) {
    final original = utf8.decode(bytes);
    // Normalize only record separators. Preserve line endings inside fields.
    final text = StringBuffer();
    var quoted = false;
    for (var i = 0; i < original.length; i++) {
      final char = original[i];
      if (char == '"') quoted = !quoted;
      if (!quoted &&
          char == '\r' &&
          i + 1 < original.length &&
          original[i + 1] == '\n')
        continue;
      text.write(char);
    }
    return const CsvToListConverter(
          eol: '\n',
          shouldParseNumbers: false,
          allowInvalid: false,
        )
        .convert(text.toString())
        .map((r) => r.map((c) => c.toString()).toList())
        .toList();
  }

  static List<int> encodeDaily(
    List<List<dynamic>> rows, {
    List<int>? preserving,
  }) {
    final source = preserving ?? const [];
    final hasBom =
        source.length >= 3 &&
        source[0] == 0xef &&
        source[1] == 0xbb &&
        source[2] == 0xbf;
    final firstLine = utf8.decode(source).split('\n').first;
    final eol = firstLine.endsWith('\r') ? '\r\n' : '\n';
    return utf8.encode(
      '${hasBom ? '\uFEFF' : ''}${ListToCsvConverter(eol: eol).convert(rows)}',
    );
  }
}

/// Selects the same calendar periods as the legacy history screen.
Iterable<DateTime> aiHistoryBackfillDates(
  List<List<String>> matrix,
  String type,
) sync* {
  final dates =
      matrix
          .skip(1)
          .where((row) => row.isNotEmpty)
          .map((row) => normalizeAiHistoryKey(row.first, 'daily'))
          .whereType<AiHistoryKey>()
          .map((key) => DateTime.parse(key.date.replaceAll('/', '-')))
          .toSet()
          .toList()
        ..sort();
  if (dates.isEmpty) return;
  switch (type) {
    case 'daily':
      yield* dates;
    case 'weekly':
      DateTime lastSunday(DateTime date) => DateTime(
        date.year,
        date.month,
        date.day - (date.weekday % 7 == 0 ? 7 : date.weekday % 7),
      );
      final first = dates.first;
      final end = lastSunday(dates.last);
      for (
        var day = lastSunday(DateTime(first.year, first.month, first.day + 6));
        !day.isAfter(end);
        day = DateTime(day.year, day.month, day.day + 7)
      ) {
        yield day;
      }
    case 'monthly':
      final first = dates.first;
      final last = dates.last;
      final end = DateTime(last.year, last.month + 1, 0);
      for (
        var day = DateTime(first.year, first.month + 1, 0);
        !day.isAfter(end);
        day = DateTime(day.year, day.month + 2, 0)
      ) {
        yield day;
      }
  }
}

class ManagedAppScope extends InheritedWidget {
  const ManagedAppScope({super.key, required this.data, required super.child});
  final ManagedAppData data;

  static ManagedAppData? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ManagedAppScope>()?.data;

  /// Resolve before mounting a screen that can perform I/O. A mismatch
  /// never exposes a legacy dependency to the screen.
  static ({ManagedAppData? scope, T? value, bool blocked}) resolve<T>(
    BuildContext context,
    T? supplied,
    T? Function(ManagedAppData) scoped, {
    bool Function(ManagedAppData, T)? accepts,
    bool listen = true,
  }) {
    final scope =
        listen
            ? context
                .dependOnInheritedWidgetOfExactType<ManagedAppScope>()
                ?.data
            : of(context);
    if (scope == null) return (scope: null, value: supplied, blocked: false);
    final value = scoped(scope);
    final blocked =
        value == null ||
        (supplied != null &&
            !(accepts?.call(scope, supplied) ?? identical(supplied, value)));
    return (scope: scope, value: blocked ? null : value, blocked: blocked);
  }

  static bool stillCurrent(BuildContext context, ManagedAppData? scope) =>
      context.mounted && identical(of(context), scope);

  static Widget unavailable(BuildContext context) => Scaffold(
    body: Center(
      child: Text(AppLocalizations.of(context).managedDependencyUnavailable),
    ),
  );

  @override
  bool updateShouldNotify(ManagedAppScope oldWidget) =>
      !identical(data, oldWidget.data);
}

/// A restore point is shown to the user before it is submitted to the owner.
Future<DailyRestoreStatus?> chooseManagedDailyRestore(
  BuildContext context,
  ManagedAppData data,
) async {
  final points = await data.daily.listRestorePoints();
  if (!context.mounted) return null;
  final ja = Localizations.localeOf(context).languageCode == 'ja';
  final selected = await showDialog<DailyRestorePoint>(
    context: context,
    builder:
        (context) => SimpleDialog(
          title: Text(ja ? '復元する記録を選択' : 'Choose a restore point'),
          children:
              points.isEmpty
                  ? [
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        ja ? '正常なバックアップはありません' : 'No valid restore point.',
                      ),
                    ),
                  ]
                  : [
                    for (final point in points)
                      ListTile(
                        title: Text(point.modified.toLocal().toString()),
                        subtitle: Text(managedRestoreSummary(point, ja)),
                        onTap: () => Navigator.pop(context, point),
                      ),
                  ],
        ),
  );
  if (selected == null || !context.mounted) return null;
  final request = await data.daily.prepareDailyRestore(selected);
  if (!context.mounted) return null;
  if (request == null) {
    _showDailyRestoreStatus(context, DailyRestoreStatus.reconfirm, ja);
    return DailyRestoreStatus.reconfirm;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder:
        (context) => AlertDialog(
          title: Text(ja ? 'この復元点を適用しますか？' : 'Apply this restore point?'),
          content: Text(
            '${selected.modified.toLocal()}\n${managedRestoreSummary(selected, ja)}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(ja ? 'キャンセル' : 'Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(ja ? '復元' : 'Restore'),
            ),
          ],
        ),
  );
  if (confirmed != true) return null;
  final result = await data.daily.restoreDaily(request);
  if (context.mounted) _showDailyRestoreStatus(context, result, ja);
  return result;
}

void _showDailyRestoreStatus(
  BuildContext context,
  DailyRestoreStatus status,
  bool ja,
) {
  final text = switch (status) {
    DailyRestoreStatus.reconfirm =>
      ja
          ? '記録または復元元が変わりました。選び直して確認してください。'
          : 'The records or restore point changed. Select it again and confirm.',
    DailyRestoreStatus.unavailable =>
      ja
          ? '記録の状態を確認できないため、復元を保留しました。'
          : 'Restore is on hold because the record state could not be verified.',
    DailyRestoreStatus.preservationFailed =>
      ja
          ? '現在の記録を保全できなかったため、復元しませんでした。'
          : 'Restore stopped because the current records could not be preserved.',
    DailyRestoreStatus.replacementFailed =>
      ja
          ? '復元に失敗しました。現在の記録は保持されています。'
          : 'Restore failed. The current records were preserved.',
    DailyRestoreStatus.replacementUnknown =>
      ja
          ? '復元結果を確認できません。再試行する前に記録を確認してください。'
          : 'The restore result could not be verified. Check the records before retrying.',
    DailyRestoreStatus.committed => ja ? '記録を復元しました。' : 'Records restored.',
    DailyRestoreStatus.committedBackupPending =>
      ja
          ? '記録を復元しました。バックアップの更新は完了していません。'
          : 'Records restored. The backup update did not complete.',
  };
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

String managedRestoreSummary(DailyRestorePoint point, bool ja) {
  final rows = ManagedAppData.decodeDaily(point.bytes).skip(1).toList();
  if (rows.isEmpty) return ja ? '記録なし' : 'No entries';
  final dates = rows.map((row) => row.first).toList()..sort();
  return ja
      ? '${rows.length}件　${dates.first} ～ ${dates.last}'
      : '${rows.length} entries · ${dates.first} – ${dates.last}';
}
