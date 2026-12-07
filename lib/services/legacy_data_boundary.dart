import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_history_store.dart';
import 'data_file_boundary.dart';

class LegacyDataBoundary {
  static final _claimedAreas = <String>{};

  static void claimCanonicalArea(String canonicalPath) {
    _claimedAreas.add(canonicalPath);
  }

  static Future<bool> managed(Directory directory) async {
    try {
      directory = DataFileBoundary(directory).checkDirectory(directory.path);
      if (_claimedAreas.contains(directory.path)) return true;
      for (final name in [
        AiHistoryStore.stateFile,
        AiHistoryStore.pendingFile,
        'ai_comment_log_input_evidence.json',
        'ai_comment_log_input_evidence_pending',
        DailyAiDeletionService.intentFile,
        DailyAiDeletionService.markerFile,
      ]) {
        if (await FileSystemEntity.type(
              p.join(directory.path, name),
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound)
          return true;
      }
      // Managed recovery bundles remain evidence if metadata is damaged.
      if (await directory
          .list(followLinks: false)
          .any(
            (entry) =>
                p.basename(entry.path).startsWith('ai_history_recovery_'),
          ))
        return true;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        if (prefs.containsKey(PreferencesAiHistoryMarkerStore.preferenceKey))
          return true;
      } on MissingPluginException {
        // This runtime has no preference store. Disk witnesses above still apply.
      }
      return false;
    } on Exception {
      return true;
    }
  }

  static Future<void> requireLegacy({Directory? directory}) async {
    if (await managed(directory ?? await getApplicationDocumentsDirectory())) {
      throw const FileSystemException(
        'Managed data requires its owner service',
      );
    }
  }

  static bool protectedName(String name) {
    final lower = name.toLowerCase();
    return lower == 'ai_history' ||
        const {
          'history_daily.json',
          'history_weekly.json',
          'history_monthly.json',
          'daily.json',
          'weekly.json',
          'monthly.json',
        }.contains(lower) ||
        lower.startsWith('ai_comment_log') ||
        lower.startsWith('ai_comments_') ||
        lower.startsWith('ai_comment_history_') ||
        lower.startsWith('ai_history_recovery_') ||
        lower.startsWith('daily_ai_delete_') ||
        lower.startsWith('.ai-history') ||
        lower.startsWith('.daily-delete') ||
        lower.startsWith('.daily-damaged-') ||
        lower.startsWith('.daily-before-restore-');
  }

  static Future<File> checkedFile(
    Directory root,
    String relativeName, {
    bool writes = false,
  }) async {
    final file = DataFileBoundary(root).file(relativeName);
    await file.exists();
    final parts = p.split(file.path);
    if (parts.any(protectedName) ||
        (writes &&
            parts.last.toLowerCase().startsWith(
              DailyAiDeletionService.dailyFile.toLowerCase(),
            ))) {
      await requireLegacy(directory: root);
      await requireLegacy();
    }
    return file;
  }
}
