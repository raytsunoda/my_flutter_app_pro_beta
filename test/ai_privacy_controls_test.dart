import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_flutter_app_pro/gen_l10n/app_localizations.dart';
import 'package:my_flutter_app_pro/services/ai_consent.dart';
import 'package:my_flutter_app_pro/services/ai_history_store.dart';
import 'package:my_flutter_app_pro/services/managed_app_data.dart';
import 'package:my_flutter_app_pro/widgets/ai_privacy_controls.dart';

import 'support/ai_consent_fixture.dart';
import 'support/reflection_test_support.dart';

final class _Marker implements AiHistoryMarkerStore {
  @override
  Future<AiHistoryMarker?> read() async => null;

  @override
  Future<void> write(AiHistoryMarker marker) async {}
}

class _Store implements AiConsentStore {
  final delegate = TestAiConsentStore();
  bool fail = false;

  @override
  Future<String?> readRecord() => delegate.readRecord();
  @override
  Future<String?> readStopMarker() => delegate.readStopMarker();
  @override
  Future<void> writeRecord(String value) async {
    if (fail) throw StateError('synthetic operation failure');
    await delegate.writeRecord(value);
  }

  @override
  Future<void> writeStopMarker(String value) async {
    if (fail) throw StateError('synthetic operation failure');
    await delegate.writeStopMarker(value);
  }

  @override
  Future<void> clearStopMarker() => delegate.clearStopMarker();
}

const _action = ValueKey('synthetic-generation');

Future<AppLocalizations> _mount(
  WidgetTester tester,
  AiConsentService consent,
  String lang,
  VoidCallback generated,
) async {
  await consent.initialize();
  final area = Directory.systemTemp.createTempSync('e4e-ui-');
  addTearDown(() => area.deleteSync(recursive: true));
  final data = await tester.runAsync(
    () => ManagedAppData.forTesting(
      enforceGenerationPolicy: false,
      directory: area,
      consent: consent,
      markers: _Marker(),
      generate:
          (_) async => fail('UI fixture must not reach any generation service'),
      now: () => DateTime(2024, 2, 1),
      isPro: () => false,
      pickCsv: () async => null,
      shareCsv: (_) async {},
    ),
  );
  await tester.pumpWidget(
    ManagedAppScope(
      data: data!,
      child: MaterialApp(
        locale: Locale(lang),
        theme: ThemeData.dark(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder:
                (context) => ListView(
                  children: [
                    const AiPrivacyStatus(settings: true),
                    const AiPrivacyStatus(savedNotice: true),
                    TextButton(
                      key: _action,
                      onPressed: () async {
                        final request = await requestAiUse(context);
                        if (request != null && request.stop == null) {
                          generated();
                        }
                      },
                      child: const Text('Synthetic action'),
                    ),
                  ],
                ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return AppLocalizations.of(tester.element(find.byKey(_action)));
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  // Drive transitions to completion before resolving the next finder.
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  for (final lang in ['ja', 'en']) {
    testWidgets(
      '$lang formal choice, explicit use, stop and restart confirmation',
      (tester) async {
        final store = _Store();
        var owner = AiConsentService.forTesting(store);
        var generated = 0;
        final documents = mockDocumentsDirectory(
          tester,
          reflectionTestDirectory(),
        );
        var t = await _mount(tester, owner, lang, () => generated++);
        expect(find.byType(AlertDialog), findsNothing);
        expect(owner.issueToken(), isNull);
        await _tap(tester, find.byKey(_action));
        expect(find.text(t.aiConsentTitle), findsOneWidget);
        await _tap(tester, find.text(t.aiConsentDecline));
        expect(owner.state, AiConsentState.denied);
        expect(generated, 0);
        await _tap(tester, find.byKey(_action));
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
        expect(owner.state, AiConsentState.denied);
        await _tap(tester, find.byKey(_action));
        await _tap(tester, find.text(t.aiConsentAgree));
        expect(generated, 1);
        await _tap(tester, find.byKey(_action));
        expect(find.byType(AlertDialog), findsNothing);
        expect(generated, 2);

        await _tap(tester, find.text(t.aiStop));
        await _tap(
          tester,
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(t.aiStopConfirm),
          ),
        );
        expect(find.text(t.aiStopDone), findsOneWidget);
        expect(owner.issueToken(), isNull);
        expect(find.text(t.aiSavedAvailable), findsOneWidget);
        await _tap(tester, find.text(t.aiResume));
        expect(find.text(t.aiConsentTitle), findsOneWidget);
        await _tap(tester, find.text(t.aiConsentAgree));
        expect(generated, 2);

        owner = AiConsentService.forTesting(store);
        t = await _mount(tester, owner, lang, () => generated++);
        expect(owner.issueToken(), isNull);
        expect(find.byType(AlertDialog), findsNothing);
        final before = store.delegate.record;
        await _tap(tester, find.byKey(_action));
        expect(find.text(t.aiConfirmTitle), findsOneWidget);
        await _tap(tester, find.text(t.aiWithout));
        expect(store.delegate.record, before);
        expect(owner.issueToken(), isNull);
        await _tap(tester, find.byKey(_action));
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
        expect(store.delegate.record, before);
        expect(generated, 2);
        await _tap(tester, find.byKey(_action));
        await _tap(
          tester,
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(t.aiUse),
          ),
        );
        expect(generated, 3);
        expect(documents, isEmpty);
      },
    );
  }

  for (final stopping in [false, true]) {
    testWidgets(
      'storage failure does not authorize or report a completed stop ($stopping)',
      (tester) async {
        final store = _Store();
        final owner = AiConsentService.forTesting(store);
        if (stopping) {
          await owner.grant();
          await owner.confirmUse(confirmed: true);
        }
        final t = await _mount(
          tester,
          owner,
          'en',
          () => fail('do not generate'),
        );
        await _tap(
          tester,
          stopping ? find.text(t.aiStop) : find.byKey(_action),
        );
        store.fail = true;
        await _tap(
          tester,
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(stopping ? t.aiStopConfirm : t.aiConsentAgree),
          ),
        );
        expect(owner.issueToken(), isNull);
        expect(find.text(t.aiStopDone), findsNothing);
        expect(find.text(t.aiStatePaused), findsOneWidget);
        expect(
          find.text(stopping ? t.aiStopUnverified : t.aiConsentUnverified),
          findsOneWidget,
        );
      },
    );
  }

  for (final damaged in [false, true]) {
    testWidgets(
      'changed disclosure or corrupt consent uses the appropriate result ($damaged)',
      (tester) async {
        final store = _Store();
        await AiConsentService.forTesting(store).grant();
        if (damaged) store.delegate.record = 'synthetic broken record';
        final owner = AiConsentService.forTesting(store, documentVersion: 2);
        final t = await _mount(
          tester,
          owner,
          'ja',
          () => fail('do not generate'),
        );
        await _tap(tester, find.byKey(_action));
        expect(find.text(t.aiConfirmTitle), findsNothing);
        expect(
          find.text(t.aiConsentTitle),
          damaged ? findsNothing : findsOneWidget,
        );
        expect(owner.issueToken(), isNull);
      },
    );
  }
  testWidgets(
    'formal choice remains reachable on a narrow display with large type',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(370, 650));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      tester.platformDispatcher.textScaleFactorTestValue = 1.8;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final owner = AiConsentService.forTesting(_Store());
      final t = await _mount(
        tester,
        owner,
        'ja',
        () => fail('do not generate'),
      );
      await _tap(tester, find.byKey(_action));
      expect(find.text(t.aiConsentTitle), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsWidgets);
      await _tap(tester, find.text(t.aiConsentDecline));
      expect(owner.state, AiConsentState.denied);
      expect(tester.takeException(), isNull);
    },
  );
}
