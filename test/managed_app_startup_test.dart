import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/screens/manual_input_view.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/legacy_data_boundary.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';
import 'package:my_flutter_app_pro/l10n/ai_period_coverage.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/ai_consent_fixture.dart';
import 'support/reflection_test_support.dart';

class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? marker;
  bool readFails = false;
  bool writeFails = false;
  bool failReadback = false;
  bool _failNextRead = false;

  @override
  Future<AiHistoryMarker?> read() async {
    if (_failNextRead) {
      _failNextRead = false;
      throw const FileSystemException('Synthetic witness readback failure');
    }
    if (readFails) throw StateError('Synthetic settings unavailable');
    return marker;
  }

  @override
  Future<void> write(AiHistoryMarker next) async {
    if (writeFails)
      throw const FileSystemException('Synthetic witness failure');
    marker = next;
    _failNextRead = failReadback;
  }
}

const _oldAi = 'date,type,comment\r\n2024/03/01,daily,synthetic\r\n';
const _backupAi = '${_oldAi}2024/03/02,daily,backup only\r\n';

List<int> _daily({bool empty = false}) => ManagedAppData.encodeDaily([
  CsvLoader.header,
  if (!empty)
    [
      '2024/03/01',
      ...List.filled(13, ''),
      '合成の感謝, 一つ',
      '',
      '',
      '合成メモ "引用"\n二行目',
    ],
]);

File _file(Directory area, String name) => File('${area.path}/$name');

void _legacy(Directory area) {
  _file(area, DailyAiDeletionService.dailyFile).writeAsBytesSync(_daily());
  _file(area, DailyAiDeletionService.dailyBackup).writeAsBytesSync(_daily());
  _file(area, AiHistoryStore.mainFile).writeAsStringSync(_oldAi);
  _file(area, AiHistoryStore.backupFile).writeAsStringSync(_backupAi);
  _file(area, AiHistoryStore.previousBackupFile).writeAsStringSync(_backupAi);
}

/// A distinct canonical area models a new Flutter owner after process restart.
Directory _restart(Directory source) {
  final target = reflectionTestDirectory();
  void copy(Directory from, Directory to) {
    for (final entry in from.listSync(followLinks: false)) {
      final name = entry.uri.pathSegments.where((part) => part.isNotEmpty).last;
      if (entry is Directory) {
        final child = Directory('${to.path}/$name')..createSync();
        copy(entry, child);
      } else {
        (entry as File).copySync('${to.path}/$name');
      }
    }
  }

  copy(source, target);
  return target;
}

Future<ManagedStartupResult> _open(
  Directory area,
  _Markers markers, {
  TestAiConsentStore? consent,
  bool fresh = false,
  DateTime? clock,
}) => ManagedAppData.testProductionStartup(
  directory: area,
  markers: markers,
  consentStore: consent ?? TestAiConsentStore(),
  verifiedFreshInstallation: fresh,
  now: () => clock ?? DateTime(2024, 4, 1),
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  for (final deleting in [false, true]) {
    for (final boundary in [
      'before journal', 'after journal', 'after CSV', 'after state',
      'after marker', 'inconsistent state',
    ]) {
      test('E-7g ${deleting ? 'delete' : 'save'} recovery at $boundary', () async {
        const end = '2026/12/13';
        const coverage = (start: '2026/12/10', end: end, days: 1);
        final area = reflectionTestDirectory();
        final markers = _Markers();
        final consent = TestAiConsentStore();
        var now = DateTime(2026, 12, 10);
        var posts = 0;
        Future<ManagedStartupResult> open(Directory dir) =>
            ManagedAppData.testProductionStartup(
              directory: dir,
              markers: markers,
              consentStore: consent,
              now: () => now,
              generationPro: () => true,
              generationClient: () => MockClient((request) async {
                posts++;
                return http.Response('{"comment":"Synthetic recovery comment"}', 200);
              }),
            );
        final data = (await open(area)).data!;
        await data.consent!.grant();
        await data.consent!.confirmUse(confirmed: true);
        final daily = ManagedAppData.encodeDaily([
          CsvLoader.header,
          ['2026/12/10', '65', ...List.filled(15, ''), 'Synthetic daily input'],
        ]);
        expect((await data.daily.saveDaily(
          (_) => daily, createIfMissing: true, nativeInputDate: '2026/12/10',
        )).committed, isTrue);
        final favorite = _file(area, 'favorite_words.csv')
          ..writeAsStringSync('createdAt,date,text\n2026-12-10T12:00:00,2026/12/10,fixture\n');
        final favoriteBytes = favorite.readAsBytesSync();
        expect((await data.withGeneration(
          (service) => service.ensureDaily(DateTime(2026, 12, 10)),
        ))?.newlyCommitted, isTrue);
        now = DateTime(2026, 12, 14);
        Future<AiHistoryGenerationResult?> weekly(ManagedAppData owner) =>
            owner.withGeneration((service) => service.ensureWeekly(DateTime(2026, 12, 13)));
        if (deleting) expect((await weekly(data))?.newlyCommitted, isTrue);

        final oldCsv = _file(area, AiHistoryStore.mainFile).readAsBytesSync();
        final oldState = _file(area, AiHistoryStore.stateFile).readAsBytesSync();
        final savedConsent = consent.record;
        markers.writeFails = boundary != 'after marker';
        markers.failReadback = boundary == 'after marker';
        if (deleting) {
          expect(await data.writer.commitMutation(
            const DeleteAiHistoryKey(date: end, type: 'weekly'),
          ), AiHistoryCommitStatus.recoveryRequired);
        } else {
          expect((await weekly(data))?.newlyCommitted, isFalse);
        }
        expect(_file(area, AiHistoryStore.pendingFile).existsSync(), isTrue);

        // Reconstruct earlier reachable cuts using the same verified staged
        // artifacts and journal. No production write hook is needed.
        final interrupted = _restart(area);
        if (boundary == 'before journal' || boundary == 'after journal') {
          _file(interrupted, AiHistoryStore.mainFile).writeAsBytesSync(oldCsv);
        }
        if (boundary == 'before journal' || boundary == 'after journal' ||
            boundary == 'after CSV') {
          _file(interrupted, AiHistoryStore.stateFile).writeAsBytesSync(oldState);
        }
        if (boundary == 'before journal') {
          _file(interrupted, AiHistoryStore.pendingFile).deleteSync();
        }
        if (boundary == 'inconsistent state') {
          _file(interrupted, AiHistoryStore.stateFile).writeAsStringSync('{}');
        }

        final postsBeforeRecovery = posts;
        markers.failReadback = false;
        var restartArea = interrupted;
        if (boundary == 'after CSV' || boundary == 'inconsistent state') {
          final paused = await open(interrupted);
          expect(paused.readiness, ManagedStartupReadiness.aiUnavailable);
          final owner = paused.data!;
          expect(owner.isPro(), isTrue);
          expect(owner.consent!.issueToken(), isNull);
          final view = await owner.reader.read();
          expect(view.savedComment(end, 'weekly'), isNull);
          expect(view.periodCoverage(end, 'weekly'), isNull);
          expect(await owner.firstPeriodOffer('weekly'), isNull);
          await owner.consent!.confirmUse(confirmed: true);
          expect((await weekly(owner))?.newlyCommitted, isNot(true));
          expect(posts, postsBeforeRecovery);
          restartArea = _restart(interrupted);
        }
        markers.writeFails = false;
        final recovered = await open(restartArea);
        final owner = recovered.data!;
        expect(owner.isPro(), isTrue);
        expect(owner.consent!.issueToken(), isNull);
        expect(consent.record, savedConsent);
        expect(_file(restartArea, DailyAiDeletionService.dailyFile).readAsBytesSync(), daily);
        expect(_file(restartArea, 'favorite_words.csv').readAsBytesSync(), favoriteBytes);
        expect(posts, postsBeforeRecovery);
        final view = await owner.reader.read();
        if (boundary == 'inconsistent state') {
          expect(recovered.readiness, ManagedStartupReadiness.aiUnavailable);
          expect(view.available, isFalse);
          expect(view.periodCoverage(end, 'weekly'), isNull);
          return;
        }
        expect(recovered.readiness, ManagedStartupReadiness.ready);
        expect(view.savedComment('2026/12/10', 'daily'), 'Synthetic recovery comment');
        expect(view.periodCoverage('2026/12/10', 'daily'), isNull);
        expect(view.periodCoverage(end, 'monthly'), isNull);
        final old = boundary == 'before journal' || boundary == 'after journal';
        final saved = old ? deleting : !deleting;
        expect(view.savedComment(end, 'weekly'), saved ? 'Synthetic recovery comment' : null);
        expect(view.periodCoverage(end, 'weekly'), saved ? coverage : null);
        expect(_file(restartArea, AiHistoryStore.pendingFile).existsSync(), isFalse);
        if (saved || !old) {
          await owner.consent!.confirmUse(confirmed: true);
          expect((await weekly(owner))?.newlyCommitted, isNot(true));
          expect(posts, postsBeforeRecovery);
        }
      });
    }
  }

  for (final language in ['ja', 'en']) {
    testWidgets('E-7g first period history and search in $language', (tester) async {
      final locale = Locale(language);
      final t = lookupAppLocalizations(locale);
      tester.binding.platformDispatcher.localeTestValue = locale;
      addTearDown(tester.binding.platformDispatcher.clearLocaleTestValue);
      await tester.binding.setSurfaceSize(const Size(900, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final area = reflectionTestDirectory();
      final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
      final markers = _Markers();
      final consent = TestAiConsentStore();
      var now = DateTime(2026, 12, 10);
      final sent = <String>[];
      Completer<http.Response>? delayedReply;
      Future<ManagedAppData> open(Directory dir) async =>
          (await ManagedAppData.testProductionStartup(
            directory: dir, markers: markers, consentStore: consent,
            now: () => now, generationPro: () => true,
            generationClient: () => MockClient((request) async {
              final kind = (jsonDecode(request.body) as Map)['kind'] as String;
              sent.add(kind);
              if (delayedReply case final reply?) return reply.future;
              return http.Response('{"comment":"Synthetic $kind reflection"}', 200);
            }),
          )).data!;

      List<int> dailyRows([String? secondMemo]) => ManagedAppData.encodeDaily([
        CsvLoader.header,
        ['2026/12/10', '65', ...List.filled(15, ''), 'Synthetic input'],
        if (secondMemo != null)
          ['2026/12/11', '66', ...List.filled(15, ''), secondMemo],
      ]);
      late ManagedAppData data;
      await tester.runAsync(() async {
        await initializeDateFormatting(language);
        data = await open(area);
        expect((await data.daily.saveDaily(
          (_) => dailyRows(),
          createIfMissing: true, nativeInputDate: '2026/12/10',
        )).committed, isTrue);
        now = DateTime(2026, 12, 11);
        expect((await data.daily.saveDaily(
          (_) => dailyRows('Synthetic second entry'),
          nativeInputDate: '2026/12/11',
        )).committed, isTrue);
      });

      var mount = 0;
      Future<void> show(Widget screen, Finder ready) async {
        await tester.runAsync(() => tester.pumpWidget(
          ManagedAppScope(
            key: ValueKey(mount++),
            data: data,
            child: MaterialApp(
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: screen,
            ),
          ),
        ));
        await pumpUntilVisible(tester, ready);
      }
      Future<void> tap(Finder button) async {
        await tester.ensureVisible(button);
        await tester.runAsync(() => tester.tap(button));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      await show(const AIPartnerScreen(), find.byType(AIPartnerScreen));
      expect(find.text(language == 'ja'
          ? '※ 週次：毎週月曜日に、前週のふりかえりを生成できます。'
          : 'You can generate a reflection on the previous week every Monday.'), findsOneWidget);
      expect(find.text(language == 'ja'
          ? '※ 月次：毎月1日に、前月のふりかえりを生成できます。'
          : 'You can generate a reflection on the previous month on the first day of each month.'), findsOneWidget);
      expect(find.text(language == 'ja'
          ? '初回のふりかえりは、条件を満たしていれば、後日でも履歴画面から生成できます。'
          : 'If eligible, you can also generate your first reflection later from the history screen.'), findsOneWidget);
      expect(find.textContaining('10:00'), findsNothing);

      final csv = (await tester.runAsync(data.loadDaily))!;
      final rows = csv.skip(1).map((row) => Map.fromIterables(csv.first, row)).toList();
      final graph = OneDayView(csvData: rows, selectedRow: rows.last);
      final memoHeading = find.text(language == 'ja' ? '🌱 今日のひとことメモ' : '🌱 Today’s note');
      await show(graph, memoHeading);
      expect(memoHeading, findsOneWidget);

      final input = ManualInputView(csvData: csv, selectedRow: null);
      final memo = find.byWidgetPredicate((widget) =>
          widget is TextField && widget.decoration?.hintText == t.memoPlaceholder);
      await show(input, memo);
      await tester.ensureVisible(memo);
      final limit = language == 'ja' ? 200 : 400;
      expect(tester.widget<TextField>(memo).maxLength, limit);
      await tester.enterText(memo, 'Synthetic memo');
      await tester.pump();
      expect(find.text('14/$limit'), findsOneWidget);
      expect(find.text('14 / ${limit}文字'), findsNothing);
      await tester.enterText(memo, List.filled(limit + 1, 'x').join());
      await tester.pump();
      expect(tester.widget<TextField>(memo).controller!.text.length, limit);
      await show(input, memo);
      await tester.pump();
      expect(tester.widget<TextField>(memo).controller!.text.length, limit);
      expect(sent, isEmpty);

      for (final weekly in [true, false]) {
        final kind = weekly ? 'weekly' : 'monthly';
        final tab = weekly ? 1 : 2;
        final label = weekly ? t.aiGenerateWeekly : t.aiGenerateMonthly;
        final button = find.widgetWithText(OutlinedButton, label).hitTestable();
        final text = 'Synthetic $kind reflection';
        final end = weekly ? '2026/12/13' : '2026/12/31';
        final summary = formatAiPeriodCoverage(t, (start: '2026/12/10', end: end, days: 2));
        final history = AiCommentHistoryScreen(initialTab: tab);

        now = weekly ? DateTime(2026, 12, 13) : DateTime(2026, 12, 31);
        await show(history, find.byType(TabBar));
        await tester.runAsync(() async {
          expect(await data.firstPeriodOffer(kind), isNull);
          await tester.pump();
        });
        expect(button, findsNothing);

        now = weekly ? DateTime(2026, 12, 14) : DateTime(2027, 1, 1);
        await show(history, button);
        expect(find.text(summary), findsOneWidget);

        now = weekly ? DateTime(2026, 12, 16) : DateTime(2027, 1, 4);
        await show(history, button);
        expect(find.text(summary), findsOneWidget);
        await tap(button);
        if (weekly) {
          await pumpUntilVisible(tester, find.text(t.aiConsentAgree));
          expect(sent, isEmpty);
          await tap(find.text(t.aiConsentAgree));
        } else {
          await pumpUntilVisible(tester, find.text(t.aiUse));
          expect(sent, ['weekly']);
          delayedReply = Completer<http.Response>();
          await tap(find.text(t.aiUse));
        }
        if (!weekly) {
          await tester.runAsync(() async {
            final elapsed = Stopwatch()..start();
            while (sent.length < 2 && elapsed.elapsed < const Duration(seconds: 3)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              await tester.pump();
            }
            expect(sent, ['weekly', 'monthly']);
            expect((await data.daily.saveDaily(
              (_) => dailyRows('Synthetic changed entry'),
              nativeInputDate: '2026/12/11',
            )).committed, isTrue);
            final reply = delayedReply!;
            delayedReply = null;
            reply.complete(http.Response('{"comment":"Synthetic stale result"}', 200));
          });
          final enabled = find.byWidgetPredicate((widget) =>
              widget is OutlinedButton && widget.onPressed != null &&
              widget.child is Text && (widget.child as Text).data == label).hitTestable();
          await pumpUntilVisible(tester, enabled);
          expect((await tester.runAsync(data.reader.read))?.savedComment(end, kind), isNull);
          expect(find.text('Synthetic stale result'), findsNothing);
          await tap(enabled);
        }
        await pumpUntilVisible(tester, find.text(text));
        expect(find.text(summary), findsOneWidget);
        expect(button, findsNothing);

        await show(const ReflectionSearchScreen(), find.byType(TextField));
        await tester.enterText(find.byType(TextField), text);
        await tester.runAsync(() => tester.testTextInput.receiveAction(TextInputAction.search));
        await pumpUntilVisible(tester, find.text(summary));

        await tester.runAsync(() async {
          data = await open(_restart(data.store.directory));
          expect(data.consent!.issueToken(), isNull);
        });
        await show(history, find.text(text));
        expect(find.text(summary), findsOneWidget);
        await tap(find.byIcon(Icons.delete_outline).hitTestable());
        await pumpUntilVisible(tester, find.text(t.aiDeleteCommentAction));
        await tap(find.text(t.aiDeleteCommentAction));
        await pumpUntilVisible(tester, find.text(t.aiDeleteCommentDone));
        expect(find.text(text), findsNothing);
        expect(find.text(summary), findsNothing);
        expect(button, findsNothing);

        await show(const ReflectionSearchScreen(), find.byType(TextField));
        await tester.enterText(find.byType(TextField), text);
        await tester.runAsync(() => tester.testTextInput.receiveAction(TextInputAction.search));
        await pumpUntilVisible(tester, find.text(t.reflectionSearchNoResultsTitle));
        expect(find.text(summary), findsNothing);
      }
      expect(sent, ['weekly', 'monthly', 'monthly']);
      final legacy = reflectionTestDirectory();
      _legacy(legacy);
      await tester.runAsync(() async {
        data = (await _open(legacy, _Markers(), clock: now)).data!;
      });
      await show(const AiCommentHistoryScreen(), find.text('synthetic'));
      expect(find.textContaining(t.aiPeriodRecordedDays(2)), findsNothing);
      await tap(find.byIcon(Icons.delete_outline).hitTestable());
      await pumpUntilVisible(tester, find.text(t.aiDeleteCommentAction));
      await tap(find.text(t.aiDeleteCommentAction));
      await pumpUntilVisible(tester, find.text(t.aiDeleteCommentDone));
      expect(find.text('synthetic'), findsNothing);
      expect(sent, hasLength(3));
      expect(documents, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final language in ['ja', 'en']) {
    test('E-7f first weekly and monthly $language preserve coverage across restart', () async {
      binding.platformDispatcher.localeTestValue = Locale(language);
      addTearDown(binding.platformDispatcher.clearLocaleTestValue);
      final area = reflectionTestDirectory();
      final markers = _Markers();
      final consentStore = TestAiConsentStore();
      var now = DateTime(2026, 12, 10);
      final payloads = <Map<String, dynamic>>[];
      Future<ManagedAppData> open(Directory directory) async =>
          (await ManagedAppData.testProductionStartup(
            directory: directory,
            markers: markers,
            consentStore: consentStore,
            now: () => now,
            generationPro: () => true,
            generationClient: () => MockClient((request) async {
              payloads.add(jsonDecode(utf8.decode(request.bodyBytes)) as Map<String, dynamic>);
              return http.Response('{"comment":"Synthetic period"}', 200);
            }),
          )).data!;
      final data = await open(area);
      await data.consent!.grant();
      await data.consent!.confirmUse(confirmed: true);
      final firstDay = ManagedAppData.encodeDaily([
        CsvLoader.header,
        ['2026/12/10', ...List.filled(16, '1'), 'Synthetic first day'],
      ]);
      Future<AiHistoryGenerationResult?> weekly() => data.withGeneration(
        (s) => s.ensureWeekly(DateTime(2026, 12, 13)),
      );
      Future<AiHistoryGenerationResult?> monthly() => data.withGeneration(
        (s) => s.ensureMonthly(DateTime(2026, 12, 31)),
      );
      now = DateTime(2026, 12, 13);
      expect((await weekly())?.newlyCommitted, isFalse);
      now = DateTime(2026, 12, 10);
      expect((await data.daily.saveDaily(
        (_) => firstDay, createIfMissing: true, nativeInputDate: '2026/12/10',
      )).committed, isTrue);
      now = DateTime(2026, 12, 13);
      expect((await weekly())?.newlyCommitted, isFalse);
      expect(payloads, isEmpty);
      now = DateTime(2026, 12, 14);
      final week = (start: '2026/12/10', end: '2026/12/13', days: 1);
      expect(await data.firstPeriodOffer('weekly'), week);
      expect((await data.planBackfill('weekly')).dates, isEmpty);
      expect(await data.backfill('weekly', [DateTime(2026, 12, 13)]), 0);
      expect(payloads, isEmpty);
      now = DateTime(2026, 12, 16);
      expect((await weekly())?.newlyCommitted, isTrue);
      expect((await weekly())?.status, AiHistoryGenerationStatus.existing);
      now = DateTime(2026, 12, 31);
      expect((await monthly())?.newlyCommitted, isFalse);
      expect(payloads, hasLength(1));
      now = DateTime(2027, 1, 1);
      final month = (start: '2026/12/10', end: '2026/12/31', days: 1);
      expect(await data.firstPeriodOffer('monthly'), month);
      now = DateTime(2027, 1, 4);
      expect((await monthly())?.newlyCommitted, isTrue);
      expect((await monthly())?.status, AiHistoryGenerationStatus.existing);
      expect(payloads.map((p) => p['kind']), ['weekly', 'monthly']);
      for (final (i, body) in payloads.indexed) {
        expect(body.keys.toSet(), {
          'requestSchemaVersion', 'requestId', 'kind', 'prompt', 'languageCode',
        });
        expect(body['requestSchemaVersion'], allOf(isA<int>(), 2));
        expect(body['languageCode'], language);
        final prefix = (body['prompt'] as String).split('\n\n').first;
        expect(prefix, contains('2026/12/10'));
        expect(prefix, contains(i == 0 ? '2026/12/13' : '2026/12/31'));
        expect(prefix, contains(language == 'ja' ? '記録日数：1日' : 'Recorded days: 1'));
        expect(prefix, contains(language == 'ja' ? '未記録日' : 'unrecorded days'));
        expect(body['prompt'], contains('Synthetic first day'));
      }
      final reopened = await open(_restart(area));
      expect(reopened.consent!.issueToken(), isNull);
      final view = await reopened.reader.read();
      expect(view.periodCoverage(week.end, 'weekly'), week);
      expect(view.periodCoverage(month.end, 'monthly'), month);
      expect(ReflectionRepository.managedAiRecords(view).map((r) => r.aiPeriodCoverage),
          unorderedEquals([week, month]));
      await initializeDateFormatting(language);
      expect(formatAiPeriodCoverage(lookupAppLocalizations(Locale(language)), week),
          contains(language == 'ja' ? '記録日数：1日' : 'Recorded days: 1'));
      expect(_file(area, DailyAiDeletionService.dailyFile).readAsBytesSync(), firstDay);
      expect(_file(area, AiHistoryStore.mainFile).readAsLinesSync().first,
          'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo');
      expect(await reopened.writer.commitMutation(
        const DeleteAiHistoryKey(date: '2026/12/13', type: 'weekly'),
      ), AiHistoryCommitStatus.committed);
      expect((await reopened.reader.read()).periodCoverage(week.end, 'weekly'), isNull);
      expect(await reopened.firstPeriodOffer('weekly'), isNull);
      expect(payloads, hasLength(2));
    });
  }

  test('E-7f filters imported entries and refuses a response after selected input changes', () async {
    final area = reflectionTestDirectory();
    var now = DateTime(2026, 12, 10);
    var pro = false;
    final sent = Completer<Map<String, dynamic>>();
    final response = Completer<http.Response>();
    final result = await ManagedAppData.testProductionStartup(
      directory: area, markers: _Markers(), consentStore: TestAiConsentStore(),
      now: () => now, generationPro: () => pro,
      generationClient: () => MockClient((request) {
        sent.complete(jsonDecode(utf8.decode(request.bodyBytes)) as Map<String, dynamic>);
        return response.future;
      }),
    );
    final data = result.data!;
    final imported = ['2026/12/11', ...List.filled(16, '1'), 'Excluded imported entry'];
    expect((await data.importDaily(ManagedAppData.encodeDaily([CsvLoader.header, imported]))).committed,
        isTrue);
    now = DateTime(2026, 12, 14);
    final end = DateTime(2026, 12, 13);
    expect(await data.firstPeriodOffer('weekly'), isNull);
    final weekKey = '2026/12/13';
    Future<void> native(String memo) async {
      expect((await data.daily.saveDaily(
        (old) => ManagedAppData.encodeDaily([
          CsvLoader.header, ...ManagedAppData.decodeDaily(old).skip(1)
              .where((r) => r.first != '2026/12/12'),
          ['2026/12/12', ...List.filled(16, '1'), memo],
        ]),
        nativeInputDate: '2026/12/12',
      )).committed, isTrue);
    }
    await native('Included native entry');
    expect((await data.firstPeriodOffer('weekly'))?.days, 1);
    expect(await data.withGeneration((s) => s.ensureWeekly(end)), isNull);
    pro = true;
    expect((await data.withGeneration((s) => s.ensureWeekly(end)))?.status,
        AiHistoryGenerationStatus.consentBlocked);
    expect(sent.isCompleted, isFalse);
    await data.consent!.grant();
    await data.consent!.confirmUse(confirmed: true);
    final pending = data.withGeneration((s) => s.ensureWeekly(end));
    final prompt = (await sent.future.timeout(const Duration(seconds: 5)))['prompt'];
    expect(prompt, contains('Included native entry'));
    expect(prompt, isNot(contains('Excluded imported entry')));
    await native('Changed native entry');
    response.complete(http.Response('{"comment":"Stale reply"}', 200));
    expect((await pending)?.newlyCommitted, isFalse);
    expect((await data.reader.read()).savedComment(weekKey, 'weekly'), isNull);
  });

  test(
    'production sequence claims legacy area, preserves both CSVs and backups, and grants no permission',
    () async {
      final area = reflectionTestDirectory();
      _legacy(area);
      _file(area, 'favorite_words.csv').writeAsStringSync(
        'createdAt,date,text\n2024-03-01T08:00:00,2024/03/01,Synthetic favorite\n',
      );
      final consent = TestAiConsentStore();
      final prior = AiConsentService.forTesting(consent);
      await prior.grant();
      await prior.confirmUse(confirmed: true);
      expect(prior.issueToken(), isNotNull);

      final calls = <String>[];
      final messenger = binding.defaultBinaryMessenger;
      const channels = [
        MethodChannel('plugins.flutter.io/path_provider'),
        MethodChannel('plugins.flutter.io/shared_preferences'),
        MethodChannel('plugins.flutter.io/in_app_purchase'),
        MethodChannel('awesome_notifications'),
      ];
      for (final channel in channels) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add('${channel.name}:${call.method}');
          throw StateError('Unexpected platform call');
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final before = {
        for (final file in area.listSync().whereType<File>())
          file.path: (file.readAsBytesSync(), file.lastModifiedSync()),
      };
      final markers = _Markers();
      final result = await http.runWithClient(
        () => _open(area, markers, consent: consent),
        () => MockClient((_) async {
          calls.add('HTTP');
          throw StateError('Unexpected startup HTTP');
        }),
      );
      expect(result.readiness, ManagedStartupReadiness.ready);
      expect(result.origin, ManagedInstallationOrigin.existing);
      expect(result.dailyState, ManagedDailyFileState.records);
      expect(result.historyBefore?.status, AiHistoryStatus.legacy);
      expect(result.historyAfter?.status, AiHistoryStatus.managed);
      expect(result.inputEvidence, AiInputEvidenceStatus.absent);
      expect(result.data!.platformAccess, ManagedPlatformAccess.isolated);
      expect(
        identical(result.data!.writer.store, result.data!.reader.store),
        isTrue,
      );
      expect(result.data!.consent!.issueToken(), isNull);
      expect(
        result.data!.consent!.snapshot.availability,
        AiConsentAvailability.confirmationRequired,
      );
      expect(await result.data!.start(), isTrue);
      expect(await result.data!.start(), isTrue);
      expect(await LegacyDataBoundary.managed(area), isTrue);
      await expectLater(
        LegacyDataBoundary.requireLegacy(directory: area),
        throwsA(isA<FileSystemException>()),
      );
      for (final entry in before.entries) {
        final file = File(entry.key);
        expect(file.readAsBytesSync(), entry.value.$1);
        expect(file.lastModifiedSync(), entry.value.$2);
      }
      final view = await result.data!.reader.read();
      expect(view.savedComment('2024/03/01', 'daily'), 'synthetic');
      expect(view.savedComment('2024/03/02', 'daily'), isNull);
      expect(
        view.classifyKey('2024/03/02', 'daily'),
        AiHistoryKeyStatus.legacyBackupOnly,
      );
      expect(calls, isEmpty);

      final restarted = _restart(area);
      final stateBefore =
          _file(restarted, AiHistoryStore.stateFile).readAsBytesSync();
      final next = await _open(
        restarted,
        markers,
        consent: consent,
        clock: DateTime(2024, 6, 1),
      );
      expect(next.historyBefore?.status, AiHistoryStatus.managed);
      expect(next.historyAfter?.generation, result.historyAfter?.generation);
      expect(next.data!.consent!.issueToken(), isNull);
      expect(
        (await next.data!.reader.read()).savedComment('2024/03/01', 'daily'),
        'synthetic',
      );
      for (final entry in before.entries) {
        final originalName = Uri.file(entry.key).pathSegments.last;
        expect(
          _file(restarted, originalName).readAsBytesSync(),
          entry.value.$1,
        );
      }
      expect(
        _file(restarted, AiHistoryStore.stateFile).readAsBytesSync(),
        stateBefore,
      );
    },
  );

  for (final trusted in [false, true]) {
    test('empty area, trusted fresh evidence: $trusted', () async {
      final area = reflectionTestDirectory();
      final result = await _open(area, _Markers(), fresh: trusted);
      expect(result.readiness, ManagedStartupReadiness.ready);
      expect(
        result.origin,
        trusted
            ? ManagedInstallationOrigin.verifiedFresh
            : ManagedInstallationOrigin.undetermined,
      );
      expect(result.dailyState, ManagedDailyFileState.missing);
      final state =
          jsonDecode(_file(area, AiHistoryStore.stateFile).readAsStringSync())
              as Map;
      expect(state['schemaVersion'], 2);
      expect(
        _file(area, DailyAiDeletionService.dailyFile).existsSync(),
        isFalse,
      );
      final data = result.data!;
      expect(
        (await data.daily.saveDaily(
          (_) => ManagedAppData.encodeDaily([
            CsvLoader.header,
            ['2024/04/01', ...List.filled(17, '')],
          ]),
          createIfMissing: true,
          nativeInputDate: '2024/04/01',
        )).committed,
        isTrue,
      );
      expect(
        await data.generationEligibility('2024/04/01', 'daily'),
        AiGenerationEligibility.allowed,
      );
    });
  }

  for (final language in ['ja', 'en']) {
    test(
      'E-7e first native day generates exactly once in $language after reopening',
      () async {
        binding.platformDispatcher.localeTestValue = Locale(language);
        addTearDown(binding.platformDispatcher.clearLocaleTestValue);
        final area = reflectionTestDirectory();
        final markers = _Markers();
        final store = TestAiConsentStore();
        final now = DateTime(2026, 12, 10);
        const day = '2026/12/10';
        var pro = false;
        var posts = 0;
        Future<ManagedStartupResult> open(Directory directory) =>
            ManagedAppData.testProductionStartup(
              directory: directory,
              markers: markers,
              consentStore: store,
              now: () => now,
              generationPro: () => pro,
              generationClient:
                  () => MockClient((request) async {
                    posts++;
                    final body = jsonDecode(request.body) as Map;
                    expect(body['requestSchemaVersion'], 2);
                    expect(body['kind'], 'daily');
                    expect(body['languageCode'], language);
                    return http.Response('{"comment":"Synthetic reply"}', 200);
                  }),
            );
        final first = await open(area);
        final original = first.data!;
        expect(first.origin, ManagedInstallationOrigin.undetermined);
        expect(
          await original.generationEligibility(day, 'daily'),
          AiGenerationEligibility.held,
        );
        expect(
          await original.withGeneration((s) => s.ensureDaily(now)),
          isNull,
        );
        expect(
          (await original.daily.saveDaily(
            (_) => ManagedAppData.encodeDaily([
              CsvLoader.header,
              [day, ...List.filled(16, '1'), 'Synthetic memo'],
            ]),
            createIfMissing: true,
            nativeInputDate: day,
          )).committed,
          isTrue,
        );
        expect(
          await original.generationEligibility(day, 'daily'),
          AiGenerationEligibility.allowed,
        );

        final reopened = (await open(_restart(area))).data!;
        expect(
          await reopened.generationEligibility(day, 'daily'),
          AiGenerationEligibility.allowed,
        );
        expect(reopened.consent!.issueToken(), isNull);
        pro = true;
        expect(
          (await reopened.withGeneration((s) => s.ensureDaily(now)))?.status,
          AiHistoryGenerationStatus.consentBlocked,
        );
        expect(posts, 0);
        await reopened.consent!.grant();
        await reopened.consent!.confirmUse(confirmed: true);
        final firstReply = await reopened.withGeneration(
          (s) => s.ensureDaily(now),
        );
        expect(firstReply?.newlyCommitted, isTrue);
        expect(
          (await reopened.withGeneration((s) => s.ensureDaily(now)))?.status,
          AiHistoryGenerationStatus.existing,
        );
        expect(posts, 1);
      },
    );
  }

  for (final scenario in [
    'edit',
    'delete',
    'lost witness',
    'import',
    'migration',
    'backup',
  ]) {
    test('E-7e first-day proof is not minted again after $scenario', () async {
      final area = reflectionTestDirectory();
      if (scenario == 'migration') _legacy(area);
      if (scenario == 'backup') {
        _file(area, AiHistoryStore.backupFile).writeAsStringSync(
          'date,type,comment\n2026/12/10,daily,synthetic backup only\n',
        );
      }
      final date = DateTime(2026, 12, 10);
      const day = '2026/12/10';
      final data = (await _open(area, _Markers(), clock: date)).data!;
      final bytes = ManagedAppData.encodeDaily([
        CsvLoader.header,
        [day, ...List.filled(16, ''), 'Synthetic memo'],
      ]);
      Future<void> save({bool native = true}) async {
        expect(
          (await data.daily.saveDaily(
            (_) => bytes,
            createIfMissing: true,
            nativeInputDate: native ? day : null,
          )).committed,
          isTrue,
        );
      }

      if (scenario == 'lost witness') {
        _file(area, 'ai_comment_log_input_evidence_first_day').deleteSync();
      }
      if (scenario == 'import') {
        expect((await data.importDaily(bytes)).committed, isTrue);
      } else {
        await save();
      }
      if (scenario == 'delete') {
        expect(
          await data.writer.commitMutation(
            const DeleteAiHistoryKey(date: day, type: 'daily'),
          ),
          AiHistoryCommitStatus.committed,
        );
        expect(
          (await data.daily.saveDaily(
            (_) => ManagedAppData.encodeDaily([CsvLoader.header]),
          )).committed,
          isTrue,
        );
      }
      if (scenario == 'edit' || scenario == 'delete' || scenario == 'import') {
        await save();
      }
      expect(
        await data.generationEligibility(day, 'daily'),
        isNot(AiGenerationEligibility.allowed),
      );
      if (scenario == 'delete') {
        // An empty replacement area with no independent witness models loss
        // of all past evidence. It cannot be distinguished from first use.
        final erased = await _open(
          reflectionTestDirectory(),
          _Markers(),
          clock: date,
        );
        expect(erased.origin, ManagedInstallationOrigin.undetermined);
        expect(
          (await erased.data!.daily.saveDaily(
            (_) => bytes,
            createIfMissing: true,
            nativeInputDate: day,
          )).committed,
          isTrue,
        );
        expect(
          await erased.data!.generationEligibility(day, 'daily'),
          AiGenerationEligibility.allowed,
        );
      }
      if (scenario != 'backup') {
        expect(
          await data.generationEligibility('2026/12/13', 'weekly'),
          AiGenerationEligibility.held,
        );
        expect(
          await data.generationEligibility('2026/12/31', 'monthly'),
          AiGenerationEligibility.held,
        );
      }
    });
  }

  test('E-7e editing first-day input while HTTP waits blocks saved AI', () async {
    final area = reflectionTestDirectory();
    final date = DateTime(2026, 12, 10);
    const day = '2026/12/10';
    final started = Completer<void>();
    final reply = Completer<http.Response>();
    final result = await ManagedAppData.testProductionStartup(
      directory: area,
      markers: _Markers(),
      consentStore: TestAiConsentStore(),
      now: () => date,
      generationPro: () => true,
      generationClient: () => MockClient((_) {
        started.complete();
        return reply.future;
      }),
    );
    final data = result.data!;
    Future<void> save(String memo) async {
      expect((await data.daily.saveDaily(
        (_) => ManagedAppData.encodeDaily([
          CsvLoader.header,
          [day, ...List.filled(16, '1'), memo],
        ]),
        createIfMissing: true,
        nativeInputDate: day,
      )).committed, isTrue);
    }

    await save('Synthetic first memo');
    await data.consent!.grant();
    await data.consent!.confirmUse(confirmed: true);
    final pending = data.withGeneration((s) => s.ensureDaily(date));
    await started.future.timeout(const Duration(seconds: 5));
    await save('Synthetic edited memo');
    reply.complete(http.Response('{"comment":"Late synthetic reply"}', 200));
    expect((await pending)?.newlyCommitted, isFalse);
    expect((await data.reader.read()).savedComment(day, 'daily'), isNull);
    expect((await data.loadDaily()).last.last, 'Synthetic edited memo');
  });

  test(
    'header-only CSVs are healthy; an external fresh claim does not override them',
    () async {
      final area = reflectionTestDirectory();
      final daily = _file(area, DailyAiDeletionService.dailyFile)
        ..writeAsBytesSync(_daily(empty: true));
      final ai = _file(area, AiHistoryStore.mainFile)
        ..writeAsStringSync('date,type,comment\n');
      final result = await _open(area, _Markers(), fresh: true);
      expect(result.origin, ManagedInstallationOrigin.existing);
      expect(result.dailyState, ManagedDailyFileState.empty);
      expect(result.readiness, ManagedStartupReadiness.ready);
      expect((await result.data!.reader.read()).rows, isEmpty);
      expect(daily.readAsBytesSync(), _daily(empty: true));
      expect(ai.readAsStringSync(), 'date,type,comment\n');
    },
  );

  for (final issue in [
    'corrupt AI',
    'lost state',
    'marker unavailable',
    'missing AI',
    'future AI',
    'input evidence',
  ]) {
    test(
      '$issue blocks AI startup without switching to the legacy writer',
      () async {
        var area = reflectionTestDirectory();
        final markers = _Markers();
        _legacy(area);
        switch (issue) {
          case 'corrupt AI':
            _file(
              area,
              AiHistoryStore.mainFile,
            ).writeAsStringSync('malformed AI');
          case 'missing AI':
            _file(area, AiHistoryStore.mainFile).deleteSync();
          case 'marker unavailable':
            markers.readFails = true;
          case 'future AI':
            _file(area, AiHistoryStore.mainFile).writeAsStringSync(
              'date,type,comment\n2099/01/01,daily,synthetic\n',
            );
          default:
            expect(
              (await _open(area, markers)).readiness,
              ManagedStartupReadiness.ready,
            );
            area = _restart(area);
            if (issue == 'lost state') {
              _file(area, AiHistoryStore.stateFile).deleteSync();
            } else {
              _file(
                area,
                'ai_comment_log_input_evidence.json',
              ).writeAsStringSync('unverified');
            }
        }
        final result = await _open(area, markers);
        expect(result.readiness, ManagedStartupReadiness.aiUnavailable);
        expect(result.dailyState, ManagedDailyFileState.records);
        final data = result.data!;
        expect(data.consent!.issueToken(), isNull);
        expect(await data.start(), isFalse);
        expect(await data.daily.updateDaily((bytes) => bytes), isTrue);
        expect(await LegacyDataBoundary.managed(area), isTrue);
        expect(
          _file(area, AiHistoryStore.backupFile).readAsStringSync(),
          _backupAi,
        );
        expect(
          await data.withGeneration(
            (_) => throw StateError('AI must stay stopped'),
          ),
          isNull,
        );
      },
    );
  }

  test(
    'corrupt or missing daily data with backup is not overwritten',
    () async {
      for (final corrupt in [true, false]) {
        final area = reflectionTestDirectory();
        _legacy(area);
        final daily = _file(area, DailyAiDeletionService.dailyFile);
        if (corrupt) {
          daily.writeAsStringSync('malformed daily');
        } else {
          daily.deleteSync();
        }
        final result = await _open(area, _Markers());
        expect(result.readiness, ManagedStartupReadiness.dailyUnavailable);
        expect(
          result.dailyState,
          corrupt
              ? ManagedDailyFileState.invalid
              : ManagedDailyFileState.missing,
        );
        expect(
          (await result.data!.daily.saveDaily(
            (_) => _daily(),
            createIfMissing: true,
          )).committed,
          isFalse,
        );
        expect(daily.existsSync(), corrupt);
        if (corrupt) expect(daily.readAsStringSync(), 'malformed daily');
        expect(
          _file(area, DailyAiDeletionService.dailyBackup).readAsBytesSync(),
          _daily(),
        );
        expect(_file(area, AiHistoryStore.stateFile).existsSync(), isFalse);
        expect(await LegacyDataBoundary.managed(area), isTrue);
      }
    },
  );

  test(
    'interrupted deletion recovers on a new owner without sending or exposing deleted text',
    () async {
      final area = reflectionTestDirectory();
      final markers = _Markers();
      _legacy(area);
      final first = await _open(area, markers);
      expect(first.readiness, ManagedStartupReadiness.ready);
      markers.writeFails = true;
      expect(
        await first.data!.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/03/01', type: 'daily'),
        ),
        AiHistoryCommitStatus.recoveryRequired,
      );
      final restarted = _restart(area);
      markers.writeFails = false;
      final recovered = await _open(restarted, markers);
      expect(recovered.historyBefore?.status, AiHistoryStatus.pendingOperation);
      expect(recovered.readiness, ManagedStartupReadiness.ready);
      expect(recovered.data!.consent!.issueToken(), isNull);
      final view = await recovered.data!.reader.read();
      expect(
        view.classifyKey('2024/03/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        _file(restarted, AiHistoryStore.backupFile).readAsStringSync(),
        _backupAi,
      );
    },
  );

  for (final readback in [false, true]) {
    test(
      'initial witness failure can be recovered by a new owner (readback=$readback)',
      () async {
        final area = reflectionTestDirectory();
        _legacy(area);
        final markers =
            _Markers()
              ..writeFails = !readback
              ..failReadback = readback;
        final failed = await _open(area, markers);
        expect(failed.readiness, ManagedStartupReadiness.aiUnavailable);
        expect(failed.historyAfter?.status, AiHistoryStatus.pendingOperation);
        expect(_file(area, AiHistoryStore.mainFile).readAsStringSync(), _oldAi);
        expect(await LegacyDataBoundary.managed(area), isTrue);
        final restarted = _restart(area);
        markers.writeFails = false;
        markers.failReadback = false;
        final recovered = await _open(restarted, markers);
        expect(
          recovered.historyBefore?.status,
          AiHistoryStatus.pendingOperation,
        );
        expect(recovered.readiness, ManagedStartupReadiness.ready);
        expect(recovered.historyAfter?.generation, 1);
        expect(recovered.data!.consent!.issueToken(), isNull);
        expect(
          _file(restarted, AiHistoryStore.mainFile).readAsStringSync(),
          _oldAi,
        );
        expect(
          _file(restarted, AiHistoryStore.backupFile).readAsStringSync(),
          _backupAi,
        );
      },
    );
  }

  test(
    'schema 1 handoff preserves deletion evidence during schema 2 upgrade',
    () async {
      final legacyArea = reflectionTestDirectory();
      _legacy(legacyArea);
      final markers = _Markers();
      final previous = AiHistoryWriter(AiHistoryStore(legacyArea), markers);
      expect(await previous.initialize(), AiHistoryCommitStatus.committed);
      expect(
        await previous.commitMutation(
          const DeleteAiHistoryKey(date: '2024/03/01', type: 'daily'),
        ),
        AiHistoryCommitStatus.committed,
      );
      final oldMarker = markers.marker!;
      final oldState = _file(legacyArea, AiHistoryStore.stateFile);
      expect(jsonDecode(oldState.readAsStringSync())['schemaVersion'], 1);
      final area = _restart(legacyArea);
      final csv = _file(area, AiHistoryStore.mainFile).readAsBytesSync();
      final backup = _file(area, AiHistoryStore.backupFile).readAsBytesSync();
      final priorConsent = TestAiConsentStore();
      await AiConsentService.forTesting(priorConsent).grant();
      final next = await _open(area, markers, consent: priorConsent);

      expect(next.readiness, ManagedStartupReadiness.ready);
      expect(markers.marker!.managementId, oldMarker.managementId);
      expect(markers.marker!.generation, oldMarker.generation + 1);
      expect(markers.marker!.stateDigest, isNotNull);
      final state = _file(area, AiHistoryStore.stateFile).readAsBytesSync();
      expect(jsonDecode(utf8.decode(state))['schemaVersion'], 2);
      expect(_file(area, AiHistoryStore.mainFile).readAsBytesSync(), csv);
      expect(_file(area, AiHistoryStore.backupFile).readAsBytesSync(), backup);

      final restarted = _restart(area);
      final reopened = await _open(
        restarted,
        markers,
        consent: priorConsent,
        clock: DateTime.utc(2024, 3, 30),
      );
      expect(reopened.readiness, ManagedStartupReadiness.ready);
      expect(
        _file(restarted, AiHistoryStore.stateFile).readAsBytesSync(),
        state,
      );
      final data = reopened.data!;
      expect(data.consent!.issueToken(), isNull);
      expect(
        (await data.reader.read()).classifyKey('2024/03/01', 'daily'),
        AiHistoryKeyStatus.deleted,
      );
      expect(
        await data.generationEligibility('2024/03/01', 'daily'),
        isNot(AiGenerationEligibility.allowed),
      );
    },
  );

  for (final issue in [
    'unknown schema',
    'unknown operation',
    'wrong ID',
    'wrong generation',
    'older coherent CSV and state',
  ]) {
    test(
      'production startup refuses $issue with no network or file replacement',
      () async {
        final source = reflectionTestDirectory();
        _legacy(source);
        final markers = _Markers();
        final active = await _open(source, markers);
        expect(active.readiness, ManagedStartupReadiness.ready);
        final prior = _restart(source);
        markers.writeFails = issue == 'unknown operation';
        final deletion = await active.data!.writer.commitMutation(
          const DeleteAiHistoryKey(date: '2024/03/01', type: 'daily'),
        );
        expect(
          deletion,
          markers.writeFails
              ? AiHistoryCommitStatus.recoveryRequired
              : AiHistoryCommitStatus.committed,
        );
        markers.writeFails = false;
        final area =
            issue == 'older coherent CSV and state' ? prior : _restart(source);
        final marker = markers.marker!;
        switch (issue) {
          case 'unknown schema':
            final state = _file(area, AiHistoryStore.stateFile);
            final json = jsonDecode(state.readAsStringSync()) as Map;
            state.writeAsStringSync(jsonEncode(json..['schemaVersion'] = 99));
          case 'unknown operation':
            final pending = _file(area, AiHistoryStore.pendingFile);
            final json = jsonDecode(pending.readAsStringSync()) as Map;
            pending.writeAsStringSync(
              jsonEncode(json..['operation'] = 'unknown-operation'),
            );
          case 'wrong ID':
            markers.marker = AiHistoryMarker(
              managementId: '00000000000000000000000000000000',
              generation: marker.generation,
              policyDigest: marker.policyDigest,
              stateDigest: marker.stateDigest,
            );
          case 'wrong generation':
            markers.marker = AiHistoryMarker(
              managementId: marker.managementId,
              generation: marker.generation - 1,
              policyDigest: marker.policyDigest,
              stateDigest: marker.stateDigest,
            );
        }
        Map<String, List<int>> files() => {
          for (final file in area.listSync().whereType<File>())
            file.path: file.readAsBytesSync(),
        };
        final before = files();
        final consent = TestAiConsentStore();
        await AiConsentService.forTesting(consent).grant();
        var requests = 0;
        final result = await http.runWithClient(
          () => _open(area, markers, consent: consent),
          () => MockClient((_) async {
            requests++;
            throw StateError('Recovery must not send HTTP');
          }),
        );
        expect(result.readiness, ManagedStartupReadiness.aiUnavailable);
        final data = result.data!;
        expect(data.consent!.issueToken(), isNull);
        expect((await data.reader.read()).available, isFalse);
        expect(await data.loadDaily(), ManagedAppData.decodeDaily(_daily()));
        expect(await LegacyDataBoundary.managed(area), isTrue);
        expect(files(), before);
        expect(requests, 0);
      },
    );
  }

  test('production-sequence fixture refuses a second owner', () async {
    final area = reflectionTestDirectory();
    final first = await _open(area, _Markers());
    expect(first.readiness, ManagedStartupReadiness.ready);
    final second = await _open(area, _Markers());
    expect(second.readiness, ManagedStartupReadiness.dailyUnavailable);
    expect(second.data, isNull);
    expect(await LegacyDataBoundary.managed(area), isTrue);
  });

  for (final language in ['ja', 'en']) {
    testWidgets(
      'verified managed materials, payload and saves for all periods in $language',
      (tester) async {
        final area = reflectionTestDirectory();
        final documents = mockDocumentsDirectory(
          tester,
          reflectionTestDirectory(),
        );
        tester.binding.platformDispatcher.localeTestValue = Locale(language);
        addTearDown(tester.binding.platformDispatcher.clearLocaleTestValue);
        final payloads = <Map<String, dynamic>>[];
        final diagnostics = <String>[];
        final failedKinds = <String>[];
        var failPeriodTransport = false;
        Completer<http.Response>? delayedPeriodReply;
        var delayedPeriodPosts = 0;
        const name = 'PrivateNameFixture';
        final memo = language == 'ja' ? '静かな合成メモ' : 'Synthetic private memo';
        var clock = DateTime(2024, 12, 31);
        await tester.runAsync(
          () => runZoned(
            () async {
              final startup = await ManagedAppData.testProductionStartup(
                directory: area,
                markers: _Markers(),
                consentStore: TestAiConsentStore(),
                now: () => clock,
                verifiedFreshInstallation: true,
                generationPro: () => true,
                localName: () async => name,
                generationClient:
                    () => MockClient((request) async {
                      final body =
                          jsonDecode(utf8.decode(request.bodyBytes))
                              as Map<String, dynamic>;
                      if (delayedPeriodReply case final reply?) {
                        delayedPeriodPosts++;
                        return reply.future;
                      }
                      if (failPeriodTransport) {
                        failedKinds.add(body['kind'] as String);
                        throw http.ClientException(
                          'synthetic connection failure',
                        );
                      }
                      payloads.add(body);
                      return http.Response(
                        jsonEncode({
                          'comment':
                              language == 'ja' ? 'ゆっくり進みましょう。' : 'A calm day.',
                        }),
                        200,
                        headers: {
                          'content-type': 'application/json; charset=utf-8',
                        },
                      );
                    }),
              );
              final data = startup.data!;
              final daily = data.daily;
              clock = DateTime(2025, 2, 3, 11);
              final rows = <List<String>>[CsvLoader.header];
              for (final date in ['2025/01/31', '2025/02/02', '2025/02/03']) {
                final row = List.filled(18, '');
                row[0] = date;
                row[1] = '63';
                row[4] = '75';
                row[17] = memo;
                rows.add(row);
                expect(
                  (await daily.saveDaily(
                    (_) => ManagedAppData.encodeDaily(rows),
                    createIfMissing: true,
                    nativeInputDate: date,
                  )).committed,
                  isTrue,
                );
              }

              expect(
                (await data.withGeneration(
                  (s) => s.ensureDaily(clock),
                ))!.status,
                AiHistoryGenerationStatus.consentBlocked,
              );
              expect(payloads, isEmpty);
              final consent = data.consent!;
              await consent.grant();
              await consent.confirmUse(confirmed: true);
              expect(consent.issueToken(), isNotNull);
              failPeriodTransport = true;
              for (final operation in <
                Future<AiHistoryGenerationResult> Function(
                  AiHistoryGenerationService,
                )
              >[
                (s) => s.ensureWeekly(clock),
                (s) => s.ensureMonthly(DateTime(2025, 1, 31)),
              ]) {
                final failure = (await data.withGeneration(operation))!;
                expect(
                  failure.communicationFailure,
                  isA<AiCommunicationNetworkError>(),
                );
                expect(failure.newlyCommitted, isFalse);
              }
              expect(failedKinds, ['weekly', 'monthly']);
              failPeriodTransport = false;
              final historyFile = _file(area, AiHistoryStore.mainFile);
              final dailyFile = _file(area, DailyAiDeletionService.dailyFile);
              final historyBefore = historyFile.readAsBytesSync();
              final dailyBefore = dailyFile.readAsBytesSync();
              for (final operation in <
                Future<AiHistoryGenerationResult> Function(
                  AiHistoryGenerationService,
                )
              >[
                (s) => s.ensureWeekly(clock),
                (s) => s.ensureMonthly(DateTime(2025, 1, 31)),
              ]) {
                final reply = Completer<http.Response>();
                delayedPeriodReply = reply;
                var deadlineTimers = 0;
                final timeout = await runZoned(
                  () => data.withGeneration(operation),
                  zoneSpecification: ZoneSpecification(
                    createTimer: (self, parent, zone, duration, callback) {
                      if (duration == const Duration(seconds: 12)) {
                        deadlineTimers++;
                        return parent.createTimer(
                          zone,
                          Duration.zero,
                          callback,
                        );
                      }
                      return parent.createTimer(zone, duration, callback);
                    },
                  ),
                );
                expect(deadlineTimers, 1);
                expect(
                  timeout!.communicationFailure,
                  isA<AiCommunicationTimeout>(),
                );
                expect(timeout.newlyCommitted, isFalse);
                reply.complete(
                  http.Response('{"comment":"Late synthetic reply"}', 200),
                );
                await Future<void>.delayed(Duration.zero);
                expect(historyFile.readAsBytesSync(), historyBefore);
                expect(dailyFile.readAsBytesSync(), dailyBefore);
              }
              expect(delayedPeriodPosts, 2);
              delayedPeriodReply = null;
              for (final operation in <
                Future<AiHistoryGenerationResult> Function(
                  AiHistoryGenerationService,
                )
              >[
                (s) => s.ensureDaily(clock),
                (s) => s.ensureWeekly(clock),
                (s) => s.ensureMonthly(DateTime(2025, 1, 31)),
              ]) {
                final result = (await data.withGeneration(operation))!;
                expect(
                  result.newlyCommitted,
                  isTrue,
                  reason:
                      '${result.status} ${result.communicationFailure.runtimeType}',
                );
                expect(result.comment, contains(name));
                expect(
                  (await data.withGeneration(operation))!.status,
                  AiHistoryGenerationStatus.existing,
                );
              }
              expect(
                await data.writer.prepareReplacement('2025/02/03', 'daily'),
                isNull,
              );
              expect(
                await data.writer.commitMutation(
                  AppendAiHistoryRow({
                    'date': '2025/02/01',
                    'type': 'daily',
                    'comment': 'unproved',
                  }),
                ),
                AiHistoryCommitStatus.blocked,
              );
              expect(
                await data.writer.commitMutation(
                  const DeleteAiHistoryKey(date: '2025/02/03', type: 'daily'),
                ),
                AiHistoryCommitStatus.committed,
              );
              expect(
                (await data.withGeneration(
                  (s) => s.ensureDaily(clock),
                ))!.newlyCommitted,
                isFalse,
              );
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => diagnostics.add(line),
            ),
          ),
        );
        expect(payloads.map((body) => body['kind']), [
          'daily',
          'weekly',
          'monthly',
        ]);
        for (final body in payloads) {
          expect(body['requestSchemaVersion'], allOf(isA<int>(), 2));
          if (body['kind'] == 'daily') {
            expect(body['aiPolicyVersion'], allOf(isA<int>(), 2));
          }
          expect(body.keys.toSet(), {
            'requestSchemaVersion',
            'requestId',
            'kind',
            'prompt',
            'languageCode',
            if (body['kind'] == 'daily') 'aiPolicyVersion',
          });
          expect(body['languageCode'], language);
          expect(body['prompt'], contains(memo));
          expect(jsonEncode(body), isNot(contains(name)));
        }
        expect(diagnostics.join('\n'), isNot(contains(memo)));
        expect(diagnostics.join('\n'), isNot(contains(name)));
        expect(documents, isEmpty);
      },
    );
  }

  test(
    'managed transport failures and a delayed reply cannot create a saved comment',
    () async {
      final area = reflectionTestDirectory();
      final clock = DateTime(2025, 2, 3, 11);
      late Future<http.Response> Function(http.Request) respond;
      final result = await ManagedAppData.testProductionStartup(
        directory: area,
        markers: _Markers(),
        consentStore: TestAiConsentStore(),
        now: () => clock,
        verifiedFreshInstallation: true,
        generationPro: () => true,
        generationClient: () => MockClient((request) => respond(request)),
      );
      final data = result.data!;
      const day = '2025/02/03';
      final rows = [
        CsvLoader.header,
        [day, '65', ...List.filled(16, '')],
      ];
      Future<void> save() async {
        expect(
          (await data.daily.saveDaily(
            (_) => ManagedAppData.encodeDaily(rows),
            createIfMissing: true,
            nativeInputDate: day,
          )).committed,
          isTrue,
        );
      }

      await save();
      final owner = data.consent!;
      await owner.grant();
      await owner.confirmUse(confirmed: true);
      Future<AiHistoryGenerationResult> ensure() async =>
          (await data.withGeneration((service) => service.ensureDaily(clock)))!;
      final committedRecord =
          _file(area, DailyAiDeletionService.dailyFile).readAsBytesSync();
      final previousHistory =
          _file(area, AiHistoryStore.mainFile).readAsBytesSync();
      final permission = owner.snapshot;
      for (final (body, status, failure) in [
        (
          '{"error":"openai_failed","status":429}',
          500,
          AiCommunicationHttpError,
        ),
        (
          '{"error":"ai_temporarily_unavailable"}',
          503,
          AiCommunicationHttpError,
        ),
        ('{"error":"upstream_timeout"}', 504, AiCommunicationHttpError),
        ('not JSON', 504, AiCommunicationHttpError),
        ('not JSON', 200, AiCommunicationInvalidResponse),
        ('{"comment":" "}', 200, AiCommunicationEmptyComment),
      ]) {
        var sent = 0;
        respond = (_) async {
          sent++;
          return http.Response(body, status);
        };
        final outcome = await ensure();
        expect(sent, 1);
        expect(outcome.communicationFailure.runtimeType, failure);
        if (outcome.communicationFailure case AiCommunicationHttpError(
          :final statusCode,
        )) {
          expect(statusCode, status);
        }
        expect(
          _file(area, DailyAiDeletionService.dailyFile).readAsBytesSync(),
          committedRecord,
        );
        expect(
          _file(area, AiHistoryStore.mainFile).readAsBytesSync(),
          previousHistory,
        );
        expect(owner.snapshot, permission);
        expect(outcome.newlyCommitted, isFalse);
        expect((await data.reader.read()).savedComment(day, 'daily'), isNull);
      }

      final sent = Completer<void>();
      final response = Completer<http.Response>();
      respond = (_) {
        sent.complete();
        return response.future;
      };
      final pending = ensure();
      await sent.future.timeout(const Duration(seconds: 5));
      await save();
      response.complete(http.Response('{"comment":"stale output"}', 200));
      expect((await pending).newlyCommitted, isFalse);
      expect((await data.reader.read()).savedComment(day, 'daily'), isNull);
      expect((await data.loadDaily()).last, rows.last);

      rows.last[17] = List.filled(40000, '記').join();
      await save();
      final dailyFile = _file(area, DailyAiDeletionService.dailyFile);
      final oversizedRecord = dailyFile.readAsBytesSync();
      var oversizedSends = 0;
      respond = (_) async {
        oversizedSends++;
        throw StateError('Oversized requests must stay local');
      };
      final oversized = await ensure();
      expect(
        oversized.communicationFailure,
        isA<AiCommunicationRequestTooLarge>(),
      );
      expect(oversized.newlyCommitted, isFalse);
      expect(oversizedSends, 0);
      expect((await data.reader.read()).savedComment(day, 'daily'), isNull);
      expect(dailyFile.readAsBytesSync(), oversizedRecord);
    },
  );

  test(
    'public production factory uses the injected OS Documents and preferences, once',
    () async {
      final area = reflectionTestDirectory();
      _legacy(area);
      final messenger = binding.defaultBinaryMessenger;
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      var documents = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getApplicationDocumentsDirectory');
        documents++;
        return area.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final prior = AiConsentService(PreferencesAiConsentStore(prefs));
      await prior.grant();
      final savedConsent = prior.snapshot.record!;
      final first = await ManagedAppData.forProduction();
      expect(first.readiness, ManagedStartupReadiness.ready);
      final data = first.data!;
      final consent = data.consent!;
      expect(data.platformAccess, ManagedPlatformAccess.production);
      expect(data.productionGenerationPaused, isTrue);
      expect(data.verifiedGenerationConnected, isFalse);
      expect(consent.usesIsolatedStore, isFalse);
      expect(consent.snapshot.record?.changeId, savedConsent.changeId);
      expect(consent.issueToken(), isNull);
      expect(data.markers, isA<PreferencesAiHistoryMarkerStore>());
      expect(await ManagedAppData.forProduction(), same(first));
      expect(documents, 1);

      var posts = 0;
      await http.runWithClient(
        () async {
          await consent.confirmUse(confirmed: true);
          expect(consent.issueToken(), isNotNull);
          expect(
            await data.withGeneration(
              (_) => fail('Generation must stay paused'),
            ),
            isNull,
          );
          final saved = await data.daily.saveDaily((bytes) => bytes);
          expect(saved.committed, isTrue);
          expect(
            (await data.reader.read()).savedComment('2024/03/01', 'daily'),
            'synthetic',
          );
          expect(
            await data.writer.commitMutation(
              const DeleteAiHistoryKey(date: '2024/03/01', type: 'daily'),
            ),
            AiHistoryCommitStatus.committed,
          );
          expect(
            (await data.reader.read()).classifyKey('2024/03/01', 'daily'),
            AiHistoryKeyStatus.deleted,
          );
          expect(consent.snapshot.record?.changeId, savedConsent.changeId);
        },
        () => MockClient((_) async {
          posts++;
          throw StateError('Unexpected HTTP');
        }),
      );
      expect(posts, 0);
    },
  );
}
