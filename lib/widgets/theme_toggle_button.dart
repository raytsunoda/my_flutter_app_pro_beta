import '../services/managed_product_platform.dart';
import '../services/managed_app_data.dart';
import 'package:flutter/material.dart';
import '../services/app_theme_controller.dart';

class ThemeToggleButton extends StatelessWidget {
  const ThemeToggleButton({super.key, this.controller});

  final AppThemeController? controller;

  @override
  Widget build(BuildContext context) {
    final product = ManagedProductScope.of(context);
    if (ManagedAppScope.of(context) != null && product == null) return const SizedBox.shrink();
    final themeController = product?.platform.theme ?? controller ?? AppThemeController.instance;
    final isJa = Localizations.localeOf(context).languageCode == 'ja';
    return ListenableBuilder(
      listenable: themeController,
      builder:
          (context, child) => IconButton(
            tooltip:
                themeController.isDark
                    ? (isJa ? 'ライトモードに切り替える' : 'Switch to light mode')
                    : (isJa ? 'ダークモードに切り替える' : 'Switch to dark mode'),
            icon: Icon(
              themeController.isDark
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
            ),
            onPressed:
                themeController.isSaving
                    ? null
                    : () async {
                      if (!context.mounted ||
                          !identical(product, ManagedProductScope.of(context)) ||
                          (product == null && ManagedAppScope.of(context) != null)) {
                        return;
                      }
                      final saved = await themeController.toggle();
                      if (!saved && context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              isJa
                                  ? '表示設定を保存できませんでした。もう一度お試しください。'
                                  : 'Could not save the appearance. Please try again.',
                            ),
                          ),
                        );
                      }
                    },
          ),
    );
  }
}
