import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../app/env_config.dart';
import 'app_exception.dart';
import 'result.dart';
import 'validators.dart';

typedef ApiKeyReader = Future<String?> Function();

/// Thin wrapper around package:http.
/// Adds the API key header, applies the request timeout (8 s; AI routes pass a longer one), decodes JSON and turns
/// every failure into a [Failure] so callers never see an exception.
class ApiHttpClient {
  ApiHttpClient({
    required this._baseUrl,
    required this._apiKey,
    http.Client? client,
    this._timeout = EnvConfig.requestTimeout,
  }) : _client = client ?? http.Client();

  final String Function() _baseUrl;
  final ApiKeyReader _apiKey;
  final http.Client _client;
  final Duration _timeout;

  Uri _uri(String path, [Map<String, String>? query]) {
    final base = Uri.parse(_baseUrl());
    return base.replace(
      path: '${base.path}$path',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
  }

  Future<Result<Map<String, String>>> _headers({bool auth = true, bool json = false}) async {
    final headers = <String, String>{'Accept': 'application/json'};
    if (json) headers['Content-Type'] = 'application/json';
    if (auth) {
      final key = await _apiKey();
      if (key == null || key.isEmpty) {
        return Result.failure(AppException.missingApiKey());
      }
      headers['X-API-Key'] = key;
    }
    return Result.success(headers);
  }

  Future<Result<dynamic>> get(
    String path, {
    Map<String, String>? query,
    bool auth = true,
    Duration? timeout,
  }) async {
    final headers = await _headers(auth: auth);
    return switch (headers) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) =>
        _send(() => _client.get(_uri(path, query), headers: value), timeout: timeout),
    };
  }

  Future<Result<dynamic>> post(String path, {Object? body, Duration? timeout}) async {
    final headers = await _headers(json: true);
    return switch (headers) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _send(
          () => _client.post(
            _uri(path),
            headers: value,
            body: jsonEncode(body ?? const <String, dynamic>{}),
          ),
          timeout: timeout,
        ),
    };
  }

  Future<Result<dynamic>> put(String path, {required Object body}) async {
    final headers = await _headers(json: true);
    return switch (headers) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _send(() => _client.put(_uri(path), headers: value, body: jsonEncode(body))),
    };
  }

  Future<Result<dynamic>> patch(String path, {required Object body}) async {
    final headers = await _headers(json: true);
    return switch (headers) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _send(() => _client.patch(_uri(path), headers: value, body: jsonEncode(body))),
    };
  }

  Future<Result<dynamic>> delete(String path) async {
    final headers = await _headers();
    return switch (headers) {
      Failure(:final error) => Result.failure(error),
      Success(:final value) => _send(() => _client.delete(_uri(path), headers: value), allowEmpty: true),
    };
  }

  Future<Result<dynamic>> postMultipart(
    String path, {
    required String field,
    required Uint8List bytes,
    required String filename,
    required String contentType,
    Map<String, String> fields = const {},
    Duration? timeout,
  }) async {
    final headers = await _headers();
    if (headers case Failure(:final error)) return Result.failure(error);
    final request = http.MultipartRequest('POST', _uri(path))
      ..headers.addAll(headers.valueOrNull!)
      ..fields.addAll(fields)
      ..files.add(
        http.MultipartFile.fromBytes(
          field,
          bytes,
          filename: filename,
          contentType: MediaType.parse(contentType),
        ),
      );
    final limit = timeout ?? _timeout;
    return _send(() async {
      final streamed = await _client.send(request).timeout(limit);
      return http.Response.fromStream(streamed);
    }, timeout: limit);
  }

  Future<Result<dynamic>> _send(
    Future<http.Response> Function() call, {
    bool allowEmpty = false,
    Duration? timeout,
  }) async {
    final limit = timeout ?? _timeout;
    // Also covers a saved or build-time address that never went through the Settings validator.
    final blocked = cleartextPolicyError(_baseUrl());
    if (blocked != null) return Result.failure(AppException(AppErrorType.validation, blocked));
    final http.Response response;
    try {
      response = await call().timeout(limit);
    } on TimeoutException {
      return Result.failure(AppException.timeout(limit.inSeconds));
    } on http.ClientException catch (e) {
      debugPrint('HTTP client error: ${e.runtimeType}');
      return Result.failure(AppException.network());
    } on FormatException {
      return Result.failure(AppException.invalidResponse());
    } catch (e) {
      // SocketException / HandshakeException (dart:io) land here on mobile.
      debugPrint('HTTP error: ${e.runtimeType}');
      return Result.failure(AppException.network());
    }

    Object? decoded;
    if (response.bodyBytes.isNotEmpty) {
      try {
        decoded = jsonDecode(utf8.decode(response.bodyBytes));
      } on FormatException {
        decoded = null;
      }
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      if (decoded == null) {
        // A 204 answer to DELETE has no body.
        return allowEmpty && response.bodyBytes.isEmpty
            ? Result.success(const <String, dynamic>{})
            : Result.failure(AppException.invalidResponse());
      }
      return Result.success(decoded);
    }
    return Result.failure(AppException.fromResponse(response.statusCode, decoded));
  }

  void close() => _client.close();
}
