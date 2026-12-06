import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kDebugMode; // ガードに使用
import '../utils/csv_loader.dart';
import '../gen_l10n/app_localizations.dart';


class DeveloperToolsScreen extends StatelessWidget {
  const DeveloperToolsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    // 本番ビルドでは画面自体を無効化（メニューからも後述のガードで出さない想定）
    if (!kDebugMode) {
      return Scaffold(
        appBar: AppBar(title: const Text('🛠 開発者ツール')),
        body: const Center(child: Text('本番ビルドでは表示されません')),
      );
    }

    return Scaffold(

      appBar: AppBar(title: const Text('🛠 開発者ツール')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // CSV を .bak から復元
          ElevatedButton(
            onPressed: () async {
              final data = ManagedAppScope.of(context);
              if (data != null) {
                await chooseManagedDailyRestore(context, data);
                return;
              }
              final bool success =
              await CsvLoader.restoreCsvFromBackup('HappinessLevelDB1_v2.csv');
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    success
                        ? 'CSVデータをバックアップから復元しました'
                        : '復元に失敗しました（バックアップが無い可能性）',
                  ),
                ),
              );
            },
            child: const Text('📥 CSVデータを復元する（.bak から）'),
          ),

          const SizedBox(height: 16),
          Text(AppLocalizations.of(context).aiCommentRegenerationPaused),
        ],
      ),
    );
  }
}
