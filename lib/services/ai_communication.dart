import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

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

final class AiCommunicationEmptyComment extends AiCommunicationFailure {
  const AiCommunicationEmptyComment();
}

abstract final class AiCommunication {
  static const _headers = {'Content-Type': 'application/json'};

  static Future<AiCommunicationResult> daily(
    String url,
    Map<String, dynamic> body, {
    required String Function(String) formatComment,
  }) async {
    final http.Response response;
    try {
      response = await http
          .post(Uri.parse(url), headers: _headers, body: jsonEncode(body))
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      return const AiCommunicationTimeout();
    } catch (_) {
      return const AiCommunicationNetworkError();
    }
    return _classify(response, formatComment);
  }

  static Future<AiCommunicationResult> period(
    String url,
    Map<String, dynamic> body, {
    required String Function(String) formatComment,
  }) async {
    const retries = 2;
    for (var attempt = 0; ; attempt++) {
      http.Client? client;
      try {
        final AiCommunicationResult failure;
        try {
          client = http.Client();
          final response = await client
              .post(Uri.parse(url), headers: _headers, body: jsonEncode(body))
              .timeout(const Duration(seconds: 12));
          return _classify(response, formatComment);
        } on TimeoutException {
          failure = const AiCommunicationTimeout();
        } catch (_) {
          failure = const AiCommunicationNetworkError();
        }
        if (attempt == retries) return failure;
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      } finally {
        client?.close();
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
