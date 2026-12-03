import 'dart:async';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/services/engine_capability_policy.dart';
import 'package:blackout_kit_mobile/services/vpn_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';

class _CapabilityVpn extends VPNService {
  EngineAvailability availability = const EngineAvailability.unknown();
  bool fail = false;

  @override
  Future<EngineAvailability> getEngineInfo() async {
    if (fail) throw StateError('Capability probe failed');
    return availability;
  }
}

class _DelayedCapabilityVpn extends VPNService {
  int calls = 0;
  Completer<EngineAvailability> response = Completer<EngineAvailability>();

  @override
  Future<EngineAvailability> getEngineInfo() {
    calls++;
    return response.future;
  }
}

VlessConfig fixture(String address, {String? host, String network = 'tcp'}) =>
    VlessConfig(
        name: 'fixture',
        rawUri: 'fixture-$address',
        uuid: '11111111-1111-1111-1111-111111111111',
        address: address,
        port: 443,
        host: host,
        network: network);

void main() {
  test(
      'concurrent capability callers share a probe and subsequent calls refresh',
      () async {
    final vpn = _DelayedCapabilityVpn();
    final policy = EngineCapabilityPolicy(vpn, Logger());
    final config = fixture('fixture.invalid');
    final first = policy.ensureEngineAvailability();
    final second = policy.servableConfigs([config]);
    final third = policy.engineRefusal(config);
    expect(vpn.calls, 1);
    vpn.response.complete(EngineAvailability.fromMap({
      'xrayAvailable': true,
      'xrayProtocols': ['vless'],
    }));
    await first;
    expect(await second, [config]);
    expect(await third, isNull);
    vpn.response = Completer<EngineAvailability>();
    final fresh = policy.engineRefusal(config);
    expect(vpn.calls, 2);
    vpn.response.complete(EngineAvailability.fromMap({}));
    expect(await fresh, isNotNull);
  });

  test('a failed shared probe releases the refresh slot', () async {
    final vpn = _DelayedCapabilityVpn();
    final policy = EngineCapabilityPolicy(vpn, Logger());
    final config = fixture('fixture.invalid');
    final first = policy.ensureEngineAvailability();
    final second = policy.servableConfigs([config]);
    vpn.response.completeError(StateError('fixture failure'));
    await first;
    expect(await second, [config]);
    expect(vpn.calls, 1);
    vpn.response = Completer<EngineAvailability>();
    final retry = policy.ensureEngineAvailability();
    expect(vpn.calls, 2);
    vpn.response.complete(EngineAvailability.fromMap({}));
    await retry;
    expect(policy.isProtocolSupported('vless'), isFalse);
  });

  test('static refusal remains effective when capability discovery fails',
      () async {
    final vpn = _CapabilityVpn()..fail = true;
    final policy = EngineCapabilityPolicy(vpn, Logger());
    for (final address in [
      '172.2.0.1',
      '172.200.0.1',
      '172.32.0.1',
      '172.15.0.1',
      '203.0.113.1',
      '2001:db8::1'
    ]) {
      expect(await policy.engineRefusal(fixture(address)), isNotNull,
          reason: address);
    }
    for (final address in [
      '172.16.0.1',
      '172.20.0.1',
      '172.31.0.1',
      '10.0.0.1',
      '192.168.0.1',
      '127.0.0.1'
    ]) {
      expect(await policy.engineRefusal(fixture(address)), isNull,
          reason: address);
    }
    expect(
        await policy.engineRefusal(fixture('fixture.invalid', network: 'quic')),
        isNotNull);
    expect(
        await policy.engineRefusal(fixture('203.0.113.1', host: '2001:db8::1')),
        isNotNull);
    expect(
        await policy.engineRefusal(
            fixture('203.0.113.1', host: 'fixture.invalid', network: 'ws')),
        isNull);
  });

  test('known capability updates are visible and a failed refresh retains them',
      () async {
    final vpn = _CapabilityVpn();
    final policy = EngineCapabilityPolicy(vpn, Logger());
    expect(policy.isProtocolSupported('wireguard'), isTrue);
    vpn.availability = EngineAvailability.fromMap({
      'xrayAvailable': true,
      'xrayProtocols': ['vless'],
    });
    await policy.ensureEngineAvailability();
    expect(policy.isProtocolSupported('vless'), isTrue);
    expect(policy.isProtocolSupported('wireguard'), isFalse);
    vpn.fail = true;
    await policy.ensureEngineAvailability();
    expect(policy.isProtocolSupported('wireguard'), isFalse);
    expect(await policy.servableConfigs(<Config>[]), isEmpty);
  });
}
