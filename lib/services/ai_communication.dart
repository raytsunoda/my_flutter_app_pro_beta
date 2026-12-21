import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'ai_consent.dart';
import 'ai_local_address.dart';

sealed class AiCommunicationResult {
  const AiCommunicationResult();
}

final class AiCommunicationSuccess extends AiCommunicationResult {
  const AiCommunicationSuccess._(this.comment);

  final String comment;
}

sealed class AiCommunicationFailure extends AiCommunicationResult {
  const AiCommunicationFailure();
}

final class AiCommunicationTimeout extends AiCommunicationFailure {
  const AiCommunicationTimeout();
}

final class AiCommunicationHttpError extends AiCommunicationFailure {
  const AiCommunicationHttpError(this.statusCode);

  final int statusCode;
}

final class AiCommunicationNetworkError extends AiCommunicationFailure {
  const AiCommunicationNetworkError();
}

final class AiCommunicationInvalidResponse extends AiCommunicationFailure {
  const AiCommunicationInvalidResponse();
}

final class AiCommunicationRequestTooLarge extends AiCommunicationFailure {
  const AiCommunicationRequestTooLarge();
}

final class AiCommunicationEmptyComment extends AiCommunicationFailure {
  const AiCommunicationEmptyComment();
}

final class AiCommunicationConsentBlocked extends AiCommunicationFailure {
  const AiCommunicationConsentBlocked(this.reason);

  final AiRequestStop reason;
}

final class AiCommunicationGenerationHeld extends AiCommunicationFailure {
  const AiCommunicationGenerationHeld();
}

/// Revalidates the same generation observation on every transport attempt.
final class AiGenerationSendGuard {
  const AiGenerationSendGuard(this.validate, this.isCurrent);
  final Future<bool> Function() validate;
  final bool Function() isCurrent;
  static final _zoneKey = Object();

  static AiGenerationSendGuard? get current =>
      Zone.current[_zoneKey] as AiGenerationSendGuard?;

  T run<T>(T Function() action) =>
      runZoned(action, zoneValues: {_zoneKey: this});
}

abstract final class AiCommunication {
  static const _schemaV2MaxBytes = 112 * 1024;
  static const _headers = {'Content-Type': 'application/json'};

  static String _newRequestId() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static Future<AiCommunicationResult> daily(
    String url,
    Map<String, dynamic> body, {
    required String Function(String) formatComment,
    AiLocalAddressSource? localAddress,
    http.Client Function()? clientFactory,
    bool useSchemaV2 = false,
  }) async {
    return _send(
      url,
      body,
      formatComment,
      localAddress,
      clientFactory,
      useSchemaV2,
      const Duration(seconds: 30),
      0,
    );
  }

  static Future<AiCommunicationResult> period(
    String url,
    Map<String, dynamic> body, {
    required String Function(String) formatComment,
    AiLocalAddressSource? localAddress,
    http.Client Function()? clientFactory,
    bool useSchemaV2 = false,
    bool retryOnException = true,
  }) async {
    return _send(
      url,
      body,
      formatComment,
      localAddress,
      clientFactory,
      useSchemaV2,
      const Duration(seconds: 12),
      retryOnException ? 2 : 0,
    );
  }

  static Future<AiCommunicationResult> _send(
    String url,
    Map<String, dynamic> body,
    String Function(String) formatComment,
    AiLocalAddressSource? localAddress,
    http.Client Function()? clientFactory,
    bool useSchemaV2,
    Duration timeout,
    int retries,
  ) async {
    final request = AiConsentRequest.current ?? AiConsentRequest.capture(null);
    final guard = AiGenerationSendGuard.current;
    if (guard == null && !request.isIsolated && request.stop == null) {
      return const AiCommunicationGenerationHeld();
    }
    String? requestId;
    for (var attempt = 0; ; attempt++) {
      final before = request.stop;
      if (before != null) return AiCommunicationConsentBlocked(before);
      if (guard != null && !await guard.validate()) {
        return const AiCommunicationGenerationHeld();
      }
      if (request.stop case final reason?)
        return AiCommunicationConsentBlocked(reason);
      final encoded = utf8.encode(
        jsonEncode({
          if (useSchemaV2) ...{
            'requestSchemaVersion': 2,
            'requestId': requestId ??= _newRequestId(),
          },
          for (final key in const ['kind', 'languageCode', 'prompt'])
            if (body[key] case final String value) key: value,
          if (body['aiPolicyVersion'] case final int value)
            'aiPolicyVersion': value,
        }),
      );
      if (useSchemaV2 && encoded.length > _schemaV2MaxBytes) {
        return const AiCommunicationRequestTooLarge();
      }
      void Function()? close;
      void Function()? unsubscribe;
      try {
        final AiCommunicationResult failure;
        try {
          final client = clientFactory?.call() ?? http.Client();
          var closed = false;
          close = () {
            if (closed) return;
            closed = true;
            client.close();
          };
          unsubscribe = request.onInvalidated(close);
          final beforePost = request.stop;
          if (beforePost != null)
            return AiCommunicationConsentBlocked(beforePost);
          if (guard != null && !guard.isCurrent()) {
            return const AiCommunicationGenerationHeld();
          }
          final response = await client
              .post(Uri.parse(url), headers: _headers, body: encoded)
              .timeout(timeout);
          final after = request.stop;
          if (after != null) return AiCommunicationConsentBlocked(after);
          final result = _classify(response, formatComment);
          if (result is! AiCommunicationSuccess) return result;
          final comment = await finishAiLocalAddress(
            result.comment,
            localAddress,
            request,
          );
          if (request.stop case final reason?)
            return AiCommunicationConsentBlocked(reason);
          return comment == null || comment.trim().isEmpty
              ? const AiCommunicationEmptyComment()
              : AiCommunicationSuccess._(comment);
        } on TimeoutException {
          failure = const AiCommunicationTimeout();
        } catch (_) {
          failure = const AiCommunicationNetworkError();
        }
        final after = request.stop;
        if (after != null) return AiCommunicationConsentBlocked(after);
        if (attempt == retries) return failure;
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      } finally {
        unsubscribe?.call();
        close?.call();
      }
    }
  }

  static AiCommunicationResult _classify(
    http.Response response,
    String Function(String) formatComment,
  ) {
    if (response.statusCode != 200) {
      return AiCommunicationHttpError(response.statusCode);
    }
    try {
      final data = jsonDecode(response.body);
      if (data is! Map<String, dynamic>) {
        return const AiCommunicationInvalidResponse();
      }
      final value = data['comment'] ?? data['text'];
      if (value is! String) return const AiCommunicationInvalidResponse();

      final text = value.trim();
      if (text.isEmpty) return const AiCommunicationEmptyComment();
      final formatted = formatComment(text);
      return formatted.trim().isEmpty
          ? const AiCommunicationEmptyComment()
          : AiCommunicationSuccess._(formatted);
    } catch (_) {
      return const AiCommunicationInvalidResponse();
    }
  }
}
