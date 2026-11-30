/// Adopting a running DNS-only session must not look like a normal tunnel.
///
/// A DNS-only interface has no config and no core. The generic adopt path
/// matched no config, then called `_fetchConnectedIP()`, which dials the core's
/// SOCKS inbound — an inbound that does not exist in this mode. Six retries
/// with 1..5s delays meant ~15 seconds of nothing after a cold start, and the
/// UI showed a connected state it could not describe.
library;

import 'dart:async';

import 'package:blackout_kit_mobile/controllers/connection_controller.dart';
import 'package:blackout_kit_mobile/services/debug_service.dart';
import 'package:blackout_kit_mobile/services/dns_leak_prevention_service.dart';
import 'package:blackout_kit_mobile/services/kill_switch_service.dart';
import 'package:blackout_kit_mobile/services/split_tunneling_service.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:blackout_kit_mobile/services/vpn_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';

class _DnsOnlyVpn extends VPNService {
  int connectedIpCalls = 0;

  @override
  Future<Map<String, dynamic>> getStatus() async => {
        'isRunning': true,
        'name': 'Blackout DNS',
        'protocol': 'dns',
        'connectedAtMs': DateTime.now().millisecondsSinceEpoch,
      };

  @override
  Future<String?> getConnectedIP() async {
    connectedIpCalls++;
    return null;
  }
}

class _NormalVpn extends VPNService {
  int connectedIpCalls = 0;

  @override
  Future<Map<String, dynamic>> getStatus() async => {
        'isRunning': true,
        'name': 'Somewhere',
        'protocol': 'vless',
        'connectedAtMs': DateTime.now().millisecondsSinceEpoch,
      };

  @override
  Future<String?> getConnectedIP() async {
    connectedIpCalls++;
    return null;
  }
}

class _ControlledVpn extends VPNService {
  final consent = Completer<bool>();
  int prepares = 0;
  int starts = 0;
  int stops = 0;
  bool fail = false;

  @override
  Future<bool> prepare() {
    prepares++;
    return consent.future;
  }

  @override
  Future<bool> connectDnsOnly(List<String> servers) async {
    starts++;
    if (fail) throw StateError('synthetic failure');
    return true;
  }

  @override
  Future<bool> disconnect() async {
    stops++;
    return true;
  }
}

class _ResolverSelection extends DNSLeakPreventionService {
  final List<String> selection;
  _ResolverSelection(this.selection);

  @override
  List<String> get selectedResolvers => selection;
}

ConnectionController _controller(VPNService vpn, {DNSLeakPreventionService? dns}) => ConnectionController(
      vpnService: vpn,
      testerService: TesterService(),
      killSwitchService: KillSwitchService(),
      dnsLeakPreventionService: dns ?? DNSLeakPreventionService(),
      splitTunnelingService: SplitTunnelingService(),
      debugService: DebugService(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('DNS-only admission serializes consent, connect and disconnect', () async {
    final vpn = _ControlledVpn();
    final controller = _controller(vpn);
    addTearDown(controller.onClose);
    final pending = controller.connectDnsOnly();
    expect(controller.operationInFlight, isTrue);
    expect(await controller.connectDnsOnly(), isFalse);
    expect(await controller.disconnect(), isFalse);
    expect(vpn.prepares, 1);
    expect(vpn.stops, 0);
    vpn.consent.complete(true);
    expect(await pending, isTrue);
    expect(controller.operationInFlight, isFalse);
    expect(vpn.starts, 1);
    expect(await controller.connectDnsOnly(), isFalse);
    expect(vpn.starts, 1);
  });

  test('mixed invalid inventory is refused before consent', () async {
    final vpn = _ControlledVpn();
    final controller = _controller(vpn,
        dns: _ResolverSelection(['1.1.1.1', '::ffff:c000:235']));
    addTearDown(controller.onClose);
    expect(await controller.connectDnsOnly(), isFalse);
    expect(vpn.prepares, 0);
    expect(vpn.starts, 0);
    expect(controller.operationInFlight, isFalse);
    expect(controller.isDnsOnly.value, isFalse);
  });

  test('DNS-only failed connect releases operation guard for retry', () async {
    final vpn = _ControlledVpn()..fail = true;
    final controller = _controller(vpn);
    addTearDown(controller.onClose);
    vpn.consent.complete(true);
    expect(await controller.connectDnsOnly(), isFalse);
    expect(controller.operationInFlight, isFalse);
    expect(controller.isDnsOnly.value, isFalse);
    vpn.fail = false;
    expect(await controller.connectDnsOnly(), isTrue);
    expect(vpn.starts, 2);
  });

  test('uptime pauses when hidden and resumes without resetting elapsed time', () async {
    final controller = _controller(_DnsOnlyVpn());
    addTearDown(controller.onClose);
    await controller.reconcileWithNativeService();
    expect(controller.debugUptimeTimerActive, isTrue);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(controller.debugUptimeTimerActive, isFalse);
    final elapsed = controller.connectionUptime.value;
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugUptimeTimerActive, isTrue);
    expect(controller.connectionUptime.value, greaterThanOrEqualTo(elapsed));
    expect(controller.isConnected, isTrue);
    expect(controller.isDnsOnly.value, isTrue);
  });

  test('connection adoption while hidden cannot restart uptime timer', () async {
    final controller = _controller(_DnsOnlyVpn());
    addTearDown(controller.onClose);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await controller.reconcileWithNativeService();
    expect(controller.isConnected, isTrue);
    expect(controller.debugUptimeTimerActive, isFalse);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await Future<void>.delayed(Duration.zero);
    expect(controller.debugUptimeTimerActive, isFalse);
    expect(controller.debugLivenessTimerActive, isFalse);
  });

  test('a DNS-only session is adopted as DNS-only, with no exit lookup',
      () async {
    final vpn = _DnsOnlyVpn();
    final controller = _controller(vpn);

    await controller.reconcileWithNativeService();

    expect(controller.isConnected, isTrue);
    expect(controller.isDnsOnly.value, isTrue,
        reason: 'the session must be described as DNS-only, not as a tunnel');
    expect(controller.selectedConfig.value, isNull);
    expect(vpn.connectedIpCalls, 0,
        reason: 'a DNS-only interface has no exit to resolve');
  });

  test('a normal tunnel still resolves its exit', () async {
    final vpn = _NormalVpn();
    final controller = _controller(vpn);

    await controller.reconcileWithNativeService();

    expect(controller.isConnected, isTrue);
    expect(controller.isDnsOnly.value, isFalse);
    expect(vpn.connectedIpCalls, greaterThan(0));
  });
}
