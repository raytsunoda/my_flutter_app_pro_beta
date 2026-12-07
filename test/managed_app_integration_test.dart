import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'support/ai_consent_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import "package:my_flutter_app_pro/l10n/strings.dart";
import 'package:my_flutter_app_pro/main.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_bulk_delete_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/screens/tips_screen.dart';
import 'package:my_flutter_app_pro/screens/favorite_words_screen.dart';
import 'package:my_flutter_app_pro/screens/settings_screen.dart';
import 'package:my_flutter_app_pro/screens/manual_input_view.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/services/ai_comment_service.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/services/notification_service.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/reflection_test_support.dart';

class _Marker implements AiHistoryMarkerStore {
  AiHistoryMarker? value;
  bool failNextWrite = false;
  @override
  Future<AiHistoryMarker?> read() async => value;
  @override
  Future<void> write(AiHistoryMarker marker) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw const FileSystemException('synthetic marker write failure');
    }
    value = marker;
  }
}

class _Fixture {
  final directory = reflectionTestDirectory();
  final marker = _Marker();
  final calls = <AiHistoryKey>[];
  late ManagedAppData data;
  File file(String name) => File('${directory.path}/$name');

  Future<void> compose({AiHistoryGenerate? generate, bool confirmed = true}) async {
    final consent = confirmed
        ? await testAiConsent()
        : AiConsentService.forTesting(TestAiConsentStore());
    if (!confirmed) await consent.grant();
    data = await ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
      consent: consent,
      directory: directory,
      markers: marker,
      isPro: () => true,
      now: () => DateTime(2024, 4, 8),
      pickCsv: () async => null,
      shareCsv: (_) async {},
      generate: (key) async {
        calls.add(key);
        return generate == null
            ? const AiHistoryDraft('synthetic generated')
            : generate(key);
      },
    );
  }
}

List<int> _input(String day, [String memo = 'synthetic']) =>
    ManagedAppData.encodeDaily([
      CsvLoader.header,
      [day, ...List.filled(16, '1'), memo],
    ]);

final class _Native extends IOOverrides {}

class _JournalFailure implements File {
  _JournalFailure(this.target, {this.filename = AiHistoryStore.pendingFile});
  final String filename;
  final File target;
  @override
  String get path => target.path;
  @override
  Uri get uri => target.uri;
  @override
  Future<DateTime> lastModified() => target.lastModified();
  @override
  Future<bool> exists() => target.exists();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) =>
      target.create(recursive: recursive, exclusive: exclusive);
  @override
  Future<Uint8List> readAsBytes() => target.readAsBytes();
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => target.writeAsBytes(bytes, mode: mode, flush: flush);
  @override
  Future<File> rename(String newPath) {
    if (newPath.endsWith('/$filename') ||
        (filename.endsWith('-') && newPath.contains('/$filename'))) {
      throw const FileSystemException('synthetic before journal publication');
    }
    return target.rename(newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      target.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('E-5c returning to the partner discards previously displayed daily, weekly and monthly text', (
    tester,
  ) async {
    final f = _Fixture();
    final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
    const daily = 'E5c synthetic partner daily';
    const weekly = 'E5c synthetic partner weekly';
    const monthly = 'E5c synthetic partner monthly';
    f.file(AiHistoryStore.mainFile).writeAsStringSync(
      'date,type,comment\n'
      '2024/04/08,daily,$daily\n'
      '2024/04/07,weekly,$weekly\n'
      '2024/03/31,monthly,$monthly\n',
    );
    await tester.binding.setSurfaceSize(const Size(900, 1800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final navigator = GlobalKey<NavigatorState>();
    late AiConsentSnapshot consent;
    late List<int> dailyBytes;
    await tester.runAsync(() async {
      await f.compose(confirmed: false);
      consent = f.data.consent!.snapshot;
      expect(await f.data.start(), isTrue);
      await f.data.importDaily(_input('2024/04/08', 'E5c preserved memo'));
      dailyBytes = f.file(DailyAiDeletionService.dailyFile).readAsBytesSync();
      await tester.pumpWidget(ManagedAppScope(
        data: f.data,
        child: MaterialApp(
          navigatorKey: navigator,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const AIPartnerScreen(),
        ),
      ));
    });
    await pumpUntilVisible(tester, find.text(daily));
    await pumpUntilVisible(tester, find.textContaining(weekly));
    final monthlyPreview = find.text('Monthly reflection');
    await tester.ensureVisible(monthlyPreview);
    await tester.runAsync(() => tester.tap(monthlyPreview));
    await pumpUntilVisible(tester, find.textContaining(monthly));
    await tester.runAsync(() async {
      navigator.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const AiCommentBulkDeleteScreen(),
      ));
      await tester.pump();
    });
    final dailyOption = find.byKey(const ValueKey('daily'));
    await pumpUntilVisible(tester, dailyOption);
    await tester.pumpAndSettle();
    for (final type in ['daily', 'weekly', 'monthly']) {
      await tester.tap(find.byKey(ValueKey(type)));
      await tester.pump();
    }
    await tester.runAsync(() => tester.tap(find.widgetWithText(OutlinedButton, 'Delete')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Continue to Delete')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.widgetWithText(TextButton, 'Delete')));
    await pumpUntilVisible(tester, find.text('3 AI comments deleted.'));
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await pumpUntilVisible(tester, find.textContaining('E5c preserved memo'));
    for (final body in [daily, weekly, monthly]) {
      expect(find.textContaining(body), findsNothing);
    }
    final t = AppLocalizations.of(tester.element(find.byType(AIPartnerScreen)));
    for (final generate in [t.aiGenerateDaily, t.aiGenerateWeekly, t.aiGenerateMonthly]) {
      expect(find.text(generate), findsNothing);
    }
    expect(find.text('Regenerate AI comments'), findsNothing);
    expect(f.data.consent!.snapshot, consent);
    expect(f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(), dailyBytes);
    await tester.runAsync(() async {
      final owner = f.data.consent!;
      await owner.withdraw();
      await owner.grant();
      await owner.confirmUse(confirmed: true);
      expect(owner.issueToken(), isNotNull);
      await AiConsentRequest.capture(owner).run(() async {
        final service = f.data.generation;
        for (final result in [
          await service.ensureDaily(DateTime(2024, 4, 8)),
          await service.ensureWeekly(DateTime(2024, 4, 7)),
          await service.ensureMonthly(DateTime(2024, 3, 31)),
        ]) {
          expect(result.isSaved, isFalse);
          expect(result.comment, isNull);
        }
      });
      final view = await f.data.reader.read();
      expect(view.classifyKey('2024/04/08', 'daily'), AiHistoryKeyStatus.deleted);
      expect(view.classifyKey('2024/04/07', 'weekly'), AiHistoryKeyStatus.deleted);
      expect(view.classifyKey('2024/03/31', 'monthly'), AiHistoryKeyStatus.deleted);
    });
    expect(f.calls, isEmpty);
    expect(documents, isEmpty);
  });

  for (final (action, lang, types) in [
    ('single', 'en', ['daily']),
    ('single', 'en', ['weekly']),
    ('single', 'ja', ['monthly']),
    ('multi', 'en', ['daily', 'monthly']),
    ('all', 'ja', ['daily', 'weekly', 'monthly']),
    ('cancel-first', 'en', ['daily']),
    ('cancel-final', 'ja', ['daily', 'weekly']),
    ('stale-count', 'en', ['daily', 'weekly']),
    ('stale-content', 'en', ['daily']),
    ('failed', 'en', ['daily', 'weekly']),
    ('unknown', 'en', ['daily', 'weekly']),
    ('empty', 'en', <String>[]),
    ('corrupt', 'en', <String>[]),
    ('duplicate', 'en', <String>[]),
    ('pending-replacement', 'en', ['daily', 'weekly']),
  ]) {
    testWidgets('E-5b $action $lang ${types.join(",")}', (tester) async {
      final f = _Fixture();
      final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
      const date = '2024/03/31';
      const kinds = ['daily', 'weekly', 'monthly'];
      final csv = f.file(AiHistoryStore.mainFile);
      final initial = [
        'date,type,comment',
        if (action != 'empty')
          for (final type in kinds) '$date,$type,synthetic $type',
        if (action == 'duplicate') '$date,daily,synthetic duplicate',
        '',
      ].join('\n');
      csv.writeAsStringSync(initial);
      f.file(AiHistoryStore.backupFile).writeAsStringSync(initial);
      final favorites = f.file('favorite_words.csv')
        ..writeAsStringSync('createdAt,date,text\n$date,$date,synthetic favorite\n');
      final favoriteBytes = favorites.readAsBytesSync();
      await tester.binding.setSurfaceSize(const Size(320, 570));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late List<int> dailyBefore;
      late AiConsentSnapshot consentBefore;
      late int generation;
      AiHistoryReplacementTicket? pendingReplacement;
      await tester.runAsync(() async {
        await f.compose(confirmed: ['stale-content', 'pending-replacement'].contains(action));
        if (lang == 'ja') await f.data.consent!.withdraw();
        if (action == 'multi') await f.data.consent!.deny();
        consentBefore = f.data.consent!.snapshot;
        expect(await f.data.start(), isTrue);
        await f.data.importDaily(_input(date));
        dailyBefore = f.file(DailyAiDeletionService.dailyFile).readAsBytesSync();
        generation = f.marker.value!.generation;
        if (action == 'pending-replacement') {
          pendingReplacement = await f.data.writer.prepareReplacement(date, 'daily');
          expect(pendingReplacement, isNotNull);
        }
        if (action == 'corrupt') csv.writeAsStringSync('invalid');
        await tester.pumpWidget(ManagedAppScope(
          data: f.data,
          child: MaterialApp(
            locale: Locale(lang),
            theme: ThemeData(brightness: lang == 'ja' ? Brightness.dark : Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: action == 'all'
                ? const SettingsScreen()
                : const AiCommentBulkDeleteScreen(),
          ),
        ));
      });
      if (action == 'all') {
        await tester.tap(find.text('AI機能とプライバシー'));
        await tester.pumpAndSettle();
        final entry = find.text('AIコメントの一括削除');
        await tester.ensureVisible(entry);
        await tester.pump();
        await tester.runAsync(() async {
          await tester.tap(entry);
          await tester.pump();
        });
      }

      final ja = lang == 'ja';
      final deleteLabel = ja ? '削除する' : 'Delete';
      final delete = find.widgetWithText(OutlinedButton, deleteLabel);
      final daily = find.byKey(const ValueKey('daily'));
      if (action == 'corrupt') {
        await pumpUntilVisible(tester, find.text('Could not verify saved AI comments.'));
      } else {
        await pumpUntilVisible(tester, daily);
        for (final tile in tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile))) {
          expect(tile.value, false);
        }
        if (action == 'duplicate') {
          expect(tester.widget<CheckboxListTile>(daily).onChanged, isNull);
          expect(tester.widget<CheckboxListTile>(find.byKey(const ValueKey('weekly'))).onChanged,
              isNotNull);
        }
      }
      expect(tester.widget<OutlinedButton>(delete).onPressed, isNull);
      if (types.isNotEmpty) {
        final before = csv.readAsBytesSync();
        for (final type in types) {
          final option = find.byKey(ValueKey(type));
          await tester.ensureVisible(option);
          await tester.pump();
          await tester.tap(option);
          await tester.pump();
        }
        final all = action == 'all';
        final count = types.length;
        expect(find.text(ja ? '削除対象：合計$count件'
            : 'Selected: $count ${count == 1 ? "comment" : "comments"}'), findsOneWidget);
        await tester.ensureVisible(delete);
        await tester.pump();
        await tester.runAsync(() async {
          if (action == 'failed') {
            await IOOverrides.runZoned(
              () => tester.tap(delete),
              createFile: (path) => _JournalFailure(_Native().createFile(path)),
              fseGetType: (path, follow) async => _Native().fseGetTypeSync(path, follow),
            );
          } else {
            await tester.tap(delete);
          }
          await tester.tap(delete, warnIfMissed: false);
          await tester.pumpAndSettle();
        });
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text(ja
            ? (all ? 'すべてのAIコメントを削除しますか？' : '選択したAIコメントを削除しますか？')
            : 'Delete Selected AI Comments?'), findsOneWidget);
        expect(csv.readAsBytesSync(), before);
        expect(f.marker.value!.generation, generation);
        final cancel = find.widgetWithText(TextButton, ja ? 'キャンセル' : 'Cancel');
        if (action == 'cancel-first') {
          await tester.tap(cancel);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          expect(csv.readAsBytesSync(), before);
        } else {
          final next = find.widgetWithText(TextButton, ja ? '削除を続ける' : 'Continue to Delete');
          await tester.runAsync(() async {
            await tester.tap(next);
            await tester.tap(next, warnIfMissed: false);
            await tester.pumpAndSettle();
          });
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(find.text(ja ? '最終確認' : 'Final Confirmation'), findsOneWidget);
          expect(csv.readAsBytesSync(), before);
          expect(f.marker.value!.generation, generation);
          if (action == 'cancel-final') {
            await tester.tap(cancel);
            await tester.pumpAndSettle();
            expect(find.byType(AlertDialog), findsNothing);
            expect(csv.readAsBytesSync(), before);
          } else {
            if (action == 'stale-content' || action == 'stale-count') {
              await tester.runAsync(() async {
                final writer = f.data.writer;
                final result = action == 'stale-count'
                    ? await writer.commitMutation(
                        const DeleteAiHistoryKey(date: date, type: 'weekly'),
                      )
                    : await AiConsentRequest.capture(f.data.consent).run(() async {
                        final ticket = await writer.prepareReplacement(date, 'daily');
                        return writer.commitReplacement(ticket!, 'changed synthetic daily');
                      });
                expect(result, AiHistoryCommitStatus.committed);
              });
            }
            final beforeFinal = csv.readAsBytesSync();
            if (action == 'unknown') f.marker.failNextWrite = true;
            final finalDelete = find.widgetWithText(TextButton, deleteLabel);
            await tester.runAsync(() async {
              await tester.tap(finalDelete);
              await tester.tap(finalDelete, warnIfMissed: false);
            });
            final success = ['single', 'multi', 'all', 'pending-replacement'].contains(action);
            final message = switch (action) {
              'stale-count' || 'stale-content' =>
                'Deletion was stopped for safety. Please select the comments you wish to delete again.',
              'failed' => 'Could not delete the AI comments.',
              'unknown' => 'Could not verify whether the AI comments were deleted.',
              _ => ja ? '$count件のAIコメントを削除しました。'
                  : '$count AI ${count == 1 ? "comment" : "comments"} deleted.',
            };
            await pumpUntilVisible(tester, find.text(message));
            if (success || action == 'unknown') {
              await tester.runAsync(() async {
                if (action == 'unknown') {
                  expect(await f.data.writer.recoverPendingCommit(),
                      AiHistoryCommitStatus.committed);
                }
                if (pendingReplacement != null) {
                  final lateCommit = await AiConsentRequest.capture(f.data.consent).run(
                    () => f.data.writer.commitReplacement(pendingReplacement!, 'late synthetic response'),
                  );
                  expect(lateCommit, AiHistoryCommitStatus.blocked);
                }
                final view = await f.data.reader.read();
                expect(view.generation, generation + 1);
                for (final type in kinds) {
                  if (types.contains(type)) {
                    expect(view.classifyKey(date, type), AiHistoryKeyStatus.deleted);
                    expect(view.savedComment(date, type), isNull);
                    expect(await f.data.writer.prepareGeneration(date, type), isNull);
                  } else {
                    expect(view.savedComment(date, type), 'synthetic $type');
                  }
                }
              });
              expect(f.file(AiHistoryStore.backupFile).readAsStringSync(), initial);
            } else {
              expect(csv.readAsBytesSync(), beforeFinal);
            }
          }
        }
      }
      expect(f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(), dailyBefore);
      expect(favorites.readAsBytesSync(), favoriteBytes);
      expect(f.data.consent!.snapshot, consentBefore);
      expect(f.data.isPro(), isTrue);
      expect(f.calls, isEmpty);
      expect(documents, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (tab, type, lang, action) in [
    (0, 'daily', 'en', 'delete'),
    (1, 'weekly', 'ja', 'delete'),
    (2, 'monthly', 'en', 'delete'),
    (0, 'daily', 'ja', 'cancel'),
    (0, 'daily', 'en', 'stale'),
    (0, 'daily', 'en', 'failed'),
    (0, 'daily', 'en', 'unknown'),
  ]) {
    testWidgets('E-5a $type $action in $lang', (tester) async {
      final f = _Fixture();
      final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
      const date = '2024/03/31';
      const otherDate = '2024/02/29';
      final otherType = tab == 0 ? 'monthly' : 'daily';
      const body = 'selected synthetic comment';
      final history = 'date,type,comment\n$date,$type,$body\n'
          '$otherDate,$otherType,other synthetic comment\n';
      f.file(AiHistoryStore.mainFile).writeAsStringSync(history);
      f.file(AiHistoryStore.backupFile).writeAsStringSync(history);
      await tester.binding.setSurfaceSize(const Size(320, 570));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late List<int> dailyBefore;
      late AiConsentSnapshot consentBefore;
      await tester.runAsync(() async {
        await f.compose(confirmed: false);
        if (lang == 'ja') await f.data.consent!.withdraw();
        if (action == 'cancel') await f.data.consent!.deny();
        consentBefore = f.data.consent!.snapshot;
        expect(f.data.consent!.issueToken(), isNull);
        expect(await f.data.start(), isTrue);
        await f.data.importDaily(_input(date));
        dailyBefore = f.file(DailyAiDeletionService.dailyFile).readAsBytesSync();
        await tester.pumpWidget(ManagedAppScope(
          data: f.data,
          child: MaterialApp(
            locale: Locale(lang),
            theme: ThemeData(brightness: lang == 'ja' ? Brightness.dark : Brightness.light),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(1.5)),
              child: child!,
            ),
            home: AiCommentHistoryScreen(initialTab: tab),
          ),
        ));
      });
      final delete = find.byTooltip(lang == 'ja' ? '削除する' : 'Delete');
      await pumpUntilVisible(tester, delete);
      final copied = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      if (action == 'delete') {
        await tester.runAsync(() async {
          messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
            }
            return null;
          });
          final copy = find.byTooltip(lang == 'ja' ? 'AIコメントをコピー' : 'Copy AI comment');
          await tester.ensureVisible(copy);
          await tester.pump();
          await tester.tap(copy);
          final deadline = Stopwatch()..start();
          while (copied.isEmpty && deadline.elapsed < const Duration(seconds: 5)) {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(copied, [body]);
        });
      }
      await tester.ensureVisible(delete);
      await tester.pump();
      if (action == 'failed') {
        await tester.runAsync(() => IOOverrides.runZoned(
          () => tester.tap(delete),
          createFile: (path) => _JournalFailure(_Native().createFile(path)),
          fseGetType: (path, follow) async => _Native().fseGetTypeSync(path, follow),
        ));
      } else {
        await tester.runAsync(() => tester.tap(delete));
      }
      await tester.tap(delete, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text(lang == 'ja' ? 'AIコメントを削除しますか？' : 'Delete AI Comment?'), findsOneWidget);
      if (action == 'stale') {
        await tester.runAsync(() async {
          expect(await f.data.writer.commitMutation(
            DeleteAiHistoryKey(date: otherDate, type: otherType),
          ), AiHistoryCommitStatus.committed);
        });
      }
      final confirm = find.widgetWithText(TextButton, lang == 'ja' ? '削除する' : 'Delete');
      if (action == 'cancel') {
        await tester.tap(find.widgetWithText(TextButton, 'キャンセル'));
        await tester.pumpAndSettle();
        expect(f.file(AiHistoryStore.mainFile).readAsStringSync(), history);
        expect(find.text(body), findsOneWidget);
      } else {
        if (action == 'unknown') f.marker.failNextWrite = true;
        await tester.runAsync(() async {
          await tester.tap(confirm);
          await tester.tap(confirm, warnIfMissed: false);
        });
        final message = switch (action) {
          'stale' => 'Deletion was stopped for safety. Please select the comment you wish to delete again.',
          'failed' => 'Could not delete the AI comment.',
          'unknown' => 'Could not verify whether the AI comment was deleted.',
          _ => lang == 'ja' ? 'AIコメントを削除しました。' : 'AI comment deleted.',
        };
        await pumpUntilVisible(tester, find.text(message));
        if (action == 'delete') {
          expect(find.text(body), findsNothing);
          expect(find.byTooltip(lang == 'ja' ? 'AIコメントをコピー' : 'Copy AI comment'),
              findsNothing);
          await tester.runAsync(() async {
            final view = await f.data.reader.read();
            expect(view.classifyKey(date, type), AiHistoryKeyStatus.deleted);
            expect(view.savedComment(otherDate, otherType), 'other synthetic comment');
            expect(await f.data.writer.prepareGeneration(date, type), isNull);
          });
          expect(f.file(AiHistoryStore.backupFile).readAsStringSync(), history);
        } else if (action != 'unknown') {
          expect(f.file(AiHistoryStore.mainFile).readAsStringSync(), contains(body));
        }
      }
      expect(tester.takeException(), isNull);
      expect(f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(), dailyBefore);
      expect(f.data.consent!.snapshot, consentBefore);
      expect(f.data.isPro(), isTrue);
      expect(f.calls, isEmpty);
      expect(documents, isEmpty);
    });
  }

  testWidgets(
    'E-1e: settings deletion survives restart and screen-driven generation',
    (tester) async {
      final f = _Fixture();
      final documentsCalls = mockDocumentsDirectory(
        tester,
        reflectionTestDirectory(),
      );
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(900, 2200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const deleted = '2024/02/29';
      const history =
          'date,type,comment\n'
          '$deleted,daily,synthetic removed daily\n'
          '$deleted,weekly,synthetic removed weekly\n'
          '$deleted,monthly,synthetic removed monthly\n'
          '2024/03/31,monthly,synthetic previous month\n';
      f.file(AiHistoryStore.mainFile).writeAsStringSync(history);
      final backups = [
        AiHistoryStore.backupFile,
        AiHistoryStore.previousBackupFile,
      ];
      for (final name in backups) {
        f.file(name).writeAsStringSync(history);
      }
      final initialRows = [
        CsvLoader.header,
        for (final date in [deleted, '2024/04/02', '2024/04/08'])
          [date, ...List.filled(16, '1'), 'synthetic memo $date'],
      ];
      f
          .file(DailyAiDeletionService.dailyFile)
          .writeAsBytesSync(ManagedAppData.encodeDaily(initialRows));

      Future<NavigatorState> boot() async {
        await tester.pumpWidget(const SizedBox.shrink());
        final key = GlobalKey<NavigatorState>();
        await tester.runAsync(() async {
          await f.compose();
          await tester.pumpWidget(
            MyApp(navigatorKey: key, managedData: f.data),
          );
          expect(await f.data.start(), isTrue);
        });
        await tester.pumpAndSettle();
        return key.currentState!;
      }

      Future<void> open(NavigatorState navigator, Widget screen) async {
        await tester.runAsync(() async {
          navigator.push(MaterialPageRoute<void>(builder: (_) => screen));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        });
      }

      Future<void> back(NavigatorState navigator) async {
        navigator.pop();
        await tester.pumpAndSettle();
      }

      var navigator = await boot();
      await open(navigator, const SettingsScreen());
      final manage = find.text('Manage saved data');
      await pumpUntilVisible(tester, manage);
      await tester.ensureVisible(manage);
      await tester.tap(manage);
      await tester.pumpAndSettle();
      final date = find.text(deleted);
      await pumpUntilVisible(tester, date);
      final checkbox = find.descendant(
        of: find.ancestor(of: date, matching: find.byType(ListTile)),
        matching: find.byType(Checkbox),
      );
      await tester.ensureVisible(checkbox);
      await tester.tap(checkbox);
      final delete = find.text('Delete selected');
      await tester.ensureVisible(delete);
      await tester.runAsync(() => tester.tap(delete));
      final confirm = find.text('実行');
      await pumpUntilVisible(tester, confirm);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(confirm));
      await pumpUntilVisible(
        tester,
        find.text('The AI comments were deleted.'),
      );

      Future<void> saveDailyFromInput(NavigatorState navigator, int day) async {
        await open(
          navigator,
          const ManualInputView(csvData: null, selectedRow: null),
        );
        final dynamic input = tester.state(find.byType(ManualInputView));
        input.selectedDate = DateTime(2024, 4, day);
        await tester.runAsync(() async {
          await input.saveEntry();
        });
        await pumpUntilVisible(tester, find.text('synthetic generated'));
        await back(navigator);
      }

      navigator = await boot();
      await saveDailyFromInput(navigator, 3);

      await open(navigator, AIPartnerScreen(aiHistoryReader: f.data.reader));
      final partner = tester.element(find.byType(AIPartnerScreen));
      final partnerStrings = AppLocalizations.of(partner);
      final dailyCreate = find.text(partnerStrings.aiGenerateDaily);
      final weeklyCreate = find.text(partnerStrings.aiGenerateWeekly);
      await pumpUntilVisible(tester, dailyCreate);
      expect(f.calls, [(date: '2024/04/03', type: 'daily')]);
      await tester.ensureVisible(dailyCreate);
      await tester.runAsync(() => tester.tap(dailyCreate));
      await pumpUntilVisible(tester, find.text('synthetic generated'));
      await pumpUntilVisible(tester, weeklyCreate);
      await tester.ensureVisible(weeklyCreate);
      await tester.runAsync(() => tester.tap(weeklyCreate));
      final weeklyText = find.text(
        '${S.of(partner).weeklyTarget('2024/04/07')}\nsynthetic generated',
      );
      await tester.runAsync(() async {
        final timer = Stopwatch()..start();
        while (weeklyText.evaluate().isEmpty &&
            timer.elapsed < const Duration(seconds: 5)) {
          await tester.pump(const Duration(milliseconds: 20));
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(weeklyText, findsWidgets);
      await back(navigator);
      await tester.runAsync(() async {
        navigator.pushNamed('/history');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      });
      final localization = S.of(
        tester.element(find.byType(AiCommentHistoryScreen)),
      );
      final fill = find.text(localization.backfill);
      await pumpUntilVisible(tester, find.text('2024/04/03'));
      await tester.runAsync(() => tester.tap(fill));
      await pumpUntilVisible(tester, find.text(localization.run));
      await tester.pumpAndSettle();
      final done = find.text(
        '${localization.tabDaily}${localization.backfillDoneSuffix(1)}',
      );
      await tester.runAsync(() async {
        await tester.tap(find.text(localization.run));
        final timer = Stopwatch()..start();
        while (done.evaluate().isEmpty &&
            timer.elapsed < const Duration(seconds: 5)) {
          await tester.pump(const Duration(milliseconds: 20));
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(done, findsOneWidget);
      expect(find.textContaining('synthetic removed'), findsNothing);
      expect(f.calls, [
        (date: '2024/04/03', type: 'daily'),
        (date: '2024/04/08', type: 'daily'),
        (date: '2024/04/07', type: 'weekly'),
        (date: '2024/04/02', type: 'daily'),
      ]);
      await back(navigator);

      // Restore only the daily record, keeping its AI deletion marks.
      await tester.runAsync(() async {
        DailyWriteResult? result;
        Object? failure;
        final changed = f.data.importDaily(_input(deleted, 'graph seed memo'));
        changed.then<void>(
          (value) => result = value,
          onError: (Object e, StackTrace _) {
            failure = e;
          },
        );
        final timer = Stopwatch()..start();
        while (result == null &&
            failure == null &&
            timer.elapsed < const Duration(seconds: 5)) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(failure, isNull);
        expect(result?.committed, isTrue);
      });
      final matrix = (await tester.runAsync(f.data.loadDaily))!;
      await open(
        navigator,
        OneDayView(
          csvData: CsvLoader.toMapList(matrix),
          selectedDate: DateTime(2024, 2, 29),
          aiHistoryReader: f.data.reader,
        ),
      );
      await pumpUntilVisible(tester, find.text('graph seed memo'));
      expect(find.textContaining('synthetic removed'), findsNothing);
      await back(navigator);

      final before = {
        for (final file
            in f.directory.listSync(recursive: true).whereType<File>())
          file.path: (file.readAsBytesSync(), file.lastModifiedSync()),
      };
      await tester.runAsync(() async {
        navigator.push(
          MaterialPageRoute<void>(
            builder:
                (_) => ReflectionSearchScreen(
                  repository: f.data.reflection,
                  now: f.data.now,
                ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      });
      final input = find.byType(TextField);
      await pumpUntilVisible(tester, input);
      final search = AppLocalizations.of(tester.element(input))!;
      await tester.enterText(input, 'synthetic removed');
      await pumpUntilVisible(
        tester,
        find.text(search.reflectionSearchNoResultsTitle),
      );
      await tester.enterText(input, 'graph seed memo');
      await tester.pump();
      final graph = find.text(search.reflectionSearchOpenDayGraph);
      await pumpUntilVisible(tester, graph);
      await tester.runAsync(() => tester.tap(graph));
      await pumpUntilVisible(tester, find.byType(OneDayView));
      expect(
        find.descendant(
          of: find.byType(OneDayView),
          matching: find.text('graph seed memo'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('synthetic removed'), findsNothing);
      final after =
          f.directory.listSync(recursive: true).whereType<File>().toList();
      expect(after.map((file) => file.path), unorderedEquals(before.keys));
      for (final file in after) {
        expect(file.readAsBytesSync(), before[file.path]!.$1);
        expect(file.lastModifiedSync(), before[file.path]!.$2);
      }

      for (var restart = 0; restart < 2; restart++) {
        navigator = await boot();
        await saveDailyFromInput(navigator, 4 + restart);
        final view = (await tester.runAsync(f.data.reader.read))!;
        for (final type in ['daily', 'weekly', 'monthly']) {
          expect(view.savedComment(deleted, type), isNull);
        }
        expect(view.savedComment('2024/04/02', 'daily'), 'synthetic generated');
        for (final name in backups) {
          expect(f.file(name).readAsBytesSync(), utf8.encode(history));
        }
      }
      expect(f.calls.skip(4), [
        (date: '2024/04/04', type: 'daily'),
        (date: '2024/04/05', type: 'daily'),
      ]);
      expect(documentsCalls, isEmpty);
    },
  );

  test(
    'backfill uses the daily dates and legacy weekly and monthly ranges',
    () {
      final rows = [
        CsvLoader.header,
        ['2024/01/01'],
        ['2024-05-05'],
        ['2024/01/01'],
        ['2024/02/30'],
      ];
      expect(aiHistoryBackfillDates(rows, 'daily'), [
        DateTime(2024, 1, 1),
        DateTime(2024, 5, 5),
      ]);
      final weeks = aiHistoryBackfillDates(rows, 'weekly').toList();
      expect(weeks.first, DateTime(2023, 12, 31));
      expect(weeks.last, DateTime(2024, 4, 28));
      expect(weeks, hasLength(18));
      expect(aiHistoryBackfillDates(rows, 'monthly'), [
        DateTime(2024, 1, 31),
        DateTime(2024, 2, 29),
        DateTime(2024, 3, 31),
        DateTime(2024, 4, 30),
        DateTime(2024, 5, 31),
      ]);
    },
  );

  testWidgets('Tips and favorites stay in the injected area', (tester) async {
    final f = _Fixture();
    final decoy = reflectionTestDirectory();
    final documentsCalls = mockDocumentsDirectory(tester, decoy);
    final decoyFile = File('${decoy.path}/favorite_words.csv');
    decoyFile.writeAsStringSync(
      'createdAt,date,text\n2024-04-08T00:00:00,2024/04/08,decoy favorite\n',
    );
    final original = decoyFile.readAsBytesSync();
    final modified = decoyFile.lastModifiedSync();
    final navigator = GlobalKey<NavigatorState>();
    await tester.runAsync(() async {
      await f.compose();
      expect(await f.data.start(), isTrue);
      await CsvLoader.appendFavoriteWord(
        date: f.data.now(),
        text: 'isolated favorite',
        directory: f.directory,
      );
      await tester.pumpWidget(
        ManagedAppScope(
          data: f.data,
          child: MaterialApp(
            navigatorKey: navigator,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const FavoriteWordsScreen(),
          ),
        ),
      );
    });
    await pumpUntilVisible(tester, find.textContaining('isolated favorite'));
    expect(find.textContaining('decoy favorite'), findsNothing);
    await tester.runAsync(() async {
      navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const TipsScreen()),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    });
    await pumpUntilVisible(
      tester,
      find.descendant(
        of: find.byType(TipsScreen),
        matching: find.byType(ListView),
      ),
    );
    expect(documentsCalls, isEmpty);
    expect(decoyFile.readAsBytesSync(), original);
    expect(decoyFile.lastModifiedSync(), modified);
    expect(decoy.listSync().map((file) => file.path), [decoyFile.path]);
    expect(f.calls, isEmpty);
  });

  testWidgets(
    'the real root and named history route share the injected owner',
    (tester) async {
      final f = _Fixture();
      final navigator = GlobalKey<NavigatorState>();
      await tester.runAsync(() async {
        await f.compose();
        await tester.pumpWidget(
          MyApp(navigatorKey: navigator, managedData: f.data),
        );
      });
      await pumpUntilVisible(tester, find.byType(MyApp));
      await tester.runAsync(() async {
        await f.data.start();
        final deadline = Stopwatch()..start();
        while (f.calls.isEmpty &&
            deadline.elapsed < const Duration(seconds: 4)) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(f.calls.first, (date: '2024/03/31', type: 'monthly'));
        navigator.currentState!.pushNamed('/history');
      });
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AiCommentHistoryScreen>(find.byType(AiCommentHistoryScreen))
            .aiHistoryReader,
        same(f.data.reader),
      );
      expect(f.file(AiHistoryStore.stateFile).existsSync(), isTrue);
      await tester.runAsync(() async {
        navigator.currentState!.push(
          NotificationService.buildAiHistoryRoute(2),
        );
      });
      await tester.pumpAndSettle();
      final notificationScreen = tester.widget<AiCommentHistoryScreen>(
        find.byType(AiCommentHistoryScreen).last,
      );
      expect(notificationScreen.initialTab, 2);
      expect(notificationScreen.aiHistoryReader, same(f.data.reader));
    },
  );

  testWidgets('the real root recovers a committed month without resending', (
    tester,
  ) async {
    final f = _Fixture();
    final navigator = GlobalKey<NavigatorState>();
    final documentsCalls = mockDocumentsDirectory(
      tester,
      reflectionTestDirectory(),
    );
    await tester.runAsync(() async {
      await f.compose();
      expect(await f.data.start(), isTrue);
      f.marker.failNextWrite = true;
      final result = await f.data.generation.ensurePreviousMonth(f.data.now());
      expect(result.status, AiHistoryGenerationStatus.recoveryRequired);
      expect(result.comment, isNull);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isTrue);

      await f.compose();
      await tester.pumpWidget(
        MyApp(navigatorKey: navigator, managedData: f.data),
      );
      expect(await f.data.start(), isTrue);
      expect(f.file(AiHistoryStore.pendingFile).existsSync(), isFalse);
      final view = await f.data.reader.read();
      expect(view.savedComment('2024/03/31', 'monthly'), 'synthetic generated');
      expect(f.calls, [(date: '2024/03/31', type: 'monthly')]);
    });
    await tester.pumpAndSettle();
    expect(documentsCalls, isEmpty);
  });

  test(
    'old healthy bytes are retained and broken state cannot start generation',
    () async {
      final f = _Fixture();
      const legacy =
          'date,type,comment\r\n2024/01/02,daily,"synthetic\r\ncontent"\r\n';
      f.file(AiHistoryStore.mainFile).writeAsStringSync(legacy);
      await f.compose();
      expect(await f.data.start(), isTrue);
      expect(
        f.file(AiHistoryStore.mainFile).readAsBytesSync(),
        utf8.encode(legacy),
      );
      f.file(AiHistoryStore.stateFile).writeAsStringSync('broken synthetic');
      await f.compose();
      expect(await f.data.start(), isFalse);
      expect(
        await f.data.withGeneration((s) => s.ensurePreviousMonth(f.data.now())),
        isNull,
      );
      expect(f.calls, isEmpty);
      expect(
        (await f.data.daily.saveDaily((_) => _input('2024/02/01'))).committed,
        isTrue,
      );
    },
  );

  test(
    'identical input invalidates selection; imports, restores and AI tombstones coexist',
    () async {
      final f = _Fixture();
      await f.compose();
      expect(await f.data.start(), isTrue);
      const date = '2024/02/01';
      final daily = f.data.daily;
      final first = _input(date, 'quoted "memo"\r\nsecond line');
      expect((await daily.saveDaily((_) => first)).committed, isTrue);
      final plan = (await daily.planDeletion())!;
      expect((await daily.saveDaily((bytes) => bytes)).committed, isTrue);
      expect(
        (await daily.commitDeletion(plan)).daily,
        DailyDeletionStatus.unchanged,
      );
      expect(
        (await f.data.withGeneration(
          (s) => s.ensureDaily(DateTime(2024, 2, 1)),
        ))?.newlyCommitted,
        isTrue,
      );
      final view = (await daily.listRestorePoints()).first;
      expect(
        (await daily.commitDeletion((await daily.planDeletion())!)).ai,
        LinkedAiDeletionStatus.committed,
      );
      final historyBeforeRestore = {
        for (final name in [
          AiHistoryStore.mainFile,
          AiHistoryStore.stateFile,
          AiHistoryStore.backupFile,
        ])
          if (f.file(name).existsSync()) name: f.file(name).readAsBytesSync(),
      };
      final previous = (await daily.listRestorePoints()).last;
      expect(previous.bytes, view.bytes);
      expect(
        (await daily.restoreDaily(
          (await daily.prepareDailyRestore(previous))!,
        )).committed,
        isTrue,
      );
      expect(f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(), first);
      expect((await f.data.reader.read()).savedComment(date, 'daily'), isNull);
      for (final entry in historyBeforeRestore.entries) {
        expect(f.file(entry.key).readAsBytesSync(), entry.value);
      }
      final beforeImport = (await daily.planDeletion())!;
      expect(
        (await f.data.importDaily(_input('2024/02/02'))).committed,
        isTrue,
      );
      expect(
        (await daily.commitDeletion(beforeImport)).daily,
        DailyDeletionStatus.unchanged,
      );
      final beforeRestore = (await daily.planDeletion())!;
      final latest = (await daily.listRestorePoints()).first;
      expect(
        (await daily.restoreDaily(
          (await daily.prepareDailyRestore(latest))!,
        )).committed,
        isTrue,
      );
      expect(
        (await daily.commitDeletion(beforeRestore)).daily,
        DailyDeletionStatus.unchanged,
      );
      expect((await f.data.loadDaily()).skip(1).map((row) => row.first), [
        date,
        '2024/02/02',
      ]);
      expect(f.calls, hasLength(1));
    },
  );

  test(
    'candidate validation and failed backup rotation preserve the latest normal backup',
    () async {
      final f = _Fixture();
      await f.compose();
      await f.data.start();
      final daily = f.data.daily;
      expect(
        (await daily.saveDaily((_) => _input('2024/02/01'))).committed,
        isTrue,
      );
      final bak = f.file(DailyAiDeletionService.dailyBackup);
      final old = bak.readAsBytesSync();
      expect(
        (await daily.saveDaily((_) => utf8.encode('broken'))).committed,
        isFalse,
      );
      expect(bak.readAsBytesSync(), old);
      final previous = f.file(DailyAiDeletionService.previousDailyBackup);
      if (previous.existsSync()) previous.deleteSync();
      Directory(previous.path).createSync();
      final result = await daily.saveDaily((_) => _input('2024/02/02'));
      expect(result.committed, isTrue);
      expect(result.backupPending, isTrue);
      expect(bak.readAsBytesSync(), old);
    },
  );

  testWidgets(
    'legacy direct reads and operations are rejected without an enabled UI',
    (tester) async {
      final f = _Fixture();
      SharedPreferences.setMockInitialValues({});
      mockDocumentsDirectory(tester, f.directory);
      await tester.runAsync(() async {
        await f.compose();
        expect(await f.data.start(), isTrue);
        final alias = Link('${f.directory.path}/alias.csv')
          ..createSync(f.file(AiHistoryStore.mainFile).path);
        final before = f.file(AiHistoryStore.mainFile).readAsBytesSync();
        await expectLater(
          CsvLoader.loadAiCommentLog(),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(
          CsvLoader.writeAiCommentLog([]),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(
          CsvLoader.saveAiCommentLog([]),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(
          CsvLoader.loadCsvAsMaps(File(alias.path)),
          throwsA(isA<FileSystemException>()),
        );
        await expectLater(
          AiCommentService.loadHistoryDaily(),
          throwsA(isA<FileSystemException>()),
        );
        expect(await CsvLoader.restoreAiCommentLogFromBackup(), isFalse);
        expect(f.file(AiHistoryStore.mainFile).readAsBytesSync(), before);
      });
    },
  );

  for (final lang in ['ja', 'en']) {
    for (final stale in [true, false]) {
      testWidgets(
        'settings reports restore ${stale ? 'reconfirmation' : 'preservation failure'} in $lang',
        (tester) async {
          final f = _Fixture();
          await tester.binding.setSurfaceSize(const Size(900, 2800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await tester.runAsync(() async {
            await f.compose();
            expect(await f.data.start(), isTrue);
            await f.data.importDaily(_input('2024/02/01'));
            await f.data.importDaily(_input('2024/02/02'));
            await tester.pumpWidget(
              ManagedAppScope(
                data: f.data,
                child: MaterialApp(
                  locale: Locale(lang),
                  localizationsDelegates:
                      AppLocalizations.localizationsDelegates,
                  supportedLocales: AppLocalizations.supportedLocales,
                  home: const SettingsScreen(),
                ),
              ),
            );
          });
          final entry = find.text('CSV復元（.bak）【開発用】');
          await pumpUntilVisible(tester, entry);
          await tester.ensureVisible(entry);
          await tester.runAsync(
            () => IOOverrides.runZoned(
              () => tester.tap(entry),
              createFile:
                  (path) => _JournalFailure(
                    _Native().createFile(path),
                    filename: '.daily-before-restore-',
                  ),
              fseGetType:
                  (path, follow) async =>
                      _Native().fseGetTypeSync(path, follow),
            ),
          );
          final earlier = find.text(
            lang == 'ja'
                ? '1件　2024/02/01 ～ 2024/02/01'
                : '1 entries · 2024/02/01 – 2024/02/01',
          );
          await pumpUntilVisible(tester, earlier);
          await tester.pumpAndSettle();
          await tester.runAsync(() => tester.tap(earlier));
          final confirm = find.text(lang == 'ja' ? '復元' : 'Restore');
          await pumpUntilVisible(tester, confirm);
          await tester.pumpAndSettle();
          final daily = f.file(DailyAiDeletionService.dailyFile);
          if (stale) {
            await tester.runAsync(() async {
              if (lang == 'ja') {
                expect(
                  await f.data.daily.updateDaily((bytes) => bytes),
                  isTrue,
                );
              } else {
                expect(
                  (await f.data.importDaily(_input('2024/02/03'))).committed,
                  isTrue,
                );
              }
            });
          }
          final saved = daily.readAsBytesSync();
          await tester.runAsync(() => tester.tap(confirm));
          final message =
              stale
                  ? (lang == 'ja'
                      ? '記録または復元元が変わりました。選び直して確認してください。'
                      : 'The records or restore point changed. Select it again and confirm.')
                  : (lang == 'ja'
                      ? '現在の記録を保全できなかったため、復元しませんでした。'
                      : 'Restore stopped because the current records could not be preserved.');
          await pumpUntilVisible(tester, find.text(message));
          expect(daily.readAsBytesSync(), saved);
          expect(f.calls, isEmpty);
        },
      );
    }
  }

  for (final lang in ['ja', 'en']) {
    testWidgets('settings cancels a verified pre-replacement deletion in $lang', (
      tester,
    ) async {
      final f = _Fixture();
      await tester.binding.setSurfaceSize(const Size(800, 2300));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        await f.compose();
        expect(await f.data.start(), isTrue);
        await f.data.importDaily(_input('2024/02/01'));
        final plan = (await f.data.daily.planDeletion())!;
        await IOOverrides.runZoned(
          () => f.data.daily.commitDeletion(plan),
          createFile:
              (path) => _JournalFailure(
                _Native().createFile(path),
                filename: DailyAiDeletionService.dailyFile,
              ),
          fseGetType:
              (path, follow) async => _Native().fseGetTypeSync(path, follow),
        );
        await f.compose();
        await tester.pumpWidget(
          ManagedAppScope(
            data: f.data,
            child: MaterialApp(
              locale: Locale(lang),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const SettingsScreen(),
            ),
          ),
        );
      });
      final action = find.text(lang == 'ja' ? '削除を取り消す' : 'Cancel deletion');
      await pumpUntilVisible(tester, action);
      expect(
        find.text(
          lang == 'ja'
              ? '日々の記録は削除されていません。削除を安全に取り消せます。'
              : 'Daily records were not deleted. You can safely cancel the deletion.',
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(action);
      await tester.runAsync(() => tester.tap(action));
      await pumpUntilVisible(
        tester,
        find.text(lang == 'ja' ? '削除を取り消しました。' : 'Deletion was cancelled.'),
      );
      expect(f.calls, isEmpty);
      await tester.runAsync(() async {
        expect(
          (await f.data.importDaily(_input('2024/02/02'))).committed,
          isTrue,
        );
        expect(
          (await f.data.loadDaily()).skip(1).map((row) => row.first),
          unorderedEquals(['2024/02/01', '2024/02/02']),
        );
      });
    });
  }

  for (final lang in ['ja', 'en']) {
    testWidgets(
      'settings exposes only AI retry after the daily commit in $lang',
      (tester) async {
        final f = _Fixture();
        await tester.binding.setSurfaceSize(const Size(800, 1800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.runAsync(() async {
          await f.compose();
          await f.data.start();
          await f.data.daily.saveDaily((_) => _input('2024/02/01'));
          final plan = (await f.data.daily.planDeletion())!;
          final result = await IOOverrides.runZoned(
            () => f.data.daily.commitDeletion(plan),
            createFile: (path) => _JournalFailure(_Native().createFile(path)),
            fseGetType:
                (path, follow) async => _Native().fseGetTypeSync(path, follow),
          );
          expect(result.daily, DailyDeletionStatus.committed);
          expect(result.ai, LinkedAiDeletionStatus.pending);
          await tester.pumpWidget(
            ManagedAppScope(
              data: f.data,
              child: MaterialApp(
                locale: Locale(lang),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: const SettingsScreen(),
              ),
            ),
          );
        });
        final retry = find.text(
          lang == 'ja' ? 'AIコメントの削除を再試行' : 'Retry AI comment deletion',
        );
        await tester.runAsync(() async {
          final elapsed = Stopwatch()..start();
          while (retry.evaluate().isEmpty &&
              elapsed.elapsed < const Duration(seconds: 5)) {
            await tester.pump();
            final scroll = find.byType(Scrollable).first;
            if (scroll.evaluate().isNotEmpty)
              await tester.drag(scroll, const Offset(0, -250));
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        expect(retry, findsOneWidget);
        await tester.ensureVisible(retry);
        final daily = f.file(DailyAiDeletionService.dailyFile);
        final original = daily.readAsBytesSync();
        final modified = daily.lastModifiedSync();
        await tester.runAsync(() => tester.tap(retry));
        final done = find.text(
          lang == 'ja' ? 'AIコメントは削除済みです。' : 'The AI comments were deleted.',
        );
        await pumpUntilVisible(tester, done);
        expect(daily.readAsBytesSync(), original);
        expect(daily.lastModifiedSync(), modified);
        expect(f.calls, isEmpty);
      },
    );
  }

  Widget inputApp(ManagedAppData data, String lang) => ManagedAppScope(
    data: data,
    child: MaterialApp(
      locale: Locale(lang),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const ManualInputView(csvData: null, selectedRow: null),
    ),
  );


  testWidgets('unconfirmed startup and input save never enter generation', (tester) async {
    final f = _Fixture();
    final documentsCalls = mockDocumentsDirectory(tester, reflectionTestDirectory());
    await tester.runAsync(() async {
      await f.compose(confirmed: false);
      await tester.pumpWidget(MyApp(navigatorKey: GlobalKey<NavigatorState>(), managedData: f.data));
      expect(await f.data.start(), isTrue);
    });
    await tester.pumpAndSettle();
    expect(f.calls, isEmpty);
    expect((await tester.runAsync(f.data.reader.read))!.rows, isEmpty);

    await tester.pumpWidget(inputApp(f.data, 'en'));
    final dynamic state = tester.state(find.byType(ManualInputView));
    state.selectedDate = DateTime(2024, 2, 1);
    await tester.runAsync(() async { await state.saveEntry(); });
    final daily = f.file(DailyAiDeletionService.dailyFile);
    expect(await tester.runAsync(daily.readAsString), contains('2024/02/01'));
    expect(f.calls, isEmpty);
    expect(documentsCalls, isEmpty);
  });

  for (final lang in ['ja', 'en']) {
    for (final outcome in ['committed', 'blocked', 'unverified']) {
      testWidgets(
        'daily input explains AI failure only after daily commit in $lang, daily outcome=$outcome',
        (tester) async {
          final f = _Fixture();
          await tester.runAsync(() async {
            await f.compose(
              generate:
                  (_) async =>
                      const AiHistoryDraftFailure(AiCommunicationTimeout()),
            );
            expect(await f.data.start(), isTrue);
            await tester.pumpWidget(inputApp(f.data, lang));
          });
          final input = find.byType(ManualInputView);
          final l10n = AppLocalizations.of(tester.element(input));
          final dynamic state = tester.state(input);
          state.selectedDate = DateTime(2024, 2, 1);
          final daily = f.file(DailyAiDeletionService.dailyFile);
          if (outcome == 'blocked') {
            f
                .file(DailyAiDeletionService.markerFile)
                .writeAsStringSync('synthetic unmatched marker');
          } else if (outcome == 'unverified') {
            daily.writeAsStringSync('synthetic unreadable CSV');
          }
          final before = daily.readAsBytesSync();
          await tester.runAsync(() async {
            await state.saveEntry();
          });
          final notice = find.text(
            '${l10n.aiResultTimeout}\n${l10n.aiResultDailyRecordSaved}',
          );
          if (outcome != 'committed') {
            await pumpUntilVisible(
              tester,
              find.text(l10n.reflectionSearchLoadFailedBody),
            );
            expect(notice, findsNothing);
            expect(f.calls, isEmpty);
            expect(input, findsOneWidget);
            expect(daily.readAsBytesSync(), before);
          } else {
            await pumpUntilVisible(tester, notice);
            await pumpUntilVisible(tester, find.byType(OneDayView));
            expect(f.calls, [(date: '2024/02/01', type: 'daily')]);
            expect(
              (await tester.runAsync(f.data.loadDaily))!.last.first,
              '2024/02/01',
            );
            final graph = tester.widget<OneDayView>(find.byType(OneDayView));
            expect(graph.initialAiDailyText, isEmpty);
            final view = await tester.runAsync(f.data.reader.read);
            expect(view!.savedComment('2024/02/01', 'daily'), isNull);
          }
        },
      );
    }
  }

  for (final changeScope in [false, true]) {
    testWidgets(
      'a delayed AI failure does not surface after ${changeScope ? 'scope change' : 'input closes'}',
      (tester) async {
        final old = _Fixture();
        final next = _Fixture();
        final entered = Completer<void>.sync();
        final release = Completer<void>.sync();
        await tester.runAsync(() async {
          await old.compose(
            generate: (_) async {
              entered.complete();
              await release.future;
              return const AiHistoryDraftFailure(AiCommunicationTimeout());
            },
          );
          await next.compose();
          expect(await old.data.start(), isTrue);
          expect(await next.data.start(), isTrue);
          await tester.pumpWidget(inputApp(old.data, 'en'));
        });
        final dynamic state = tester.state(find.byType(ManualInputView));
        state.selectedDate = DateTime(2024, 2, 1);
        late Future<void> save;
        await tester.runAsync(() async {
          save = state.saveEntry() as Future<void>;
          await entered.future.timeout(const Duration(seconds: 5));
        });
        await tester.pumpWidget(
          changeScope ? inputApp(next.data, 'en') : const SizedBox.shrink(),
        );
        await tester.runAsync(() async {
          release.complete();
          await save.timeout(const Duration(seconds: 5));
        });
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(SnackBar), findsNothing);
        expect(find.byType(OneDayView), findsNothing);
        expect(
          (await tester.runAsync(old.data.loadDaily))!.last.first,
          '2024/02/01',
        );
        expect(next.calls, isEmpty);
      },
    );
  }

  testWidgets(
    'manual input uses the owner and only generates after the daily save',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(() async {
        await f.compose();
        expect(await f.data.start(), isTrue);
        await tester.pumpWidget(
          ManagedAppScope(
            data: f.data,
            child: MaterialApp(
              locale: const Locale('en'),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const ManualInputView(csvData: null, selectedRow: null),
            ),
          ),
        );
      });
      final dynamic state = tester.state(find.byType(ManualInputView));
      state.selectedDate = DateTime(2024, 2, 1);
      await tester.runAsync(() async {
        await state.saveEntry();
      });
      await pumpUntilVisible(tester, find.byType(OneDayView));
      await pumpUntilVisible(tester, find.text('synthetic generated'));
      expect(
        tester.widget<OneDayView>(find.byType(OneDayView)).aiHistoryReader,
        same(f.data.reader),
      );
      expect(f.calls, [(date: '2024/02/01', type: 'daily')]);
      final rows = await tester.runAsync(f.data.loadDaily);
      expect(rows!.last.first, '2024/02/01');
      expect(
        f.file(DailyAiDeletionService.dailyBackup).readAsBytesSync(),
        f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(),
      );
    },
  );

  test(
    'a verified restore point can replace a broken daily file without losing either copy',
    () async {
      final f = _Fixture();
      await f.compose();
      await f.data.start();
      final good = _input('2024/02/01');
      expect((await f.data.daily.saveDaily((_) => good)).committed, isTrue);
      final point = (await f.data.daily.listRestorePoints()).first;
      f
          .file(DailyAiDeletionService.dailyFile)
          .writeAsStringSync('damaged synthetic');
      expect(
        (await f.data.daily.restoreDaily(
          (await f.data.daily.prepareDailyRestore(point))!,
        )).committed,
        isTrue,
      );
      expect(f.file(DailyAiDeletionService.dailyFile).readAsBytesSync(), good);
      final parked = f.directory.listSync().whereType<File>().singleWhere(
        (file) => file.uri.pathSegments.last.startsWith('.daily-damaged-'),
      );
      expect(parked.readAsStringSync(), 'damaged synthetic');
      expect(
        (await f.data.daily.listRestorePoints()).map((point) => point.name),
        isNot(contains(parked.uri.pathSegments.last)),
      );
    },
  );
}
