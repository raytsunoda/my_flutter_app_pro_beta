import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Directory reflectionTestDirectory() {
  final directory = Directory.systemTemp.createTempSync('reflection_widget_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory;
}

List<String> mockDocumentsDirectory(WidgetTester tester, Directory directory) {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = tester.binding.defaultBinaryMessenger;
  final calls = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call.method);
    expect(call.method, 'getApplicationDocumentsDirectory');
    return directory.path;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return calls;
}

Future<void> pumpUntilVisible(WidgetTester tester, Finder finder) async {
  // Real asynchronous file I/O must complete outside the widget test's clock.
  await tester.runAsync(() async {
    final deadline = Stopwatch()..start();
    while (finder.evaluate().isEmpty &&
        deadline.elapsed < const Duration(seconds: 5)) {
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  });
  expect(finder, findsOneWidget);
}
