import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The Android demo build: the permissions it needs, no cleartext to the internet, and no key inside the APK.
void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
  final nsc = File('android/app/src/main/res/xml/network_security_config.xml').readAsStringSync();

  test('the manifest asks for internet (server + map tiles) and location, and points at the network config', () {
    for (final permission in ['INTERNET', 'ACCESS_FINE_LOCATION', 'ACCESS_COARSE_LOCATION']) {
      expect(manifest, contains('android.permission.$permission'));
    }
    expect(manifest, contains('android:networkSecurityConfig="@xml/network_security_config"'));
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
  });

  test('cleartext is off by default and on only for the exact local machine names', () {
    final xml = nsc.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
    expect(xml, contains('<base-config cleartextTrafficPermitted="false">'));
    expect(RegExp('cleartextTrafficPermitted="true"').allMatches(xml), hasLength(1));
    final domains = RegExp(r'<domain includeSubdomains="false">([^<]+)</domain>')
        .allMatches(xml)
        .map((m) => m.group(1))
        .toSet();
    expect(domains, {'localhost', '127.0.0.1', '10.0.2.2'});
    expect(xml, isNot(contains('includeSubdomains="true"')));
  });

  test('no build variant overrides the network policy with an allow-all copy', () {
    for (final variant in ['debug', 'profile']) {
      expect(File('android/app/src/$variant/res/xml/network_security_config.xml').existsSync(), isFalse);
      final m = File('android/app/src/$variant/AndroidManifest.xml');
      if (m.existsSync()) expect(m.readAsStringSync(), isNot(contains('usesCleartextTraffic="true"')));
    }
  });

  test('no API key ships in the APK: only fonts are bundled and the key is read from secure storage only', () {
    // Line endings differ by checkout (CRLF with core.autocrlf on Windows, LF on Linux CI).
    final pubspec = File('pubspec.yaml').readAsStringSync().replaceAll('\r\n', '\n');
    final assets = RegExp(r'^  assets:\n((?:    - .+\n)+)', multiLine: true).firstMatch(pubspec)!.group(1)!;
    expect(assets.trim().split('\n').map((l) => l.trim()), ['- assets/fonts/']);
    final bundled = Directory('assets').listSync(recursive: true).whereType<File>();
    expect(bundled.where((f) => !RegExp(r'[\\/]fonts[\\/][^\\/]+\.(ttf|txt)$').hasMatch(f.path)), isEmpty);
    final defines = <String>[];
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      defines.addAll(RegExp(r"fromEnvironment\('([A-Z_]+)'").allMatches(f.readAsStringSync()).map((m) => m.group(1)!));
    }
    expect(defines, ['API_BASE_URL']);
  });
}
