import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../gen_l10n/app_localizations.dart';
import '../services/ai_consent.dart';
import '../services/managed_app_data.dart';
import '../services/managed_product_platform.dart';

enum _AiPrivacyState { before, active, declined, stopped, paused }

_AiPrivacyState _state(AiConsentSnapshot? snapshot) {
  if (snapshot == null) return _AiPrivacyState.paused;
  final state = snapshot.record?.state;
  return switch (snapshot.availability) {
    AiConsentAvailability.permitted => _AiPrivacyState.active,
    AiConsentAvailability.confirmationRequired ||
    AiConsentAvailability.versionMismatch => _AiPrivacyState.before,
    AiConsentAvailability.noConsent => switch (state) {
      AiConsentState.denied => _AiPrivacyState.declined,
      AiConsentState.withdrawn => _AiPrivacyState.stopped,
      _ => _AiPrivacyState.before,
    },
    AiConsentAvailability.stopped when snapshot.verifiedStop =>
      state == AiConsentState.denied
          ? _AiPrivacyState.declined
          : _AiPrivacyState.stopped,
    _ => _AiPrivacyState.paused,
  };
}

AiConsentService? _owner(BuildContext context) {
  final scope =
      context.dependOnInheritedWidgetOfExactType<ManagedAppScope>()?.data;
  return scope == null ? AiConsentRequest.legacyOwner : scope.consent;
}

AiConsentService? _currentOwner(BuildContext context) {
  final scope = ManagedAppScope.of(context);
  return scope == null ? AiConsentRequest.legacyOwner : scope.consent;
}

final _busy = Expando<bool>();
const _policyUrl = 'https://www.happiness-h3.com/privacy-policy';

void _notice(BuildContext context, String message) {
  ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(message)));
}

Widget _policyLink(
  BuildContext context,
  AppLocalizations t, {
  required bool isolated,
}) {
  final openLink = ManagedProductScope.of(context)?.platform.openLink;
  return TextButton(
    onPressed:
        isolated && openLink == null
            ? null
            : () async {
              try {
                final uri = Uri.parse(_policyUrl);
                if (openLink != null) {
                  await openLink(uri);
                } else {
                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                }
              } catch (_) {
                // Link handling is independent of the consent decision.
              }
            },
    child: Text(t.aiPrivacyPolicy),
  );
}

Future<bool?> _choice(
  BuildContext context, {
  required String title,
  required List<Widget> content,
  required String negative,
  required String positive,
}) => showDialog<bool>(
  context: context,
  builder:
      (dialog) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: content,
        ),
        actionsAlignment: MainAxisAlignment.center,
        actionsOverflowAlignment: OverflowBarAlignment.center,
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(negative, textAlign: TextAlign.center),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(positive, textAlign: TextAlign.center),
          ),
        ],
      ),
);

Widget _heading(String text) => Padding(
  padding: const EdgeInsets.only(top: 16, bottom: 4),
  child: Text(text, style: const TextStyle(fontWeight: FontWeight.bold)),
);

/// Used only by explicit generation and settings actions. No view grants access.
Future<AiConsentRequest?> requestAiUse(BuildContext context) async {
  final owner = _currentOwner(context);
  final t = AppLocalizations.of(context);
  if (owner == null) {
    _notice(context, t.aiStatePausedInfo);
    return null;
  }
  final scope = ManagedAppScope.of(context);
  bool current() =>
      context.mounted &&
      ManagedAppScope.stillCurrent(context, scope) &&
      identical(_currentOwner(context), owner);
  if (_busy[owner] == true) return null;
  if (owner.issueToken() != null) return AiConsentRequest.capture(owner);

  _busy[owner] = true;
  try {
    final previous = owner.snapshot;
    if (_state(previous) == _AiPrivacyState.paused) {
      _notice(context, t.aiStatePausedInfo);
      return null;
    }
    final short =
        previous.availability == AiConsentAvailability.confirmationRequired;
    final choice = await _choice(
      context,
      title: short ? t.aiConfirmTitle : t.aiConsentTitle,
      content:
          short
              ? [Text(t.aiConfirmBody)]
              : [
                Text(t.aiConsentIntro),
                _heading(t.aiConsentSendTitle),
                Text(t.aiConsentSend),
                const SizedBox(height: 8),
                Text(t.aiConsentName),
                _heading(t.aiConsentGenerationTitle),
                Text(t.aiConsentGeneration),
                _heading(t.aiConsentChoiceTitle),
                Text(t.aiConsentChoice),
                _policyLink(
                  context,
                  t,
                  isolated: scope != null || owner.usesIsolatedStore,
                ),
              ],
      negative: short ? t.aiWithout : t.aiConsentDecline,
      positive: short ? t.aiUse : t.aiConsentAgree,
    );
    if (!current() || owner.snapshot != previous || choice == null) return null;
    if (!choice) {
      if (short) {
        await owner.confirmUse(confirmed: false);
      } else {
        final result = await owner.deny();
        if (current() && result.status != AiConsentChangeStatus.committed) {
          _notice(context, t.aiConsentUnverified);
        }
      }
      return null;
    }
    if (!short) {
      final result = await owner.grant();
      if (!current()) return null;
      if (result.status != AiConsentChangeStatus.committed ||
          owner.snapshot != result.snapshot) {
        _notice(context, t.aiConsentUnverified);
        return null;
      }
    }
    final result = await owner.confirmUse(confirmed: true);
    if (!current()) return null;
    final request = AiConsentRequest.capture(owner);
    if (result != AiConsentUseStatus.permitted || request.stop != null) {
      _notice(context, t.aiConsentUnverified);
      return null;
    }
    return request;
  } finally {
    _busy[owner] = false;
  }
}

Future<void> _stop(BuildContext context, AiConsentService owner) async {
  final t = AppLocalizations.of(context);
  final scope = ManagedAppScope.of(context);
  bool current() =>
      context.mounted &&
      ManagedAppScope.stillCurrent(context, scope) &&
      identical(_currentOwner(context), owner);
  if (_busy[owner] == true) return;
  _busy[owner] = true;
  try {
    final previous = owner.snapshot;
    final confirmed = await _choice(
      context,
      title: t.aiStopTitle,
      content: [Text(t.aiStopBody)],
      negative: t.cancel,
      positive: t.aiStopConfirm,
    );
    if (confirmed != true || !current() || owner.snapshot != previous) return;
    final result = await owner.withdraw();
    if (!current()) return;
    _notice(
      context,
      result.status == AiConsentChangeStatus.committed &&
              owner.snapshot == result.snapshot
          ? t.aiStopDone
          : t.aiStopUnverified,
    );
  } finally {
    _busy[owner] = false;
  }
}

class AiPrivacyStatus extends StatelessWidget {
  const AiPrivacyStatus({
    super.key,
    this.settings = false,
    this.savedNotice = false,
  });
  final bool settings;
  final bool savedNotice;

  Widget _content(
    BuildContext context,
    AiConsentService? owner,
    AiConsentSnapshot? snapshot,
  ) {
    final t = AppLocalizations.of(context);
    final state = _state(snapshot);
    final transportPaused =
        ManagedAppScope.of(context)?.productionGenerationPaused ?? false;
    if (savedNotice) {
      return state == _AiPrivacyState.active && !transportPaused
          ? const SizedBox.shrink()
          : Text(t.aiSavedAvailable);
    }
    final (title, message) = switch (state) {
      _AiPrivacyState.before => (
        t.aiStateBefore,
        settings ? t.aiStateSettingsBeforeInfo : t.aiStateBeforeInfo,
      ),
      _AiPrivacyState.active when transportPaused => (
        t.aiStatePaused,
        t.aiSavedAvailable,
      ),
      _AiPrivacyState.active => (t.aiStateActive, t.aiStateActiveInfo),
      _AiPrivacyState.declined => (t.aiStateDeclined, t.aiStateDeclinedInfo),
      _AiPrivacyState.stopped => (t.aiStateStopped, t.aiStateStoppedInfo),
      _AiPrivacyState.paused => (t.aiStatePaused, t.aiStatePausedInfo),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        Text(message),
        if (settings) ...[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (owner != null &&
                  state != _AiPrivacyState.paused &&
                  state != _AiPrivacyState.active)
                OutlinedButton(
                  onPressed: () => requestAiUse(context),
                  child: Text(
                    state == _AiPrivacyState.stopped
                        ? t.aiResume
                        : snapshot?.availability ==
                            AiConsentAvailability.confirmationRequired
                        ? t.aiUse
                        : t.aiLearn,
                  ),
                ),
              if (state == _AiPrivacyState.paused)
                OutlinedButton(
                  onPressed: () => _notice(context, t.aiStatePausedInfo),
                  child: Text(t.aiCheck),
                ),
              if (owner != null &&
                  (state == _AiPrivacyState.active ||
                      state == _AiPrivacyState.paused ||
                      snapshot?.availability ==
                          AiConsentAvailability.confirmationRequired))
                OutlinedButton(
                  onPressed: () => _stop(context, owner),
                  child: Text(t.aiStop),
                ),
              _policyLink(
                context,
                t,
                isolated:
                    ManagedAppScope.of(context) != null ||
                    (owner?.usesIsolatedStore ?? false),
              ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final owner = _owner(context);
    return owner == null
        ? _content(context, null, null)
        : ValueListenableBuilder(
          valueListenable: owner.snapshots,
          builder: (context, value, _) => _content(context, owner, value),
        );
  }
}

Future<void> showPreviousAiComments(BuildContext context) {
  final t = AppLocalizations.of(context);
  return showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      scrollable: true,
      title: Text(t.aiPreviousTitle),
      content: Text(t.aiPreviousBody),
      actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: Text(t.ok))],
    ),
  );
}
