import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:smart_irrigation/app/env_config.dart';
import 'package:smart_irrigation/core/app_exception.dart';
import 'package:smart_irrigation/core/http_client.dart';

void main() {
  group('server address', () {
    test('the web default is 127.0.0.1:8000; the Android emulator default stays 10.0.2.2:8000', () {
      expect(EnvConfig.defaultBaseUrlFor(web: true, override: ''), 'http://127.0.0.1:8000');
      expect(EnvConfig.defaultBaseUrlFor(web: false, override: ''), 'http://10.0.2.2:8000');
    });

    test('a saved emulator address is ignored on the web (it can only time out there)', () {
      expect(EnvConfig.effectiveBaseUrl('http://10.0.2.2:8000', web: true, override: ''), 'http://127.0.0.1:8000');
      expect(EnvConfig.effectiveBaseUrl(' http://10.0.2.2:8000/ ', web: true, override: ''), 'http://127.0.0.1:8000');
      expect(EnvConfig.effectiveBaseUrl(null, web: true, override: ''), 'http://127.0.0.1:8000');
      expect(EnvConfig.effectiveBaseUrl('', web: true, override: ''), 'http://127.0.0.1:8000');
    });

    test('any other saved address is kept, and the emulator address is kept off the web', () {
      expect(EnvConfig.effectiveBaseUrl('http://192.168.1.10:8000', web: true, override: ''), 'http://192.168.1.10:8000');
      expect(EnvConfig.effectiveBaseUrl('http://10.0.2.2:8000', web: false, override: ''), 'http://10.0.2.2:8000');
    });

    test('a build-time override wins over the platform default', () {
      expect(EnvConfig.defaultBaseUrlFor(web: true, override: 'http://10.1.1.5:8000'), 'http://10.1.1.5:8000');
    });

    test('the requests go to the address the settings show (no hidden 10.0.2.2)', () async {
      Uri? sent;
      final client = ApiHttpClient(
        baseUrl: () => EnvConfig.effectiveBaseUrl('http://10.0.2.2:8000', web: true, override: ''),
        apiKey: () async => 'k' * 32,
        client: MockClient((request) async {
          sent = request.url;
          return http.Response('{"status":"ok"}', 200);
        }),
      );
      await client.get('/health', auth: false);
      expect(sent.toString(), 'http://127.0.0.1:8000/health');
    });

    test('the timeout message suggests checking the server address', () async {
      final client = ApiHttpClient(
        baseUrl: () => 'http://127.0.0.1:8000',
        apiKey: () async => null,
        client: MockClient((_) => Completer<http.Response>().future),
        timeout: const Duration(milliseconds: 20),
      );
      final result = await client.get('/health', auth: false);
      final error = result.errorOrNull!;
      expect(error.type, AppErrorType.timeout);
      expect(error.message, contains('تحقق من عنوان الخادم'));
      expect(error.message, contains('127.0.0.1:8000'));
    });
  });
}
