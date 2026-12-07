import 'package:flutter/material.dart';

import '../gen_l10n/app_localizations.dart';
import '../l10n/strings.dart';
import '../services/ai_history_store.dart';
import '../services/managed_app_data.dart';

class AiCommentBulkDeleteScreen extends StatelessWidget {
  const AiCommentBulkDeleteScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final data =
        ManagedAppScope.resolve<ManagedAppData>(
          context,
          null,
          (scope) => scope,
        ).value;
    if (data == null) return ManagedAppScope.unavailable(context);
    return _BulkDeletionPage(key: ObjectKey(data), data: data);
  }
}

class _BulkDeletionPage extends StatefulWidget {
  const _BulkDeletionPage({super.key, required this.data});

  final ManagedAppData data;

  @override
  State<_BulkDeletionPage> createState() => _BulkDeletionPageState();
}

class _BulkDeletionPageState extends State<_BulkDeletionPage> {
  static const _types = ['daily', 'weekly', 'monthly'];
  final _selected = <String>{};
  ManagedAiHistoryView? _view;
  bool _busy = false;
  bool _loading = true;
  int _readRequest = 0;

  ManagedAiHistoryReader get _reader => widget.data.reader;
  bool get _current =>
      mounted && ManagedAppScope.stillCurrent(context, widget.data);
  bool get _visible => _current && ModalRoute.of(context)?.isCurrent != false;

  @override
  void initState() {
    super.initState();
    _reader.changes.addListener(_historyChanged);
    _refresh();
  }

  @override
  void dispose() {
    _reader.changes.removeListener(_historyChanged);
    super.dispose();
  }

  void _historyChanged() {
    if (!_current) return;
    if (_reader.updating) {
      ++_readRequest;
      setState(() {
        _view = null;
        _loading = true;
      });
    } else {
      _refresh();
    }
  }

  Future<void> _refresh() async {
    final request = ++_readRequest;
    final view = await _reader.read();
    if (!_current || request != _readRequest || !_reader.isCurrent(view))
      return;
    setState(() {
      _view = view;
      _loading = false;
      _selected.removeWhere((type) => view.bulkDeletionKeys(type) == null);
    });
  }

  Map<String, String> _labels(S s) => {
    'daily': s.tabDaily,
    'weekly': s.tabWeekly,
    'monthly': s.tabMonthly,
  };

  Future<bool> _confirm(String title, Widget content, String action) async {
    var answered = false;
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) {
            void close(bool answer) {
              if (answered || ModalRoute.of(dialogContext)?.isCurrent != true)
                return;
              answered = true;
              Navigator.pop(dialogContext, answer);
            }

            return AlertDialog(
              scrollable: true,
              title: Text(title),
              content: content,
              actions: [
                TextButton(
                  onPressed: () => close(false),
                  child: Text(AppLocalizations.of(dialogContext).cancel),
                ),
                TextButton(
                  onPressed: () => close(true),
                  style: TextButton.styleFrom(
                    foregroundColor: Theme.of(dialogContext).colorScheme.error,
                  ),
                  child: Text(action),
                ),
              ],
            );
          },
        ) ==
        true;
  }

  Future<void> _delete() async {
    final view = _view;
    if (!_visible || _busy || view == null || !view.available) return;
    final targets = <String, Set<AiHistoryKey>>{};
    for (final type in _types.where(_selected.contains)) {
      final keys = view.bulkDeletionKeys(type);
      if (keys == null) return;
      targets[type] = keys;
    }
    final keys = targets.values.expand((keys) => keys).toSet();
    if (keys.isEmpty) return;
    final all = targets.length == _types.length;
    final t = AppLocalizations.of(context);
    final labels = _labels(S.of(context));
    setState(() => _busy = true);

    String? message;
    try {
      if (!await _confirm(
            all ? t.aiBulkDeleteConfirmAll : t.aiBulkDeleteConfirmSelected,
            Text(
              [
                for (final entry in targets.entries)
                  t.aiBulkDeleteTypeCount(
                    labels[entry.key]!,
                    entry.value.length,
                  ),
                t.aiBulkDeleteTotal(keys.length),
                '',
                t.aiBulkDeleteWarning,
              ].join('\n'),
            ),
            t.aiBulkDeleteContinue,
          ) ||
          !_visible)
        return;
      if (!await _confirm(
            t.aiBulkDeleteFinalTitle,
            Text(
              '${all ? t.aiBulkDeleteFinalAll(keys.length) : t.aiBulkDeleteFinalSelected(keys.length)}\n\n'
              '${t.aiBulkDeleteFinalWarning(keys.length)}',
            ),
            t.aiDeleteCommentAction,
          ) ||
          !_visible)
        return;

      final outcome = await widget.data.writer.deleteViewedComments(view, keys);
      if (!_current) return;
      message = switch (outcome) {
        AiHistoryCommitStatus.blocked => t.aiBulkDeleteChanged,
        AiHistoryCommitStatus.failedBeforeReplacement => t.aiBulkDeleteFailed,
        _ => t.aiBulkDeleteUnverified,
      };
      if (outcome == AiHistoryCommitStatus.committed ||
          outcome == AiHistoryCommitStatus.committedPendingCleanup) {
        final latest = await _reader.read();
        if (!_current) return;
        if (keys.every(
          (key) =>
              latest.classifyKey(key.date, key.type) ==
              AiHistoryKeyStatus.deleted,
        )) {
          message = t.aiBulkDeleteDone(keys.length);
          setState(_selected.clear);
        }
      }
    } on Exception {
      message = t.aiBulkDeleteUnverified;
    } on StateError {
      message = t.aiBulkDeleteUnverified;
    } finally {
      if (_current) {
        setState(() => _busy = false);
        if (message != null && _visible) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context);
    final labels = _labels(S.of(context));
    final view = _view;
    final counts = {
      for (final type in _types) type: view?.bulkDeletionKeys(type)?.length,
    };
    final total = _selected.fold<int>(
      0,
      (total, type) => total + (counts[type] ?? 0),
    );
    return Scaffold(
      appBar: AppBar(title: Text(t.aiBulkDeleteTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_loading) const LinearProgressIndicator(),
          if (!_loading && view?.available != true)
            Text(t.aiBulkDeleteHistoryUnavailable),
          if (view?.available == true) ...[
            for (final type in _types)
              CheckboxListTile(
                key: ValueKey(type),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  counts[type] != null
                      ? t.aiBulkDeleteTypeCount(labels[type]!, counts[type]!)
                      : '${labels[type]} — ${t.aiBulkDeleteTypeUnavailable}',
                ),
                value: _selected.contains(type),
                onChanged:
                    _busy || counts[type] == null
                        ? null
                        : (selected) {
                          setState(() {
                            if (selected == true) {
                              _selected.add(type);
                            } else {
                              _selected.remove(type);
                            }
                          });
                        },
              ),
            Text(t.aiBulkDeleteTotal(total)),
          ],
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton(
              onPressed: _busy || total == 0 ? null : _delete,
              child: Text(t.aiDeleteCommentAction),
            ),
          ),
        ],
      ),
    );
  }
}
