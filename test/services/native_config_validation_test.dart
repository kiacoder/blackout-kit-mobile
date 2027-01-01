import 'dart:convert';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/services/vpn_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late VPNService service;
  late List<MethodCall> calls;

  setUp(() {
    service = VPNService();
    calls = [];
    messenger.setMockMethodCallHandler(VPNService.platform, (call) async {
      calls.add(call);
      return {'valid': true, 'code': 'OK', 'message': 'Synthetic checker'};
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(VPNService.platform, null));

  MihomoConfig profile(Map<String, dynamic> fields) =>
      MihomoConfig.fromDocument(jsonEncode({'proxies': [], ...fields}))!;

  test('malformed routing containers never reach native validation', () async {
    for (final fields in <Map<String, dynamic>>[
      {'proxy-groups': {}},
      {
        'proxy-groups': ['private-canary']
      },
      {'rules': 'MATCH,DIRECT'},
      {
        'rules': ['MATCH,DIRECT', 42]
      },
      {
        'rules': ['   ']
      },
      {
        'sub-rules': {'branch': 'MATCH,DIRECT'}
      },
      {'sub-rules': []},
      {
        'proxy-providers': {
          'p': {'type': 'http', 'url': 'https:private-canary'}
        }
      },
      {
        'dns': {'enhanced-mode': 'fake-ip'}
      },
    ]) {
      final config = profile(fields);
      expect(config.buildRuntimeJson, throwsArgumentError);
      final result = await service.validateNativeConfiguration(config);
      expect(result['valid'], isFalse);
      expect(result['code'], 'PROFILE_REFUSED');
      expect(result.toString(), isNot(contains('private-canary')));
    }
    expect(calls, isEmpty);
  });

  test('advanced rule structures pass unchanged to native checker', () async {
    final config = profile({
      'proxy-groups': [
        {
          'name': 'pick',
          'type': 'select',
          'proxies': ['DIRECT', 'REJECT']
        }
      ],
      'rules': ['DOMAIN,fixture.invalid,pick', 'MATCH,REJECT'],
      'sub-rules': {
        'branch': ['DOMAIN,other.invalid,DIRECT']
      },
    });
    final result = await service.validateNativeConfiguration(config);
    expect(result['valid'], isTrue);
    expect(calls, hasLength(1));
    expect(calls.single.method, 'validateEngineConfig');
    expect(calls.single.arguments['engine'], 'mihomo');
    expect(calls.single.arguments['config'],
        config.buildRuntimeJson(socksPort: VPNService.defaultSocksPort));
    final runtime = jsonDecode(calls.single.arguments['config']) as Map;
    for (final field in ['rules', 'sub-rules', 'proxy-groups']) {
      expect(runtime[field], config.document[field]);
    }
    expect(service.status, VPNStatus.disconnected);
  });

  test('native checker unavailable does not become a successful result',
      () async {
    messenger.setMockMethodCallHandler(VPNService.platform, (_) async {
      throw PlatformException(code: 'BUSY', message: 'private-canary');
    });
    final result = await service.validateNativeConfiguration(profile({}));
    expect(result['valid'], isFalse);
    expect(result.toString(), isNot(contains('private-canary')));
  });
}
