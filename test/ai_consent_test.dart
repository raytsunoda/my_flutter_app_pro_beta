import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Test instrumentation for the installed preferences plugin.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';

final class _Store implements AiConsentStore {
  String? record;
  String? stop;
  final events = <String>[];
  Future<void> Function(String)? before;
  final fail = <String>{};
  final failAfter = <String>{};
  final ignore = <String>{};

  Future<void> _run(String event, [void Function()? apply]) async {
    events.add(event);
    await before?.call(event);
    if (fail.contains(event)) throw StateError('synthetic storage fault');
    if (!ignore.contains(event)) apply?.call();
    if (failAfter.contains(event)) throw StateError('synthetic late fault');
  }

  @override
  Future<String?> readRecord() async {
    await _run('readRecord');
    return record;
  }

  @override
  Future<String?> readStopMarker() async {
    await _run('readStop');
    return stop;
  }

  @override
  Future<void> writeRecord(String value) =>
      _run('writeRecord', () => record = value);

  @override
  Future<void> writeStopMarker(String value) =>
      _run('writeStop', () => stop = value);

  @override
  Future<void> clearStopMarker() => _run('clearStop', () => stop = null);
}

final class _PreferencesSpy extends InMemorySharedPreferencesStore {
  _PreferencesSpy() : super.withData({'flutter.display_name': 'synthetic'});

  int reads = 0;
  int writes = 0;
  int removals = 0;

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) {
    reads++;
    return super.getAllWithParameters(parameters);
  }

  @override
  Future<bool> setValue(String type, String key, Object value) {
    writes++;
    return super.setValue(type, key, value);
  }

  @override
  Future<bool> remove(String key) {
    removals++;
    return super.remove(key);
  }
}

AiConsentService _service(_Store store, {int version = 1}) =>
    AiConsentService.forTesting(
      store,
      documentVersion: version,
      now: () => DateTime.utc(2024, 3, 4, 5),
    );

Future<AiConsentToken> _grant(AiConsentService service) async {
  expect((await service.grant()).status, AiConsentChangeStatus.committed);
  expect(service.issueToken(), isNull);
  expect(
    await service.confirmUse(confirmed: true),
    AiConsentUseStatus.permitted,
  );
  return service.issueToken()!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('background, resume and detach never clear the stop marker', (
    tester,
  ) async {
    final store = _Store();
    final service = _service(store);
    final token = await _grant(service);
    final marker = store.stop;
    final events = List<String>.of(store.events);
    final binding = tester.binding;
    try {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.detached,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
        expect(store.stop, marker);
        expect(store.events, events);
      }
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    expect(store.stop, marker);
    expect(store.events, events);
    expect(service.isCurrent(token), isTrue);
    final restarted = _service(store);
    await restarted.initialize();
    expect(restarted.issueToken(), isNull);
  });

  test(
    'missing marker and stored grant still require explicit session confirmation',
    () async {
      final store = _Store();
      final old = await _grant(_service(store));
      store.stop = null;
      final restarted = _service(store);
      await restarted.initialize();
      expect(
        restarted.snapshot.availability,
        AiConsentAvailability.confirmationRequired,
      );
      final before = (store.record, store.stop);
      expect(
        await restarted.confirmUse(confirmed: false),
        AiConsentUseStatus.cancelled,
      );
      expect(restarted.issueToken(), isNull);
      expect((store.record, store.stop), before);
      expect(
        await restarted.confirmUse(confirmed: true),
        AiConsentUseStatus.permitted,
      );
      final token = restarted.issueToken()!;
      final writes = store.events.length;
      await restarted.initialize();
      expect(restarted.isCurrent(token), isTrue);
      expect(restarted.isCurrent(old), isFalse);
      expect(store.stop, 'session:${token.changeId}');
      expect(store.events, hasLength(writes));
    },
  );

  for (final fault in ['apply then fail', 'readback fails', 'write ignored']) {
    test('session marker $fault cannot authorize', () async {
      final store = _Store();
      final service = _service(store);
      expect((await service.grant()).status, AiConsentChangeStatus.committed);
      store.before = (event) async {
        if (event != 'writeStop') return;
        switch (fault) {
          case 'apply then fail':
            store.failAfter.add('writeStop');
          case 'readback fails':
            store.fail.add('readStop');
          case 'write ignored':
            store.ignore.add('writeStop');
        }
      };
      expect(
        await service.confirmUse(confirmed: true),
        fault == 'apply then fail'
            ? AiConsentUseStatus.saveFailed
            : AiConsentUseStatus.unverified,
      );
      expect(service.issueToken(), isNull);
      final restarted = _service(store);
      await restarted.initialize();
      expect(restarted.issueToken(), isNull);
    });
  }

  for (final action in ['withdraw', 're-consent', 'cancel']) {
    test('a late session marker write cannot undo $action', () async {
      final store = _Store();
      final service = _service(store);
      await service.grant();
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'writeStop' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final activation = service.confirmUse(confirmed: true);
      await entered.future;
      expect(service.issueToken(), isNull);
      final change = switch (action) {
        'withdraw' => service.withdraw(),
        're-consent' => service.grant(),
        _ => service.confirmUse(confirmed: false),
      };
      release.complete();
      expect(await activation, AiConsentUseStatus.superseded);
      await change;
      expect(service.issueToken(), isNull);
    });
  }

  test('only formal consent can resolve denied or withdrawn states', () async {
    final store = _Store();
    final service = _service(store);
    expect(
      await service.confirmUse(confirmed: true),
      AiConsentUseStatus.blocked,
    );
    await service.deny();
    expect(
      await service.confirmUse(confirmed: true),
      AiConsentUseStatus.blocked,
    );
    await service.withdraw();
    expect(
      await service.confirmUse(confirmed: true),
      AiConsentUseStatus.blocked,
    );
    expect(service.issueToken(), isNull);
  });

  test('existing unrelated preferences do not grant consent', () async {
    SharedPreferences.setMockInitialValues({
      'display_name': 'synthetic',
      'isPro': true,
      'savedAi': 'synthetic',
    });
    final p = await SharedPreferences.getInstance();
    final service = AiConsentService(PreferencesAiConsentStore(p));
    expect(service.issueToken(), isNull);
    await service.initialize();
    expect(service.state, AiConsentState.unset);
    expect(service.snapshot.availability, AiConsentAvailability.noConsent);
    expect(service.issueToken(), isNull);
    expect(p.getKeys(), unorderedEquals(['display_name', 'isPro', 'savedAi']));
  });

  test(
    'grant, deny, withdraw and re-consent invalidate prior tokens',
    () async {
      final store = _Store();
      final service = _service(store);
      final first = await _grant(service);
      final record = jsonDecode(store.record!) as Map<String, dynamic>;
      expect(
        record.keys,
        unorderedEquals([
          'schemaVersion',
          'state',
          'documentVersion',
          'changedAt',
          'changeId',
        ]),
      );
      expect(service.snapshot.record!.changedAt, DateTime.utc(2024, 3, 4, 5));
      expect(first.documentVersion, 1);
      expect(service.isCurrent(first), isTrue);
      expect((await service.deny()).status, AiConsentChangeStatus.committed);
      expect(service.state, AiConsentState.denied);
      expect(service.isCurrent(first), isFalse);
      final second = await _grant(service);
      expect(second.changeId, isNot(first.changeId));
      expect(
        (await service.withdraw()).status,
        AiConsentChangeStatus.committed,
      );
      expect(service.state, AiConsentState.withdrawn);
      expect(service.isCurrent(second), isFalse);
      final restarted = _service(store);
      await restarted.initialize();
      expect(restarted.state, AiConsentState.withdrawn);
      expect(restarted.issueToken(), isNull);
      final third = await _grant(service);
      expect(service.isCurrent(third), isTrue);
      expect(store.stop, 'session:${third.changeId}');
      final newOwner = _service(store);
      await newOwner.initialize();
      expect(newOwner.issueToken(), isNull);
      expect(
        newOwner.snapshot.availability,
        AiConsentAvailability.confirmationRequired,
      );
      expect(
        await newOwner.confirmUse(confirmed: true),
        AiConsentUseStatus.permitted,
      );
      expect(newOwner.issueToken()!.changeId, third.changeId);
      expect(newOwner.isCurrent(third), isFalse);
    },
  );

  test('new disclosure version requires a fresh grant', () async {
    final store = _Store();
    final old = _service(store);
    final token = await _grant(old);
    final updated = _service(store, version: 2);
    await updated.initialize();
    expect(
      updated.snapshot.availability,
      AiConsentAvailability.versionMismatch,
    );
    expect(updated.issueToken(), isNull);
    expect(
      await updated.confirmUse(confirmed: true),
      AiConsentUseStatus.blocked,
    );
    expect(updated.isCurrent(token), isFalse);
    expect((await _grant(updated)).documentVersion, 2);
  });

  for (final fault in [
    'invalid JSON',
    'invalid record fields',
    'invalid marker',
    'mismatched marker',
    'readRecord',
    'readStop',
  ]) {
    test('$fault fails closed at initialization', () async {
      final store = _Store();
      await _grant(_service(store));
      switch (fault) {
        case 'invalid JSON':
          store.record = '{broken';
        case 'invalid record fields':
          store.record = store.record!.replaceFirst(
            '"documentVersion":1',
            '"documentVersion":"1"',
          );
        case 'invalid marker':
          store.stop = 'corrupt';
        case 'mismatched marker':
          store.stop = List.filled(32, 'f').join();
        default:
          store.fail.add(fault);
      }
      final service = _service(store);
      await service.initialize();
      expect(service.issueToken(), isNull);
      expect(
        service.snapshot.availability,
        fault == 'mismatched marker'
            ? AiConsentAvailability.stopped
            : AiConsentAvailability.unverified,
      );
    });
  }

  test(
    'grant waits for record reread and successful verified marker clearance',
    () async {
      final store = _Store();
      final service = _service(store);
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'readRecord' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final result = service.grant();
      await entered.future;
      expect(service.issueToken(), isNull);
      expect(store.stop, isNotNull);
      release.complete();
      expect((await result).status, AiConsentChangeStatus.committed);
      expect(store.events, [
        'writeStop',
        'readStop',
        'writeRecord',
        'readRecord',
        'readStop',
        'clearStop',
        'readStop',
        'readRecord',
      ]);
      expect(service.issueToken(), isNull);
    },
  );

  for (final writeFails in [true, false]) {
    test(
      'unconfirmed grant cannot authorize a request, write fails=$writeFails',
      () async {
        final store = _Store();
        (writeFails ? store.fail : store.ignore).add('writeRecord');
        final service = _service(store);
        expect(
          (await service.grant()).status,
          writeFails
              ? AiConsentChangeStatus.saveFailed
              : AiConsentChangeStatus.unverified,
        );
        expect(service.issueToken(), isNull);
        final restarted = _service(store);
        await restarted.initialize();
        expect(restarted.issueToken(), isNull);
      },
    );
  }

  test(
    'withdrawal stops immediately and a verified marker survives failed record write',
    () async {
      final store = _Store();
      final service = _service(store);
      final token = await _grant(service);
      store.fail.add('writeRecord');
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'writeRecord') {
          entered.complete();
          await release.future;
        }
      };
      final withdrawal = service.withdraw();
      expect(service.issueToken(), isNull);
      expect(service.isCurrent(token), isFalse);
      await entered.future;
      expect(store.stop, isNotNull);
      final stopped = _service(store);
      await stopped.initialize();
      expect(stopped.state, AiConsentState.granted);
      expect(stopped.snapshot.availability, AiConsentAvailability.stopped);
      expect(stopped.issueToken(), isNull);
      expect(
        await stopped.confirmUse(confirmed: true),
        AiConsentUseStatus.blocked,
      );
      release.complete();
      expect((await withdrawal).status, AiConsentChangeStatus.saveFailed);
      expect(service.issueToken(), isNull);
    },
  );

  for (final applied in [false, true]) {
    test(
      'failed marker clear stays blocked even when the store applied it=$applied',
      () async {
        final store = _Store();
        final service = _service(store);
        await service.withdraw();
        (applied ? store.failAfter : store.fail).add('clearStop');
        final result = await service.grant();
        expect(result.status, AiConsentChangeStatus.saveFailed);
        expect(service.issueToken(), isNull);
        expect(store.stop, isNotNull);
        final restarted = _service(store);
        await restarted.initialize();
        expect(restarted.issueToken(), isNull);
      },
    );
  }

  test(
    'total withdrawal persistence failure never auto-authorizes at restart',
    () async {
      final store = _Store();
      final service = _service(store);
      final token = await _grant(service);
      store.fail.addAll(['writeStop', 'writeRecord', 'clearStop']);
      final result = await service.withdraw();
      expect(result.status, AiConsentChangeStatus.saveFailed);
      expect(service.snapshot.availability, AiConsentAvailability.stopped);
      await service.initialize();
      expect(service.issueToken(), isNull);
      expect(service.isCurrent(token), isFalse);
      final restarted = _service(store);
      await restarted.initialize();
      expect(restarted.state, AiConsentState.granted);
      expect(
        restarted.issueToken(),
        isNull,
        reason:
            'No durable withdrawal evidence exists, but the old grant cannot activate a new session',
      );
      expect(restarted.isCurrent(token), isFalse);
    },
  );

  test('revocation invalidates an older grant waiting to publish', () async {
    final store = _Store();
    final service = _service(store);
    final entered = Completer<void>();
    final release = Completer<void>();
    store.before = (event) async {
      if (event == 'writeRecord' && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
    };
    final oldGrant = service.grant();
    await entered.future;
    final withdrawal = service.withdraw();
    expect(service.issueToken(), isNull);
    release.complete();
    expect((await oldGrant).status, AiConsentChangeStatus.superseded);
    expect((await withdrawal).status, AiConsentChangeStatus.committed);
    expect(service.state, AiConsentState.withdrawn);
    expect(store.events, isNot(contains('clearStop')));
  });

  test(
    'a newer re-consent waits for an in-flight withdrawal and uses a new ID',
    () async {
      final store = _Store();
      final service = _service(store);
      final old = await _grant(service);
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'writeStop' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final withdrawal = service.withdraw();
      await entered.future;
      final grant = service.grant();
      expect(service.issueToken(), isNull);
      release.complete();
      expect((await withdrawal).status, AiConsentChangeStatus.superseded);
      expect((await grant).status, AiConsentChangeStatus.committed);
      expect(service.issueToken(), isNull);
      expect(
        await service.confirmUse(confirmed: true),
        AiConsentUseStatus.permitted,
      );
      expect(service.issueToken()!.changeId, isNot(old.changeId));
      expect(service.isCurrent(old), isFalse);
    },
  );

  test(
    'withdrawal during marker removal prevents the older grant from authorizing',
    () async {
      final store = _Store();
      final service = _service(store);
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'clearStop') {
          entered.complete();
          await release.future;
        }
      };
      final grant = service.grant();
      await entered.future;
      final withdrawal = service.withdraw();
      expect(service.issueToken(), isNull);
      release.complete();
      expect((await grant).status, AiConsentChangeStatus.superseded);
      expect((await withdrawal).status, AiConsentChangeStatus.committed);
      expect(store.stop, isNotNull);
      expect(service.issueToken(), isNull);
    },
  );

  test(
    'an outstanding startup read cannot restore consent after withdrawal',
    () async {
      final store = _Store();
      await _grant(_service(store));
      final service = _service(store);
      final entered = Completer<void>();
      final release = Completer<void>();
      store.before = (event) async {
        if (event == 'readRecord' && !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final load = service.initialize();
      await entered.future;
      final withdrawal = service.withdraw();
      release.complete();
      await load;
      expect(service.issueToken(), isNull);
      expect((await withdrawal).status, AiConsentChangeStatus.committed);
      expect(service.state, AiConsentState.withdrawn);
    },
  );

  test(
    'preferences adapter reloads grant and retains the withdrawal marker',
    () async {
      SharedPreferences.setMockInitialValues({});
      final p = await SharedPreferences.getInstance();
      final store = PreferencesAiConsentStore(p);
      expect(() => AiConsentService.forTesting(store), throwsArgumentError);
      final service = AiConsentService(store);
      await _grant(service);
      final resumed = AiConsentService(store);
      await resumed.initialize();
      expect(resumed.issueToken(), isNull);
      expect(
        (await resumed.withdraw()).status,
        AiConsentChangeStatus.committed,
      );
      await p.reload();
      expect(p.getString(PreferencesAiConsentStore.stopKey), isNotNull);
      final restarted = AiConsentService(store);
      await restarted.initialize();
      expect(restarted.state, AiConsentState.withdrawn);
      expect(restarted.issueToken(), isNull);
    },
  );

  test(
    'an isolated consent store leaves preferences and synthetic records unchanged',
    () async {
      final previous = SharedPreferencesStorePlatform.instance;
      final spy = _PreferencesSpy();
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = spy;
      addTearDown(() {
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = previous;
      });
      final area = Directory.systemTemp.createTempSync('ai-consent-isolated-');
      addTearDown(() => area.deleteSync(recursive: true));
      final files = [
        File('${area.path}/HappinessLevelDB1_v2.csv')
          ..writeAsStringSync('synthetic daily'),
        File('${area.path}/ai_comment_log.csv')
          ..writeAsStringSync('synthetic saved comment'),
      ];
      final before =
          files
              .map((file) => (file.readAsStringSync(), file.lastModifiedSync()))
              .toList();
      final service = _service(_Store());
      await service.initialize();
      await _grant(service);
      await service.withdraw();
      expect((spy.reads, spy.writes, spy.removals), (0, 0, 0));
      expect(
        files.map((file) => (file.readAsStringSync(), file.lastModifiedSync())),
        before,
      );
    },
  );
}
