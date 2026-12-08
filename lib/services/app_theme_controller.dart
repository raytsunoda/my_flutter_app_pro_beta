import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stores only the appearance preference; existing app preferences are untouched.
class AppThemeController extends ChangeNotifier {
  AppThemeController({Future<SharedPreferences> Function()? preferences})
    : _preferences = preferences ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _preferences;
  static final AppThemeController instance = AppThemeController();
  static const preferenceKey = 'proai_dark_mode_enabled_v1';

  ThemeMode _mode = ThemeMode.light;
  bool _saving = false;

  ThemeMode get mode => _mode;
  bool get isDark => _mode == ThemeMode.dark;
  bool get isSaving => _saving;

  Future<void> load() async {
    try {
      final prefs = await _preferences();
      _mode = prefs.getBool(preferenceKey) == true
          ? ThemeMode.dark
          : ThemeMode.light;
    } catch (error) {
      // Appearance storage must never prevent the app from starting.
      _mode = ThemeMode.light;
      debugPrint('[theme] preference read failed: $error');
    }
    notifyListeners();
  }

  /// Ignore overlapping taps and keep the previous mode if saving fails.
  Future<bool> toggle() async {
    if (_saving) return false;
    _saving = true;
    notifyListeners();
    try {
      final nextIsDark = !isDark;
      final prefs = await _preferences();
      final saved = await prefs.setBool(preferenceKey, nextIsDark);
      if (!saved) return false;
      _mode = nextIsDark ? ThemeMode.dark : ThemeMode.light;
      return true;
    } catch (error) {
      debugPrint('[theme] preference save failed: $error');
      return false;
    } finally {
      _saving = false;
      notifyListeners();
    }
  }
}
