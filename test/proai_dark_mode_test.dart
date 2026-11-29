import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:my_flutter_app_pro/services/app_theme_controller.dart';
import 'package:my_flutter_app_pro/widgets/theme_toggle_button.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({
        'morning_hour': 8,
        'dismiss_pro_banner': true,
      }));

  test('first launch stays light; dark selection survives a new controller', () async {
    final first = AppThemeController();
    final restarted = AppThemeController();
    addTearDown(first.dispose);
    addTearDown(restarted.dispose);
    await first.load();
    expect(first.mode, ThemeMode.light);
    expect(await first.toggle(), isTrue);
    await restarted.load();
    expect(restarted.mode, ThemeMode.dark);
    expect(await restarted.toggle(), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(AppThemeController.preferenceKey), isFalse);
    expect(prefs.getInt('morning_hour'), 8);
    expect(prefs.getBool('dismiss_pro_banner'), isTrue);
  });

  test('overlapping taps do not race two preference writes', () async {
    final controller = AppThemeController();
    addTearDown(controller.dispose);
    await controller.load();
    final results = await Future.wait([controller.toggle(), controller.toggle()]);
    expect(results, [true, false]);
    expect(controller.mode, ThemeMode.dark);
    expect(controller.isSaving, isFalse);
  });

  test('invalid stored preference falls back to light without preventing startup', () async {
    SharedPreferences.setMockInitialValues({AppThemeController.preferenceKey: 'invalid'});
    final controller = AppThemeController();
    addTearDown(controller.dispose);
    await controller.load();
    expect(controller.mode, ThemeMode.light);
  });

  testWidgets('switching preserves the navigator and an open input field', (tester) async {
    final controller = AppThemeController();
    final navigatorKey = GlobalKey<NavigatorState>();
    final textController = TextEditingController();
    await controller.load();

    await tester.pumpWidget(ListenableBuilder(
      listenable: controller,
      builder: (context, child) => MaterialApp(
        navigatorKey: navigatorKey,
        theme: ThemeData(useMaterial3: true),
        darkTheme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
        themeMode: controller.mode,
        home: Scaffold(appBar: AppBar(actions: [ThemeToggleButton(controller: controller)])),
      ),
    ));
    expect(find.byTooltip('Switch to dark mode'), findsOneWidget);
    await tester.tap(find.byType(ThemeToggleButton));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Switch to light mode'), findsOneWidget);

    navigatorKey.currentState!.push(MaterialPageRoute<void>(
      builder: (context) => Scaffold(body: TextField(controller: textController)),
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'unsaved memo');
    final navigatorBefore = navigatorKey.currentState;
    expect(await controller.toggle(), isTrue);
    await tester.pumpAndSettle();
    expect(navigatorKey.currentState, same(navigatorBefore));
    expect(navigatorKey.currentState!.canPop(), isTrue);
    expect(find.text('unsaved memo'), findsOneWidget);
    expect(Theme.of(tester.element(find.byType(TextField))).brightness, Brightness.light);
    await tester.pumpWidget(const SizedBox.shrink());
    textController.dispose();
    controller.dispose();
  });
}
