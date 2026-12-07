import 'dart:async';

import 'ai_consent.dart';

typedef AiLocalAddress = ({String? name, String languageCode});
typedef AiLocalAddressSource = FutureOr<AiLocalAddress> Function();

/// Changes only a recognized leading salutation, leaving the body intact.
String applyAiLocalAddress(String comment, AiLocalAddress address) {
  if (comment.trim().isEmpty) return comment;
  final english = address.languageCode.toLowerCase().startsWith('en');
  final suffix = RegExp(r'(?:さん|さま|様|ちゃん|くん|君)$');
  var name = (address.name ?? '')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceFirst(RegExp(r'[\s,.:;!?、。！？：，]+$'), '');
  String? honorific;
  final ending = suffix.firstMatch(name);
  if (ending != null) {
    final value = ending.group(0)!;
    honorific = value;
    do {
      name = name.substring(0, name.length - value.length).trimRight();
    } while (name.endsWith(value));
  }
  final greeting = english || name.isEmpty ? name : '$name${honorific ?? 'さん'}';
  final names = [
    if (name.isNotEmpty) ...[
      '${name}さん',
      '${name}さま',
      '${name}様',
      '${name}ちゃん',
      '${name}くん',
      '${name}君',
      name,
    ],
    if (english) 'User' else 'ユーザーさん',
    if (!english) 'あなたさん',
  ];
  final alternatives = names.map(RegExp.escape).join('|');
  final prefix = english ? r'(?:(?:Dear|To|Hi|Hello) +)?' : '';
  final punctuation = english ? r'[,.:;!?]' : r'[、。！？：，,.:;!?]';
  final leading = RegExp(
    '^$prefix(?:$alternatives)'
    r'[ \t\u3000]*(?:'
    '$punctuation'
    r'|\r?\n)',
    caseSensitive: !english,
  );
  var body = comment;
  while (true) {
    final match = leading.firstMatch(body);
    if (match == null) break;
    body = body.substring(match.end).trimLeft();
  }
  if (name.isEmpty || body.isEmpty) return body;
  return english ? 'Hi $name. $body' : '$greeting、$body';
}

/// Reads local settings only after a valid response, with the original request.
Future<String?> finishAiLocalAddress(
  String comment,
  AiLocalAddressSource? source,
  AiConsentRequest request,
) async {
  if (request.stop != null) return null;
  if (source == null || comment.trim().isEmpty) return comment;
  try {
    final address = await source();
    if (request.stop != null) return null;
    return applyAiLocalAddress(comment, address);
  } catch (_) {
    // A local settings or formatting failure must not retry the HTTP request.
    return request.stop == null ? comment : null;
  }
}
