import 'package:file_picker/file_picker.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../utils/notification_scheduler.dart';
import 'app_theme_controller.dart';
import 'managed_app_data.dart';
import 'notification_service.dart';
import 'purchase_service.dart';

/// These capabilities belong to the app composition, not to the data owner.
final class ManagedProductPlatform {
  const ManagedProductPlatform({
    required this.preferences,
    required this.theme,
    required this.purchases,
    required this.initializeNotifications,
    required this.consumeNotifications,
    required this.scheduleNotifications,
    required this.requestNotificationPermission,
    required this.pickDaily,
    required this.shareDaily,
    required this.shareAi,
    required this.openLink,
    this.appVersion,
  });

  factory ManagedProductPlatform.production() => ManagedProductPlatform(
    preferences: SharedPreferences.getInstance,
    appVersion: () async {
      final info = await PackageInfo.fromPlatform();
      return 'v${info.version} (${info.buildNumber})';
    },
    theme: AppThemeController.instance,
    purchases: ProductPurchases.normal(),
    initializeNotifications: NotificationService.initManaged,
    consumeNotifications: NotificationService.consumeManagedActions,
    scheduleNotifications: (locale, initial) async {
      await NotificationScheduler.rescheduleMorningEvening(appLocaleCode: locale);
      if (initial) {
        await NotificationService.clearAiCommentSchedules();
        await NotificationService.scheduleWeeklyOnMonday10(localeCode: locale);
        await NotificationService.scheduleMonthlyOnFirstDay10(localeCode: locale);
      }
    },
    requestNotificationPermission: NotificationService.requestPermissionFromUser,
    pickDaily: () async {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom, allowedExtensions: ['csv', 'bak'], withData: true,
      );
      if (picked == null) return null;
      final bytes = picked.files.single.bytes;
      if (bytes == null) throw const FormatException('Daily document could not be read');
      return bytes;
    },
    openLink: (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
    shareAi: (bytes) async {
      await Share.shareXFiles([
        XFile.fromData(Uint8List.fromList(bytes), mimeType: 'text/csv'),
      ], fileNameOverrides: ['ai_comments.csv']);
    },
    shareDaily: (bytes) async {
      await Share.shareXFiles([
        XFile.fromData(Uint8List.fromList(bytes), mimeType: 'text/csv'),
      ], fileNameOverrides: ['daily_records.csv']);
    },
  );

  final Future<SharedPreferences> Function() preferences;
  final Future<String> Function()? appVersion;
  final AppThemeController theme;
  final ProductPurchases purchases;
  final Future<void> Function(GlobalKey<NavigatorState>) initializeNotifications;
  final Future<void> Function(bool initial) consumeNotifications;
  final Future<void> Function(String locale, bool initial) scheduleNotifications;
  final Future<bool> Function() requestNotificationPermission;
  final Future<List<int>?> Function() pickDaily;
  final Future<void> Function(List<int>) shareDaily;
  final Future<void> Function(List<int>) shareAi;
  final Future<bool> Function(Uri) openLink;
}

final class ProductPurchases {
  const ProductPurchases({
    required this.hasPro, required this.isPro, required this.initialize,
    required this.products, required this.buy, required this.restore,
    required this.openManage,
  });

  factory ProductPurchases.normal() => ProductPurchases(
    hasPro: PurchaseService.I.hasPro,
    isPro: () => PurchaseService.I.isProEffective,
    initialize: PurchaseService.I.init,
    products: (ids) => InAppPurchase.instance.queryProductDetails(ids),
    buy: PurchaseService.I.buy,
    restore: PurchaseService.I.restoreWithUI,
    openManage: PurchaseService.I.openManage,
  );

  final ValueListenable<bool> hasPro;
  final bool Function() isPro;
  final Future<void> Function() initialize;
  final Future<ProductDetailsResponse> Function(Set<String>) products;
  final Future<void> Function(ProductDetails) buy;
  final Future<void> Function(BuildContext) restore;
  final Future<void> Function() openManage;

  static ProductPurchases? of(BuildContext context) =>
      ManagedProductScope.of(context)?.platform.purchases ??
      (ManagedAppScope.of(context) == null ? ProductPurchases.normal() : null);
}

class ManagedProductScope extends InheritedWidget {
  const ManagedProductScope({
    super.key, required this.platform, required super.child,
  });

  final ManagedProductPlatform platform;

  static ManagedProductScope? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ManagedProductScope>();

  static Future<SharedPreferences?> preferences(BuildContext context) async {
    final product = of(context);
    try {
      if (product != null) return await product.platform.preferences();
      if (ManagedAppScope.of(context) == null) {
        return await SharedPreferences.getInstance();
      }
    } on Exception {
      return null;
    } on StateError {
      return null;
    }
    return null;
  }

  @override
  bool updateShouldNotify(ManagedProductScope oldWidget) =>
      !identical(platform, oldWidget.platform);
}
