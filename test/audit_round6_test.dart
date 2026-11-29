/// Regression tests for the second mobile audit round.
///
/// Parsing bugs get behavioural tests; the rest are structural, in the same
/// style as verify_structural_claims_test.dart, because they live in widget or
/// Kotlin code where a unit test is not practical.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/services/singbox_config.dart';
import 'package:blackout_kit_mobile/services/xray_config.dart';

String _source(String relative) =>
    File('${Directory.current.path}/$relative').readAsStringSync();

void main() {
  group('BKM-014 plain Shadowsocks credentials are percent-decoded', () {
    test('an encoded @ in the password survives parsing', () {
      // SIP002 allows a non-base64 userinfo. This branch skipped the shared
      // decoder, so the server received "pa%40ss" instead of "pa@ss".
      final config = ConfigParser.parse('ss://aes-256-gcm:pa%40ss@d.com:8388')
          as ShadowsocksConfig;

      expect(config.method, 'aes-256-gcm');
      expect(config.password, 'pa@ss');
    });

    test('an encoded colon in the password is decoded too', () {
      final config = ConfigParser.parse('ss://aes-128-gcm:a%3Ab@d.com:8388')
          as ShadowsocksConfig;
      expect(config.password, 'a:b');
    });
  });

  group('BKM-013 VMess SNI falls back to host', () {
    test('serverName comes from host when sni is absent', () {
      // VMess links from a CDN usually carry the domain in `host` and leave
      // `sni` empty; without the fallback no serverName was emitted and the
      // handshake presented the bare IP.
      final payload = {
        'v': '2',
        'ps': 'cdn',
        'add': '104.16.0.1',
        'port': '443',
        'id': '11111111-1111-1111-1111-111111111111',
        'aid': '0',
        'net': 'ws',
        'host': 'cdn.example.com',
        'path': '/ws',
        'tls': 'tls',
      };
      final uri = 'vmess://${base64.encode(utf8.encode(jsonEncode(payload)))}';
      final config = ConfigParser.parse(uri) as VmessConfig;

      final doc = const XrayConfigBuilder().build(config);
      final stream = (doc['outbounds'] as List).first['streamSettings']
          as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;

      expect(tls['serverName'], 'cdn.example.com');
    });
  });

  group('BKM-001 the capability report matches what Dart can build', () {
    test('the native list advertises only buildable sing-box protocols', () {
      final kt = _source(
        'android/app/src/main/kotlin/com/blackoutkit/vpn/EngineCatalogue.kt',
      );
      final advertised = RegExp(
        r'val singboxProtocols\s*=\s*listOf\(([^)]*)\)',
      ).firstMatch(kt);
      expect(advertised, isNotNull);
      expect(kt, matches(RegExp(
        r'"singboxProtocols"\s+to\s+if\s*\(singboxAvailable\)\s*\{\s*singboxProtocols\s*\}\s*else\s*\{\s*emptyList<String>\(\)\s*\}',
      )));

      final names = RegExp(r'"([a-z0-9]+)"')
          .allMatches(advertised!.group(1)!)
          .map((m) => m.group(1)!)
          .toSet();

      // Every advertised protocol must be one kSingboxProtocols can describe,
      // otherwise connect() sends no config and the engine runs a stale file.
      expect(names.difference(kSingboxProtocols.toSet()), isEmpty);
      expect(names, kSingboxProtocols.toSet());
    });

    test('the native start path refuses a missing config document', () {
      final kt = _source(
        'android/app/src/main/kotlin/com/blackoutkit/vpn/BlackoutVpnService.kt',
      );
      final subprocess = kt
          .split('private fun startSingboxSubprocess(')
          .last
          .split('private inner class DnsSetup')
          .first;
      final refusal = RegExp(
        r'singboxConfig\.isNullOrBlank\(\)\s*->\s*\{[^}]*\bfalse\s*\}',
      );
      expect(
        refusal.hasMatch(subprocess),
        isTrue,
        reason: 'a null config must not fall through to the stale-file path',
      );
      expect(subprocess.indexOf('singboxConfig.isNullOrBlank()'),
          lessThan(subprocess.indexOf('EngineRunner.start(')));
      expect(subprocess, contains('json = singboxConfig'));
      final runner = _source(
        'android/app/src/main/kotlin/com/blackoutkit/vpn/EngineRunner.kt',
      );
      expect(runner, contains('MihomoJsonEncoding.forNative(runtime)'));
      expect(runner, contains('configOwner.stage(directory, encoded)'));
      expect(runner, contains('secureMihomoConfig(json, socksPort, auth)'));
      expect(runner, contains('configOwner.release()'));
    });

    test('connect() refuses a protocol that yields no config', () {
      final dart = _source('lib/services/vpn_service.dart');
      expect(dart.contains('xrayJson == null && singboxJson == null'), isTrue);
      expect(dart.contains('cannot dial'), isTrue);
    });
  });

  group('BKM-005 TCP failures do not exclude VPN attempts', () {
    test('every eligible config remains in the real-connect scan queue', () {
      final src = _source('lib/controllers/connection_controller.dart');
      expect(src.contains('final knownFailed = <String>{};'), isFalse);
      expect(
        src.contains('never suppress a real VPN attempt'),
        isTrue,
        reason: 'TCP reachability does not establish protocol viability',
      );
    });
  });

  group('BKM-006 validation is not presented as parsing', () {
    test('the editor validates before saving and names the reason', () {
      final src = _source('lib/screens/config_editor_screen.dart');
      expect(src.contains('parsed.validate()'), isTrue);
      expect(src.contains('Incomplete Config'), isTrue);
      expect(src.contains('Could Not Save'), isTrue);
    });
  });

  group('BKM-012 the Paste button uses the multi-config path', () {
    test('paste does not call ConfigParser.parse directly', () {
      final src = _source('lib/screens/config_import_screen.dart');
      // The label is translated now, so it is `'paste'.tr` rather than a
      // literal - the assertion is about the handler, not the wording.
      final pasteAt = src.indexOf("label: Text('paste'.tr)");
      expect(pasteAt, greaterThan(-1));
      // The handler sits just above the label.
      final window = src.substring(
        (pasteAt - 900).clamp(0, pasteAt),
        pasteAt,
      );
      expect(window.contains('_parsePayload(text)'), isTrue);
      expect(window.contains('ConfigParser.parse('), isFalse);
    });
  });

  group('BKM-016 deleting a config reports the storage result', () {
    test('the controller does not swallow a failed delete', () {
      final src = _source('lib/controllers/config_controller.dart');
      expect(src.contains('final removed = await configService.deleteConfig'), isTrue);
      expect(src.contains('if (!removed)'), isTrue);
    });
  });

  group('BKM-009 split tunneling is bound to the real connection state', () {
    test('app wiring attaches the probe', () {
      final src = _source('lib/main.dart');
      expect(src.contains('bindConnectionState('), isTrue);
    });
  });
}
