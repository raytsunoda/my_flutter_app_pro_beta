import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
//import '../utils/csv_loader.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import '../gen_l10n/app_localizations.dart';
import 'package:flutter/services.dart';
import '../ui/app_theme_colors.dart';

class FavoriteWordsScreen extends StatefulWidget {
  const FavoriteWordsScreen({super.key});

  @override
  State<FavoriteWordsScreen> createState() => _FavoriteWordsScreenState();
}

class _FavoriteWordsScreenState extends State<FavoriteWordsScreen> {
  bool _loading = true;
  bool _canModify = false;
  bool _readFailed = false;
  List<Map<String, String>> _items = [];

  @override
  void initState() {
    super.initState();
    // 画面表示後に読み込み開始（setStateの安全性が高い）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _load();
    });
  }

  Future<void> _load() async {
    if (!mounted) return;

    setState(() => _loading = true);

    try {
      final directory = ManagedAppScope.of(context)?.store.directory;
      final list = await CsvLoader.loadFavoriteWords(directory: directory);
      final canModify = await CsvLoader.canModifyFavoriteWords(
        directory: directory,
      );
      if (!mounted) return;
      setState(() {
        _items = list;
        _canModify = canModify;
        _readFailed = false;
      });
    } on Exception {
      if (!mounted) return;
      setState(() {
        _items = [];
        _canModify = false;
        _readFailed = true;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;

    return Scaffold(
      //appBar: AppBar(title: const Text('⭐ お気に入りのあなたの言葉')),
      appBar: AppBar(title: Text(t.favoriteWordsTitle)),

      body:
          _loading
              ? const Center(child: CircularProgressIndicator())
              : _items.isEmpty
              ? Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _readFailed
                          ? t.favoriteWordsReadUnavailable
                          : t.favoriteWordsEmptyIntro,
                      style: const TextStyle(fontSize: 16),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () async {
                        await _load();
                      },
                      //   child: const Text('再読み込み'),
                      child: Text(t.favoriteWordsReload),
                    ),
                  ],
                ),
              )
              : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (!_canModify)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Text(t.favoriteWordsChangesUnavailable),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Text(
                      // "長押しでコピーできます",
                      t.favoriteCopyHint,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppThemeColors.secondary(
                          context,
                          Colors.black54,
                        ),
                      ),
                    ),
                  ),

                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: _items.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, i) {
                        final item = _items[i];
                        final createdAt = (item['createdAt'] ?? '').trim();
                        final date = (item['date'] ?? '').trim();
                        final text = (item['text'] ?? '').trim();

                        return Dismissible(
                          key: ValueKey(
                            createdAt.isNotEmpty
                                ? createdAt
                                : 'row-$i-${item['date']}-${item['text']}',
                          ),
                          direction:
                              _canModify
                                  ? DismissDirection.endToStart
                                  : DismissDirection.none,
                          background: Container(
                            alignment: Alignment.centerRight,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            color: Colors.redAccent,
                            child: const Icon(
                              Icons.delete,
                              color: Colors.white,
                            ),
                          ),
                          confirmDismiss: (_) async {
                            try {
                              await CsvLoader.deleteFavoriteWord(
                                createdAt: createdAt,
                                directory:
                                    ManagedAppScope.of(
                                      context,
                                    )?.store.directory,
                              );
                              return mounted;
                            } on Exception {
                              if (mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      t.favoriteWordsChangesUnavailable,
                                    ),
                                  ),
                                );
                              }
                              return false;
                            }
                          },
                          onDismissed: (_) {
                            setState(() {
                              _items.removeWhere(
                                (e) => (e['createdAt'] ?? '') == createdAt,
                              );
                            });
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(t.favoriteWordsDeleted)),
                            );
                          },
                          child: Card(
                            margin: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 8,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                            elevation: 0,
                            color: AppThemeColors.adaptive(
                              context,
                              const Color(0xFFF7F4FB),
                              const Color(0xFF2B2535),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Padding(
                                        padding: EdgeInsets.only(
                                          right: 8,
                                          top: 2,
                                        ),
                                        child: Icon(
                                          Icons.star_rounded,
                                          size: 18,
                                          color: Color(0xFFF2C94C),
                                        ),
                                      ),

                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              date,
                                              style: TextStyle(
                                                fontSize: 14,
                                                color: AppThemeColors.secondary(
                                                  context,
                                                  Colors.black54,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(height: 8),
                                            GestureDetector(
                                              onLongPress: () async {
                                                await Clipboard.setData(
                                                  ClipboardData(text: text),
                                                );

                                                if (!mounted) return;

                                                ScaffoldMessenger.of(
                                                  context,
                                                ).showSnackBar(
                                                  SnackBar(
                                                    //content: Text("お気に入りの言葉をコピーしました"),
                                                    content: Text(
                                                      t.favoriteCopied,
                                                    ),
                                                    duration: const Duration(
                                                      seconds: 2,
                                                    ),
                                                  ),
                                                );
                                              },
                                              child: Text(
                                                '"$text"',
                                                style: const TextStyle(
                                                  fontSize: 15,
                                                  height: 1.5,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
    );
  }
}
