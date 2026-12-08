import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_communication.dart';
import 'package:my_flutter_app_pro/services/ai_history_generation_service.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/legacy_data_boundary.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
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

  test(
    'production sequence claims legacy area, preserves both CSVs and backups, and grants no permission',
    () async {
      final area = reflectionTestDirectory();
      _legacy(area);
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
        trusted
            ? AiGenerationEligibility.allowed
            : AiGenerationEligibility.held,
      );
    });
  }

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
          expect(body.keys.toSet(), {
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
      for (final (body, status, failure) in [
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
      final first = await ManagedAppData.forProduction();
      expect(first.readiness, ManagedStartupReadiness.ready);
      expect(first.data!.platformAccess, ManagedPlatformAccess.production);
      expect(first.data!.consent!.usesIsolatedStore, isFalse);
      expect(first.data!.consent!.issueToken(), isNull);
      expect(first.data!.markers, isA<PreferencesAiHistoryMarkerStore>());
      expect(await ManagedAppData.forProduction(), same(first));
      expect(documents, 1);
    },
  );
}
