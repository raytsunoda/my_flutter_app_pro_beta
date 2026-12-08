import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer, RootIsolateToken;

import 'package:path/path.dart' as p;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_history_store.dart';
import 'data_file_boundary.dart';

class LegacyDataBoundary {
  static final _claims = <String, RawReceivePort>{};

  static String _claimName(String path) => 'managed legacy access:$path';

  static void claimCanonicalArea(String canonicalPath) {
    if (RootIsolateToken.instance == null) {
      throw StateError('Managed area must be claimed by the root isolate');
    }
    if (_claims.containsKey(canonicalPath)) return;
    final port = RawReceivePort((_) {})..keepIsolateAlive = false;
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _claimName(canonicalPath))) {
      port.close();
      throw StateError('Managed area is already claimed');
    }
    _claims[canonicalPath] = port;
  }

  static bool _managedOnDisk(Directory directory) {
    directory = DataFileBoundary(directory).checkDirectory(directory.path);
    if (IsolateNameServer.lookupPortByName(_claimName(directory.path)) != null) {
      return true;
    }
    return directory.listSync(followLinks: false).any((entry) {
      final name = p.basename(entry.path).toLowerCase();
      return const {
        AiHistoryStore.stateFile,
        AiHistoryStore.pendingFile,
        'ai_comment_log_input_evidence.json',
        'ai_comment_log_input_evidence_pending',
        DailyAiDeletionService.intentFile,
        DailyAiDeletionService.markerFile,
      }.contains(name) || name.startsWith('ai_history_recovery_');
    });
  }

  static Future<File> aiFile(Directory root, String relativeName) async {
    await requireLegacy(directory: root);
    return DataFileBoundary(root, beforeFileAccess: () {
        if (_managedOnDisk(root)) {
          throw const FileSystemException('Managed data requires its owner service');
        }
      }).file(relativeName);
  }

  static Future<bool> managed(Directory directory) async {
    try {
      if (_managedOnDisk(directory) || RootIsolateToken.instance == null) return true;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        if (prefs.containsKey(PreferencesAiHistoryMarkerStore.preferenceKey))
          return true;
      } on MissingPluginException {
        // This runtime has no preference store. Disk witnesses above still apply.
      }
      return _managedOnDisk(directory);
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
    final parts = p.split(file.path);
    final protected = parts.any(protectedName);
    if (protected ||
        (writes &&
            parts.last.toLowerCase().startsWith(
              DailyAiDeletionService.dailyFile.toLowerCase(),
            ))) {
      await requireLegacy(directory: root);
      await requireLegacy();
    }
    final checked = protected ? await aiFile(root, relativeName) : file;
    await checked.exists();
    return checked;
  }
}
