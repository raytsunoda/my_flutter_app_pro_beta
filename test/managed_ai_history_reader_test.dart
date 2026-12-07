import 'support/ai_consent_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/ai_comment_history_screen.dart';
import 'package:my_flutter_app_pro/screens/ai_partner_screen.dart';
import 'package:my_flutter_app_pro/screens/one_day_view.dart';
import 'package:my_flutter_app_pro/screens/reflection_search_screen.dart';
import 'package:my_flutter_app_pro/services/ai_comment_service.dart';
import 'package:my_flutter_app_pro/services/ai_comment_exporter.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/reflection_repository.dart';

import 'support/reflection_test_support.dart';

const _day = '2024/02/01';
const _other = '2024/02/02';
const _old = 'match synthetic daily';
const _older = 'match older duplicate';
const _otherComment = 'match unrelated daily';

class _Markers implements AiHistoryMarkerStore {
  AiHistoryMarker? value;
  int reads = 0;
  bool failNextWrite = false;

  @override
  Future<AiHistoryMarker?> read() async {
    reads++;
    return value;
  }

  @override
  Future<void> write(AiHistoryMarker marker) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw const FileSystemException('synthetic marker interruption');
    }
    value = marker;
  }
}

class _PausedReader extends ManagedAiHistoryReader {
  _PausedReader(super.store, super.markers);
  Completer<void>? resume;
  Completer<void>? captured;

  void pauseNextRead() {
    resume = Completer<void>();
    captured = Completer<void>();
  }

  @override
  Future<ManagedAiHistoryView> read() async {
    final gate = resume;
    final ready = captured;
    resume = null;
    final view = await super.read();
    if (gate != null) {
      ready!.complete();
      await gate.future;
    }
    return view;
  }
}

class _Fixture {
  final directory = reflectionTestDirectory();
  final markers = _Markers();

  AiHistoryStore get store => AiHistoryStore(directory);
  AiHistoryWriter get writer => AiHistoryWriter(store, markers);
  late final reader = _PausedReader(store, markers);

  File file(String name) => File('${directory.path}/$name');

  Future<void> init({bool empty = false, bool current = false}) async {
    final extraHeader = List.generate(14, (i) => 'extra$i').join(',');
    final extraCells = ',' * 14;
    file(ReflectionRepository.dailyFile).writeAsStringSync(
      '日付,幸せ感レベル,感謝1,memo,$extraHeader\n'
      '$_day,60,match gratitude,match memo$extraCells\n'
      '$_day,50,duplicate gratitude,duplicate memo$extraCells\n'
      '$_other,52,remaining gratitude,remaining memo$extraCells\n',
    );
    file(
      ReflectionRepository.favoriteFile,
    ).writeAsStringSync('date,text\n$_day,match favorite\n');
    final now = DateTime.now();
    final today =
        '${now.year}/${now.month.toString().padLeft(2, '0')}/${now.day.toString().padLeft(2, '0')}';
    file(AiHistoryStore.mainFile).writeAsStringSync(
      'date,type,comment\n'
      '${empty ? '' : '$_day,daily,$_old\n$_day,daily,$_older\n$_other,daily,$_otherComment\n2024/02/04,weekly,match weekly\n2024/02/29,monthly,match monthly\n'}'
      '${current ? '$today,daily,managed partner today\n' : ''}',
    );
    file(AiHistoryStore.backupFile).writeAsStringSync(
      'date,type,comment\n2024/01/01,daily,backup only\n'
      '$_day,daily,backup previous value\n',
    );
    expect(await writer.initialize(), AiHistoryCommitStatus.committed);
  }

  ReflectionRepository repo({bool includeAi = true}) => ReflectionRepository(
    documentsDirectory: directory,
    includeAi: includeAi,
    aiHistoryReader: reader,
  );

  Future<void> deleteDay() async {
    expect(
      await writer.commitMutation(
        const DeleteAiHistoryKey(date: _day, type: 'daily'),
      ),
      AiHistoryCommitStatus.committed,
    );
  }

  Map<String, Object> snapshot() => {
    for (final entry in directory.listSync(recursive: true, followLinks: false))
      entry.path: (
        entry.statSync().type,
        entry.statSync().modified,
        entry is File ? sha256.convert(entry.readAsBytesSync()).toString() : '',
      ),
  };

  /// Synthetic prepared intent without a marker. A prepared phase precedes any
  /// daily replacement and can be safely cancelled by the real coordinator.
  void prepareHold() {
    final original = file(ReflectionRepository.dailyFile).readAsBytesSync();
    final after = utf8.encode(
      utf8
          .decode(original)
          .split('\n')
          .where((line) => !line.startsWith('$_day,'))
          .join('\n'),
    );
    final id = markers.value!.managementId;
    final payload = jsonEncode({
      'version': 1,
      'id': id,
      'managementId': id,
      'phase': 'prepared',
      'dates': [_day],
      'before': {
        'length': original.length,
        'sha256': sha256.convert(original).toString(),
      },
      'after': {
        'length': after.length,
        'sha256': sha256.convert(after).toString(),
      },
    });
    file(DailyAiDeletionService.intentFile).writeAsStringSync(
      jsonEncode({
        'payload': payload,
        'sha256': sha256.convert(utf8.encode(payload)).toString(),
      }),
    );
  }
}

Widget _app(Widget child, {String lang = 'en'}) => MaterialApp(
  locale: Locale(lang),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: child,
);

Finder _body(String text) => find.byWidgetPredicate(
  (widget) =>
      (widget is SelectableText && widget.textSpan?.toPlainText() == text) ||
      (widget is Text && widget.textSpan?.toPlainText() == text),
);

Future<void> _pumpSearch(
  WidgetTester tester,
  _Fixture f, {
  String lang = 'en',
}) async {
  await tester.binding.setSurfaceSize(const Size(900, 1650));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.runAsync(
    () => tester.pumpWidget(
      _app(ReflectionSearchScreen(repository: f.repo()), lang: lang),
    ),
  );
  final input = find.byType(TextField);
  await pumpUntilVisible(tester, input);
  await tester.enterText(input, 'match');
  await tester.pump();
}

Future<void> _waitForCapture(WidgetTester tester, _PausedReader reader) async {
  await tester.runAsync(() async {
    final elapsed = Stopwatch()..start();
    while (!reader.captured!.isCompleted &&
        elapsed.elapsed < const Duration(seconds: 5)) {
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  });
  expect(reader.captured!.isCompleted, isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'one view feeds history, existence, normal graph and reflection without backup fallback',
    () async {
      final f = _Fixture();
      await f.init();
      final before = f.snapshot();
      final view = await f.reader.read();
      expect(view.available, isTrue);
      expect(view.managementId, f.markers.value!.managementId);
      expect(view.generation, 1);
      expect(
        await AiCommentService.getSavedComment(
          date: _day,
          type: 'daily',
          history: view,
        ),
        _old,
      );
      expect(
        await AiCommentService.hasDailyForDate(
          DateTime(2024, 2, 1),
          history: view,
        ),
        isTrue,
      );
      expect(
        await AiCommentService.loadDailyHistoryStrict(history: view),
        hasLength(2),
      );
      expect(
        (await AiCommentService.loadWeeklyHistoryStrict(
          history: view,
        )).single['comment'],
        'match weekly',
      );
      expect(
        (await AiCommentService.loadMonthlyHistoryStrict(
          history: view,
        )).single['comment'],
        'match monthly',
      );
      expect(
        (await AiCommentService.findLastMonthEomRecord(
          now: DateTime(2024, 3, 1),
          history: view,
        ))?['comment'],
        'match monthly',
      );
      final records = await f.repo().load();
      expect(records.savedAiDailyComments[_day], _old);
      expect(
        records.records.map((record) => record.text),
        isNot(contains('backup only')),
      );
      expect(f.snapshot(), before);
      await f.deleteDay();
      expect(view.savedComment(_day, 'daily'), isNull);
      expect((await f.reader.read()).savedComment(_day, 'daily'), isNull);
    },
  );

  test(
    'empty managed history and broken state stay distinguishable with non-AI records available',
    () async {
      final f = _Fixture();
      await f.init(empty: true);
      final good = await f.reader.read();
      expect(good.available, isTrue);
      expect(good.rows, isEmpty);
      expect((await f.repo().load()).failedSources, isEmpty);
      f
          .file(AiHistoryStore.stateFile)
          .writeAsStringSync('broken synthetic state');
      final before = f.snapshot();
      final bad = await f.reader.read();
      expect(bad.available, isFalse);
      expect(bad.classifyKey(_day, 'daily'), AiHistoryKeyStatus.blocked);
      final result = await f.repo().load();
      expect(result.failedSources, [ReflectionRepository.aiFile]);
      expect(
        result.records.map((r) => r.text),
        containsAll(['match gratitude', 'match memo', 'match favorite']),
      );
      expect(f.snapshot(), before);
      final reads = f.markers.reads;
      expect((await f.repo(includeAi: false).load()).failedSources, isEmpty);
      expect(f.markers.reads, reads);
    },
  );

  test(
    'prepared deletion hides only selected keys and cancellation restores eligibility',
    () async {
      final f = _Fixture();
      await f.init();
      f.prepareHold();
      final before = f.snapshot();
      final view = await f.reader.read();
      expect(view.savedComment(_day, 'daily'), isNull);
      expect(view.savedComment(_other, 'daily'), _otherComment);
      expect(view.classifyKey(_day, 'weekly'), AiHistoryKeyStatus.blocked);
      var network = 0;
      final generation = AiHistoryGenerationService(f.writer, (_) async {
        network++;
        return const AiHistoryDraft('unexpected');
      }, consent: await testAiConsent());
      expect(
        (await generation.ensureDaily(DateTime(2024, 2, 1))).comment,
        isNull,
      );
      expect(network, 0);
      expect(f.snapshot(), before);
      await DailyAiDeletionService(f.writer).cancelUncommittedDeletion();
      expect(
        view.savedComment(_other, 'daily'),
        isNull,
      ); // Old view invalidated.
      expect((await f.reader.read()).savedComment(_day, 'daily'), _old);
    },
  );

  test(
    'partial journal without verified marker withholds history until explicit recovery',
    () async {
      final f = _Fixture();
      await f.init();
      f.markers.failNextWrite = true;
      expect(
        await f.writer.commitMutation(
          const DeleteAiHistoryKey(date: _day, type: 'daily'),
        ),
        AiHistoryCommitStatus.recoveryRequired,
      );
      final before = f.snapshot();
      expect((await f.reader.read()).available, isFalse);
      expect(f.snapshot(), before);
      expect(
        await f.writer.recoverPendingCommit(),
        AiHistoryCommitStatus.committed,
      );
      final view = await f.reader.read();
      expect(view.savedComment(_day, 'daily'), isNull);
      expect(view.savedComment(_other, 'daily'), _otherComment);
    },
  );

  for (final lang in ['ja', 'en']) {
    testWidgets('reflection and graph read-only flow is unchanged in $lang', (
      tester,
    ) async {
      final f = _Fixture();
      await tester.runAsync(() => f.init());
      final before = f.snapshot();
      await _pumpSearch(tester, f, lang: lang);
      await pumpUntilVisible(tester, _body(_old));
      final copyCount = f.markers.reads;
      expect(copyCount, greaterThan(0));
      final button =
          find.text(lang == 'ja' ? '1日グラフを見る' : 'View 1-day graph').first;
      await tester.runAsync(() => tester.tap(button));
      await tester.pumpAndSettle();
      await pumpUntilVisible(tester, find.byType(OneDayView));
      final graph = tester.widget<OneDayView>(find.byType(OneDayView));
      expect(graph.aiHistoryReader, same(f.reader));
      expect(graph.savedAiDailyComments, isEmpty);
      expect(f.snapshot(), before);
      Navigator.of(tester.element(find.byType(OneDayView))).pop();
      await tester.pumpAndSettle();
      expect(find.text('match'), findsOneWidget);
      expect(f.snapshot(), before);
    });
  }

  testWidgets(
    'a read that completed after deletion cannot restore the old search result',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(() => f.init());
      f.reader.pauseNextRead();
      final release = f.reader.resume!;
      await _pumpSearch(tester, f);
      await _waitForCapture(tester, f.reader);
      await tester.runAsync(f.deleteDay);
      release.complete();
      await pumpUntilVisible(tester, _body(_otherComment));
      expect(_body(_old), findsNothing);
      expect(_body(_older), findsNothing);
      expect(_body('match gratitude'), findsOneWidget);
    },
  );

  testWidgets('a pending managed AI copy cannot publish a deleted search result', (
    tester,
  ) async {
    final f = _Fixture();
    await tester.runAsync(() => f.init());
    final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
    final clipboard = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _pumpSearch(tester, f);
    await pumpUntilVisible(tester, _body(_old));
    expect(tester.widget(_body(_old)), isA<Text>());
    expect(tester.widget(_body('match gratitude')), isA<SelectableText>());
    Finder copyIn(String body) => find.descendant(
      of: find.ancestor(of: _body(body), matching: find.byType(Card)),
      matching: find.byIcon(Icons.copy_outlined),
    );
    await tester.ensureVisible(copyIn('match gratitude'));
    await tester.tap(copyIn('match gratitude'));
    await tester.pump();
    expect(clipboard, ['match gratitude']);

    f.reader.pauseNextRead();
    final release = f.reader.resume!;
    await tester.ensureVisible(copyIn(_old));
    await tester.runAsync(() => tester.tap(copyIn(_old)));
    await _waitForCapture(tester, f.reader);
    await tester.runAsync(f.deleteDay);
    release.complete();
    await tester.pump();
    await pumpUntilVisible(tester, _body(_otherComment));
    expect(_body(_old), findsNothing);
    expect(_body(_older), findsNothing);
    expect(_body('match gratitude'), findsOneWidget);
    expect(_body('match memo'), findsOneWidget);
    expect(_body('match favorite'), findsOneWidget);
    expect(clipboard, ['match gratitude']);
    expect(documents, isEmpty);
  });

  testWidgets('reader-only export cannot fall back to ordinary Documents', (
    tester,
  ) async {
    final f = _Fixture();
    final documents = mockDocumentsDirectory(tester, reflectionTestDirectory());
    await tester.runAsync(() => f.init());
    await tester.pumpWidget(_app(const Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final before = f.snapshot();
    final markerReads = f.markers.reads;
    await tester.runAsync(() => AiCommentExporter.exportCsv(context, reader: f.reader));
    expect(f.markers.reads, markerReads);
    expect(f.snapshot(), before);
    expect(documents, isEmpty);
  });

  testWidgets('search result opening revalidates the key before navigation', (
    tester,
  ) async {
    final f = _Fixture();
    await tester.runAsync(() => f.init());
    await _pumpSearch(tester, f);
    await pumpUntilVisible(tester, _body(_old));
    f.reader.pauseNextRead();
    final release = f.reader.resume!;
    final card = find.ancestor(of: _body(_old), matching: find.byType(Card));
    final target = find.descendant(
      of: card,
      matching: find.text('View 1-day graph'),
    );
    await tester.ensureVisible(target);
    await tester.runAsync(() => tester.tap(target));
    await _waitForCapture(tester, f.reader);
    await tester.runAsync(f.deleteDay);
    release.complete();
    await tester.pump();
    await pumpUntilVisible(tester, _body(_otherComment));
    expect(find.byType(OneDayView), findsNothing);
    expect(_body(_old), findsNothing);
  });

  testWidgets(
    'an open graph removes deleted comments and ignores results after dispose',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(() => f.init());
      final date = DateTime(2024, 2, 1);
      await tester.runAsync(
        () => tester.pumpWidget(
          _app(
            OneDayView(
              csvData: const [
                {'日付': _day, 'memo': 'still visible'},
              ],
              selectedDate: date,
              aiHistoryReader: f.reader,
              savedAiDailyComments: const {},
              preferredSavedAiText: _older,
            ),
          ),
        ),
      );
      await pumpUntilVisible(tester, find.text(_older));
      f.reader.pauseNextRead();
      final release = f.reader.resume!;
      await tester.runAsync(f.deleteDay);
      await _waitForCapture(tester, f.reader);
      await tester.pump();
      expect(find.text(_older), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      release.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'managed history and partner do not enter legacy reads or generation',
    (tester) async {
      final f = _Fixture();
      var outbound = 0;
      await http.runWithClient(
        () async {
          await tester.runAsync(() => f.init(current: true));
          mockDocumentsDirectory(tester, f.directory);
          final before = f.snapshot();
          await tester.runAsync(
            () => tester.pumpWidget(
              _app(AiCommentHistoryScreen(aiHistoryReader: f.reader)),
            ),
          );
          await pumpUntilVisible(tester, find.text(_older));
          await tester.runAsync(
            () => tester.pumpWidget(
              _app(AIPartnerScreen(aiHistoryReader: f.reader)),
            ),
          );
          await pumpUntilVisible(tester, find.text('managed partner today'));
          expect(f.snapshot(), before);
        },
        () => MockClient((request) async {
          outbound++;
          throw StateError('Unexpected HTTP request');
        }),
      );
      expect(outbound, 0);
    },
  );

  testWidgets(
    'cancelling a safe hold refreshes the AI results without resetting the query',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(() => f.init());
      f.prepareHold();
      await _pumpSearch(tester, f);
      await pumpUntilVisible(tester, _body(_otherComment));
      expect(_body(_old), findsNothing);
      await tester.runAsync(
        () => DailyAiDeletionService(f.writer).cancelUncommittedDeletion(),
      );
      await pumpUntilVisible(tester, _body(_old));
      expect(find.text('match'), findsOneWidget);
      expect(_body('match gratitude'), findsOneWidget);
    },
  );

  testWidgets(
    'normal graph prefers the verified saved text to an old navigation seed',
    (tester) async {
      final f = _Fixture();
      await tester.runAsync(() => f.init());
      final before = f.snapshot();
      await tester.runAsync(
        () => tester.pumpWidget(
          _app(
            OneDayView(
              csvData: const [
                {'日付': _day, 'memo': 'still visible'},
              ],
              selectedDate: DateTime(2024, 2, 1),
              initialAiDailyText: 'unverified old navigation seed',
              aiHistoryReader: f.reader,
            ),
          ),
        ),
      );
      await pumpUntilVisible(tester, find.text(_old));
      expect(find.text('unverified old navigation seed'), findsNothing);
      expect(f.snapshot(), before);
      await tester.runAsync(f.deleteDay);
      await pumpUntilVisible(
        tester,
        find.text('No comment has been generated yet'),
      );
      expect(find.text(_old), findsNothing);
      expect(find.text('still visible'), findsOneWidget);
    },
  );
}
