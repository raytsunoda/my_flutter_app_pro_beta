import 'dart:typed_data';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/screens/developer_tools_screen.dart';
import 'package:my_flutter_app_pro/screens/settings_screen.dart';
import 'package:my_flutter_app_pro/services/ai_comment_service.dart';
import 'package:my_flutter_app_pro/utils/csv_loader.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/reflection_test_support.dart';

const _dailyName = 'HappinessLevelDB1_v2.csv';
const _historyName = 'ai_comment_log.csv';
const _historyHeader =
    'date,type,comment,score,sleep,walk,gratitude1,gratitude2,gratitude3,memo';
const _history =
    '$_historyHeader\r\n'
    '2023/02/01,daily,通信について話した,03,61,20,a,b,c,"memo, kept"\r\n'
    '2023/02/02,daily,⚠️ 通信に失敗しました,4,62,21,d,e,f,memo\r\n'
    '2023/02/03,daily,今日も一日お疲れさまでした,5,63,22,g,h,i,memo\r\n'
    '2023/02/04,daily,first comment,6,64,23,j,k,l,memo\r\n'
    '2023-2-04, DAILY ,second comment,7,65,24,m,n,o,memo\r\n'
    '2023/02/05,daily,,8,66,25,p,q,r,memo\r\n'
    '2023/02/05,weekly,,8,66,25,p,q,r,memo\r\n'
    '2023/02/28,monthly,,8,66,25,p,q,r,memo\r\n'
    '2023/02/06,daily,same memo,9,67,26,s,t,u,same memo';

Directory _fixtures(WidgetTester tester, {bool trueGap = false}) {
  final dir = reflectionTestDirectory();
  mockDocumentsDirectory(tester, dir);
  SharedPreferences.setMockInitialValues({'migrationGuide_suppress': true});
  final dates = [1, 2, 3, 4, 5, 6, if (trueGap) 7];
  final daily =
      '日付,幸せ感レベル,memo\n'
      '${dates.map((d) => '2023/02/0$d,60,fixture memo').join('\n')}\n';
  final files = {
    _dailyName: daily,
    '$_dailyName.bak': daily,
    _historyName: _history,
    'ai_comment_log_backup.csv': _history,
    'ai_comment_log_backup_prev.csv': _history,
  };
  for (final entry in files.entries) {
    File('${dir.path}/${entry.key}')
      ..writeAsStringSync(entry.value)
      ..setLastModifiedSync(DateTime.utc(2000));
  }
  return dir;
}

Map<String, Object> _snapshot(Directory dir) => {
  for (final file in dir.listSync().whereType<File>())
    file.path: {
      'bytes': file.readAsBytesSync().toList(),
      'modified': file.lastModifiedSync(),
    },
};

int _countFiles(Directory dir) => dir.listSync().length;

Future<void> _withFake(
  Future<void> Function() run, {
  required int expectedRequests,
  http.Response Function()? response,
}) async {
  var requests = 0;
  await http.runWithClient(
    run,
    () => MockClient((_) async {
      requests++;
      return response == null
          ? http.Response('{"comment":"A synthetic reflection."}', 200)
          : response();
    }),
  );
  expect(requests, expectedRequests);
}

void main() {
  _reviewRegressions();
  testWidgets(
    'saved daily rows and stopped service entry points leave all files untouched',
    (tester) async {
      final dir = _fixtures(tester);
      final before = _snapshot(dir);
      final beforeCount = _countFiles(dir);
      await tester.runAsync(
        () => _withFake(() async {
          for (final (day, expected) in [
            (1, '通信について話した'),
            (2, '⚠️ 通信に失敗しました'),
            (3, '今日も一日お疲れさまでした'),
            (4, 'second comment'),
            (5, ''),
            (6, 'same memo'),
          ]) {
            final date = DateTime(2023, 2, day);
            final saved = await AiCommentService.ensureDailySaved(date);
            expect(saved['comment'], expected);
            expect(
              (await AiCommentService.ensureDailySavedForDate(
                date,
              ))?['comment'],
              expected,
            );
          }
          final date = DateTime(2023, 2, 3);
          expect(await AiCommentService.repairDailyIfFallback(date), isFalse);
          expect(await AiCommentService.scanAndRepairFallbackDaily(), 0);
          await AiCommentService.forceRecreateDaily(date);
          await AiCommentService.forceDeleteDaily(date);
          expect(
            await AiCommentService.backfillOrRepairDailyFromHappiness(),
            0,
          );
          expect(await AiCommentService.backfillDailyMissing(), 0);
          expect(
            (await AiCommentService.ensureWeeklySaved(
              DateTime(2023, 2, 5),
            ))['comment'],
            '',
          );
          expect(
            (await AiCommentService.ensureMonthlySaved(
              DateTime(2023, 2, 28),
            ))['comment'],
            '',
          );
          final viewed = await AiCommentService.loadDailyHistoryStrict();
          expect(viewed.any((row) => row['comment'] == '通信について話した'), isTrue);
        }, expectedRequests: 0),
      );
      expect(_snapshot(dir), before);
      expect(_countFiles(dir), beforeCount);
    },
  );

  testWidgets(
    'true daily gap still generates once and appends without reserializing existing rows',
    (tester) async {
      final dir = _fixtures(tester, trueGap: true);
      final dailyBefore = File('${dir.path}/$_dailyName').readAsBytesSync();
      final backupBefore =
          File('${dir.path}/$_dailyName.bak').lastModifiedSync();
      await tester.runAsync(
        () => _withFake(() async {
          final date = DateTime(2023, 2, 7);
          final saved = await AiCommentService.ensureDailySaved(date);
          expect(saved['comment'], contains('A synthetic reflection.'));
          expect(
            (await AiCommentService.ensureDailySaved(date))['comment'],
            saved['comment'],
          );
          expect(
            (await CsvLoader.loadAiCommentForGeneration(
              date: '2023/02/07',
              type: 'daily',
            ))?['comment'],
            contains('A synthetic reflection.'),
          );
        }, expectedRequests: 1),
      );
      final raw = File('${dir.path}/$_historyName').readAsStringSync();
      expect(raw, startsWith('$_history\r\n2023/02/07,daily,'));
      expect(File('${dir.path}/$_dailyName').readAsBytesSync(), dailyBefore);
      expect(
        File('${dir.path}/$_dailyName.bak').lastModifiedSync(),
        backupBefore,
      );
    },
  );

  for (final (language, title, reason) in [
    ('ja', 'AIコメントの再生成', '保存済みのAIコメントを保護するため、再生成を一時停止しています。'),
    (
      'en',
      'Regenerate AI comments',
      'Regeneration is temporarily paused to protect saved AI comments.',
    ),
  ]) {
    testWidgets(
      'settings and developer tools show the pause reason in $language',
      (tester) async {
        final dir = _fixtures(tester);
        Widget app(Widget home) => MaterialApp(
          locale: Locale(language),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: home,
        );

        await tester.runAsync(
          () => _withFake(() async {
            await tester.pumpWidget(app(const SettingsScreen()));
            // Await the settings screen's existing daily-record read before taking a snapshot.
            final backup = File('${dir.path}/$_dailyName.bak');
            final timer = Stopwatch()..start();
            while (backup.lastModifiedSync().year == 2000 &&
                timer.elapsed < const Duration(seconds: 5)) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              await tester.pump();
            }
            expect(backup.lastModifiedSync().year, isNot(2000));
            await tester.pumpAndSettle();
            final before = _snapshot(dir);
            final beforeCount = _countFiles(dir);
            await tester.ensureVisible(find.text(title));
            await tester.tap(find.text(title));
            await tester.pumpAndSettle();
            expect(find.text(reason), findsOneWidget);
            final regenerate = find.widgetWithIcon(
              ElevatedButton,
              Icons.auto_fix_high,
            );
            final delete = find.widgetWithIcon(
              ElevatedButton,
              Icons.delete_outline,
            );
            expect(tester.widget<ElevatedButton>(regenerate).onPressed, isNull);
            expect(tester.widget<ElevatedButton>(delete).onPressed, isNotNull);
            await tester.ensureVisible(regenerate);
            await tester.tap(regenerate);
            await tester.pumpAndSettle();

            await tester.pumpWidget(app(const DeveloperToolsScreen()));
            await tester.pumpAndSettle();
            expect(find.text(reason), findsOneWidget);
            expect(_snapshot(dir), before);
            expect(_countFiles(dir), beforeCount);
          }, expectedRequests: 0),
        );
      },
      variant: const TargetPlatformVariant({TargetPlatform.linux}),
    );
  }
}

const _backupName = 'ai_comment_log_backup.csv';
const _previousName = 'ai_comment_log_backup_prev.csv';

void _put(Directory dir, String file, String text) {
  File('${dir.path}/$file')
    ..writeAsStringSync(text)
    ..setLastModifiedSync(DateTime.utc(2000));
}

String _smallHistory(String date, String text) =>
    '$_historyHeader\n$date,daily,$text,03,44,12,a,b,c,memo\n';

Future<bool> _appendMissing() => CsvLoader.appendAiCommentLog(
  date: '2023/02/07',
  type: 'daily',
  comment: 'synthetic new comment',
  score: '',
  sleep: '',
  walk: '',
  gratitude1: '',
  gratitude2: '',
  gratitude3: '',
  memo: '',
);

enum _Fault { read, write, verify, changed, rename }

class _FaultFile implements File {
  _FaultFile(this.delegate, this.fault, this.watched);
  final File delegate;
  final _Fault fault;
  final bool watched;
  var reads = 0;
  bool injected = false;
  bool get _staged => path.endsWith('/history.csv');

  @override
  String get path => delegate.path;
  @override
  Directory get parent => delegate.parent;

  @override
  Future<Uint8List> readAsBytes() async {
    reads++;
    if (fault == _Fault.read && watched) {
      injected = true;
      throw FileSystemException('fixture read failure', path);
    }
    final bytes = await delegate.readAsBytes();
    if ((fault == _Fault.verify && _staged) ||
        (fault == _Fault.changed && watched && reads == 2)) {
      injected = true;
      return Uint8List.fromList([...bytes, 32]);
    }
    return bytes;
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    if (_staged && fault == _Fault.write) {
      injected = true;
      throw FileSystemException('fixture staging failure', path);
    }
    return delegate.writeAsBytes(bytes, mode: mode, flush: flush);
  }

  @override
  Future<File> rename(String newPath) async {
    if (_staged && fault == _Fault.rename) {
      injected = true;
      throw FileSystemException('fixture rename failure', path);
    }
    return delegate.rename(newPath);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      delegate.delete(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _NativeFiles extends IOOverrides {}

Future<T> _withFault<T>(
  Directory dir,
  _Fault fault,
  Future<T> Function() run, {
  String watched = _historyName,
}) async {
  final overrides = <String, _FaultFile>{};
  final canonical = dir.resolveSymbolicLinksSync();
  final result = await IOOverrides.runZoned(
    run,
    createFile:
        (path) => overrides.putIfAbsent(
          path,
          () => _FaultFile(
            _NativeFiles().createFile(path),
            fault,
            path == '$canonical/$watched',
          ),
        ),
  );
  expect(overrides.values.any((file) => file.injected), isTrue);
  return result;
}

void _reviewRegressions() {
  for (final backup in [_backupName, _previousName]) {
    testWidgets(
      'short main selects visible saved comment in $backup and never writes',
      (tester) async {
        final dir = _fixtures(tester, trueGap: true);
        _put(dir, _historyName, _smallHistory('2023/02/01', 'main comment'));
        _put(dir, _backupName, '$_historyHeader\n');
        _put(dir, _previousName, '$_historyHeader\n');
        _put(
          dir,
          backup,
          '${_smallHistory('2023/02/01', 'main comment')}'
          '2023/02/07,daily,backup-only comment,4,50,13,d,e,f,memo\n',
        );
        final before = _snapshot(dir);
        await tester.runAsync(
          () => _withFake(() async {
            final visible = await AiCommentService.loadDailyHistoryStrict();
            expect(
              visible.map((row) => row['comment']),
              contains('backup-only comment'),
            );
            expect(
              (await AiCommentService.ensureDailySaved(
                DateTime(2023, 2, 7),
              ))['comment'],
              'backup-only comment',
            );
            expect(await _appendMissing(), isFalse);
            expect(await AiCommentService.loadDailyHistoryStrict(), visible);
          }, expectedRequests: 0),
        );
        expect(_snapshot(dir), before);
        expect(_countFiles(dir), before.length);
      },
    );
  }

  testWidgets(
    'source disagreement blocks generation even if the target is absent everywhere',
    (tester) async {
      final dir = _fixtures(tester, trueGap: true);
      _put(
        dir,
        _previousName,
        _smallHistory('2023/02/08', 'different recovery row'),
      );
      final before = _snapshot(dir);
      await tester.runAsync(
        () => _withFake(() async {
          expect(
            (await AiCommentService.ensureDailySaved(
              DateTime(2023, 2, 7),
            ))['comment'],
            '',
          );
          expect(
            await AiCommentService.ensureDailySavedForDate(
              DateTime(2023, 2, 7),
            ),
            isNull,
          );
          expect(await _appendMissing(), isFalse);
        }, expectedRequests: 0),
      );
      expect(_snapshot(dir), before);
    },
  );

  for (final fault in ['malformed CSV', 'read failure']) {
    testWidgets('invalid history blocks generation ($fault)', (tester) async {
      final dir = _fixtures(tester, trueGap: true);
      if (fault == 'malformed CSV') {
        _put(dir, _backupName, '$_historyHeader\n2023/02/07,daily,"unfinished');
      }
      final before = _snapshot(dir);
      await tester.runAsync(
        () => _withFake(() async {
          Future<void> check() async {
            expect(
              (await AiCommentService.ensureDailySaved(
                DateTime(2023, 2, 7),
              ))['comment'],
              '',
            );
            expect(await _appendMissing(), isFalse);
          }

          if (fault == 'malformed CSV') {
            await check();
          } else {
            await _withFault(dir, _Fault.read, check, watched: _backupName);
          }
        }, expectedRequests: 0),
      );
      expect(_snapshot(dir), before);
      expect(_countFiles(dir), before.length);
    });
  }

  for (final (label, headerEol, nextEol) in [
    ('LF', '\n', '\n'),
    ('CRLF', '\r\n', '\r\n'),
    ('mixed', '\r\n', '\n'),
  ]) {
    testWidgets(
      'BOM, escaped quotes and multiline fields remain intact with $label',
      (tester) async {
        final dir = _fixtures(tester, trueGap: true);
        final raw =
            '\uFEFF$_historyHeader$headerEol'
            '2023/02/01,daily,"first ""quote""\r\nsecond line",03,61,20,a,b,c,"memo, kept"$nextEol'
            '2023/02/02,daily,first duplicate,09,62,21,d,e,f,other memo$nextEol'
            '2023/02/02,daily,duplicate,04,62,21,d,e,f,other memo';
        for (final file in [_historyName, _backupName, _previousName]) {
          _put(dir, file, raw);
        }
        final before = _snapshot(dir);
        final prefix = File('${dir.path}/$_historyName').readAsBytesSync();
        await tester.runAsync(
          () => _withFake(() async {
            final displayRows = await CsvLoader.loadAiCommentLog();
            expect(displayRows, isNotEmpty);
            final multiline = await CsvLoader.loadAiCommentForGeneration(
              date: '2023/02/01',
              type: 'daily',
            );
            expect(multiline?['comment'], 'first "quote"\r\nsecond line');
            expect(multiline?['memo'], 'memo, kept');
            final saved = await CsvLoader.loadAiCommentForGeneration(
              date: '2023/02/02',
              type: 'daily',
            );
            expect(saved?['comment'], 'duplicate');
            expect(saved?['score'], '04');
            expect(await _appendMissing(), isTrue);
            final afterDisplay = await CsvLoader.loadAiCommentLog();
            expect(
              afterDisplay.map((row) => row['comment']),
              containsAll(displayRows.map((row) => row['comment'])),
            );
          }, expectedRequests: 0),
        );
        final after = _snapshot(dir);
        final savedBytes = File('${dir.path}/$_historyName').readAsBytesSync();
        expect(savedBytes.take(prefix.length), prefix);
        expect(prefix.take(3), [0xef, 0xbb, 0xbf]);
        for (final file in [
          _backupName,
          _previousName,
          _dailyName,
          '$_dailyName.bak',
        ]) {
          expect(after['${dir.path}/$file'], before['${dir.path}/$file']);
        }
      },
    );
  }

  for (final fault in [
    _Fault.write,
    _Fault.verify,
    _Fault.changed,
    _Fault.rename,
  ]) {
    testWidgets(
      'commit does not alter any existing file after ${fault.name} fault',
      (tester) async {
        final dir = _fixtures(tester, trueGap: true);
        final before = _snapshot(dir);
        await tester.runAsync(
          () => _withFake(() async {
            final visible = await AiCommentService.loadDailyHistoryStrict();
            expect(
              await _withFault(
                dir,
                fault,
                _appendMissing,
                watched: fault == _Fault.changed ? _previousName : _historyName,
              ),
              isFalse,
            );
            expect(await AiCommentService.loadDailyHistoryStrict(), visible);
          }, expectedRequests: 0),
        );
        expect(_snapshot(dir), before);
        expect(_countFiles(dir), before.length);
      },
    );
  }

  testWidgets(
    'missing AI history can start a new file without creating backup generations',
    (tester) async {
      final dir = _fixtures(tester, trueGap: true);
      for (final file in [_historyName, _backupName, _previousName]) {
        File('${dir.path}/$file').deleteSync();
      }
      final before = _snapshot(dir);
      await tester.runAsync(
        () => _withFake(() async {
          final result = await AiCommentService.ensureDailySaved(
            DateTime(2023, 2, 7),
          );
          expect(result['comment'], contains('A synthetic reflection.'));
        }, expectedRequests: 1),
      );
      final after = _snapshot(dir);
      expect(
        after.keys,
        unorderedEquals([...before.keys, '${dir.path}/$_historyName']),
      );
      for (final file in before.keys) {
        expect(after[file], before[file]);
      }
    },
  );

  for (final kind in ['daily', 'weekly', 'monthly']) {
    testWidgets(
      '$kind communication failure keeps history and daily bytes and timestamps',
      (tester) async {
        final dir = _fixtures(tester, trueGap: true);
        final history = _history
            .split('\r\n')
            .where((row) => !row.startsWith('2023/02/28,monthly,'))
            .join('\r\n');
        for (final file in [_historyName, _backupName, _previousName]) {
          _put(dir, file, history);
        }
        final before = _snapshot(dir);
        await tester.runAsync(
          () => _withFake(
            () async {
              final visible = await AiCommentService.loadDailyHistoryStrict();
              switch (kind) {
                case 'daily':
                  await AiCommentService.ensureDailySaved(DateTime(2023, 2, 7));
                case 'weekly':
                  await AiCommentService.ensureWeeklySaved(
                    DateTime(2023, 2, 12),
                  );
                case 'monthly':
                  await AiCommentService.ensureMonthlySaved(
                    DateTime(2023, 2, 28),
                  );
              }
              expect(await AiCommentService.loadDailyHistoryStrict(), visible);
            },
            expectedRequests: kind == 'daily' ? 1 : 3,
            response: () => throw http.ClientException('synthetic exception'),
          ),
        );
        expect(_snapshot(dir), before);
        expect(_countFiles(dir), before.length);
      },
    );
  }
}
