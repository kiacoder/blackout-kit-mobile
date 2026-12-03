/// Tests for [VpnSessionOptions] validation.
///
/// These guard the boundary where Dart hands builder-time decisions to Android.
/// Catching a bad value here produces a message the user can act on; catching it
/// inside `VpnService.Builder` produces an opaque `IllegalArgumentException`
/// from `establish()`, or worse, a tunnel that opens and routes nothing.
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:blackout_kit_mobile/models/vpn_session_options.dart';

void main() {
  group('defaults', () {
    test('a bare options object is valid', () {
      const options = VpnSessionOptions();
      expect(options.validationError, isNull);
    });

    test('no split tunneling by default', () {
      const options = VpnSessionOptions();
      expect(options.hasSplitTunnel, isFalse);
      expect(options.usesWhitelist, isFalse);
      expect(options.effectiveAppList, isEmpty);
    });

    test('kill switch is off by default', () {
      const options = VpnSessionOptions();
      expect(options.holdTunnelOnEngineFailure, isFalse);
    });

    test('DNS is not routed through the proxy by default', () {
      const options = VpnSessionOptions();
      expect(options.routeDnsThroughProxy, isFalse);
    });
  });

  group('split tunneling precedence', () {
    test('whitelist wins when both lists are populated', () {
      const options = VpnSessionOptions(
        allowedApps: ['com.a'],
        disallowedApps: ['com.b'],
      );
      expect(options.usesWhitelist, isTrue);
      expect(options.effectiveAppList, ['com.a']);
    });

    test('blacklist is used when only it is populated', () {
      const options = VpnSessionOptions(disallowedApps: ['com.b']);
      expect(options.usesWhitelist, isFalse);
      expect(options.effectiveAppList, ['com.b']);
    });
  });

  group('app list size', () {
    test('accepts a list at the cap', () {
      final options = VpnSessionOptions(
        allowedApps: List.generate(VpnSessionOptions.maxAppsPerList, (i) => 'p$i'),
      );
      expect(options.validationError, isNull);
    });

    test('rejects a whitelist past the cap', () {
      final options = VpnSessionOptions(
        allowedApps:
            List.generate(VpnSessionOptions.maxAppsPerList + 1, (i) => 'p$i'),
      );
      expect(options.validationError, contains('Too many apps'));
    });

    test('rejects a blacklist past the cap', () {
      final options = VpnSessionOptions(
        disallowedApps:
            List.generate(VpnSessionOptions.maxAppsPerList + 1, (i) => 'p$i'),
      );
      expect(options.validationError, contains('Too many apps'));
    });
  });

  group('DNS validation', () {
    test('rejects an empty resolver list', () {
      const options = VpnSessionOptions(dnsServers: []);
      expect(options.validationError, contains('At least one DNS server'));
    });

    test('accepts IPv4 literals', () {
      const options = VpnSessionOptions(dnsServers: ['1.1.1.1', '8.8.8.8']);
      expect(options.validationError, isNull);
    });

    test('accepts IPv6 as a literal but refuses it as a tunnel resolver', () {
      // `addDnsServer` does take a v6 literal, which is what this used to
      // assert — but the interface is built with an IPv4 address only and
      // `::/0` is routed into it as a deliberate v6 kill switch, so a v6
      // resolver's queries are dropped before they leave the device. Accepting
      // one produced a tunnel that reported "connected" and resolved nothing.
      expect(VpnSessionOptions.isIpLiteral('2606:4700:4700::1111'), isTrue);
      expect(VpnSessionOptions.isTunnelDns('2606:4700:4700::1111'), isFalse);

      const options = VpnSessionOptions(dnsServers: ['2606:4700:4700::1111']);
      expect(options.validationError, contains('IPv6'));
    });

    test('direct Mihomo accepts only usable unscoped IPv6 resolvers', () {
      const valid = VpnSessionOptions(dnsServers: ['2001:db8::53', '1.1.1.1']);
      expect(valid.validationErrorFor(allowIpv6Dns: true), isNull);
      expect(valid.validationError, isNotNull);
      for (final bad in ['::', '::1', 'fe80::1', 'ff02::1', '2001:db8::53%eth0']) {
        expect(VpnSessionOptions(dnsServers: [bad])
            .validationErrorFor(allowIpv6Dns: true), isNotNull);
      }
    });

    test('rejects ambiguous or non-unicast IPv4 resolvers on every engine', () {
      for (final bad in ['0.0.0.0', '0.1.2.3', '127.0.0.1', '169.254.1.1',
        '224.0.0.1', '240.0.0.1', '255.255.255.255', '001.2.3.4']) {
        expect(VpnSessionOptions.isTunnelDns(bad), isFalse, reason: bad);
        expect(VpnSessionOptions.resolverError(bad), contains('IPv4'));
        expect(VpnSessionOptions.resolverError(bad, allowIpv6Dns: true),
            contains('IPv4'));
      }
      expect(VpnSessionOptions.isTunnelDns('192.168.1.1'), isTrue);
      expect(VpnSessionOptions.isTunnelDns('10.0.0.53'), isTrue);
    });

    test('rejects mapped IPv6 in both hex and dotted spelling', () {
      for (final bad in ['::ffff:c000:235', '::ffff:192.0.2.53']) {
        expect(VpnSessionOptions.isUsableIpv6Dns(bad), isFalse);
        expect(VpnSessionOptions.resolverError(bad, allowIpv6Dns: true), isNotNull);
      }
    });

    test('rejects a hostname, because addDnsServer only takes IPs', () {
      const options = VpnSessionOptions(dnsServers: ['dns.google']);
      expect(options.validationError, contains('not an IP address'));
    });

    test('rejects an out-of-range octet', () {
      const options = VpnSessionOptions(dnsServers: ['1.1.1.256']);
      expect(options.validationError, contains('not an IP address'));
    });

    test('rejects a truncated address', () {
      const options = VpnSessionOptions(dnsServers: ['1.1.1']);
      expect(options.validationError, contains('not an IP address'));
    });
  });

  group('channel payload', () {
    test('carries every field the native side reads', () {
      const options = VpnSessionOptions(
        allowedApps: ['com.a'],
        dnsServers: ['9.9.9.9'],
        routeDnsThroughProxy: true,
        holdTunnelOnEngineFailure: true,
      );
      final payload = options.toChannelMap();

      expect(payload['allowedApps'], ['com.a']);
      expect(payload['disallowedApps'], isEmpty);
      expect(payload['dnsServers'], ['9.9.9.9']);
      expect(payload['dns'], '9.9.9.9');
      expect(payload['routeDnsThroughProxy'], isTrue);
      expect(payload['holdTunnelOnEngineFailure'], isTrue);
    });

    test('dns mirrors the first resolver for the legacy single-value extra', () {
      const options = VpnSessionOptions(dnsServers: ['9.9.9.9', '1.1.1.1']);
      expect(options.toChannelMap()['dns'], '9.9.9.9');
    });
  });

  group('copyWith', () {
    test('replaces only the named fields', () {
      const base = VpnSessionOptions(
        allowedApps: ['com.a'],
        dnsServers: ['1.1.1.1'],
      );
      final updated = base.copyWith(holdTunnelOnEngineFailure: true);

      expect(updated.allowedApps, ['com.a']);
      expect(updated.dnsServers, ['1.1.1.1']);
      expect(updated.holdTunnelOnEngineFailure, isTrue);
    });

    test('can clear an app list', () {
      const base = VpnSessionOptions(allowedApps: ['com.a']);
      final cleared = base.copyWith(allowedApps: const []);
      expect(cleared.hasSplitTunnel, isFalse);
    });
  });

  group('toString', () {
    test('names the split tunneling mode', () {
      const whitelist = VpnSessionOptions(allowedApps: ['com.a']);
      expect(whitelist.toString(), contains('whitelist'));

      const blacklist = VpnSessionOptions(disallowedApps: ['com.a']);
      expect(blacklist.toString(), contains('blacklist'));

      const off = VpnSessionOptions();
      expect(off.toString(), contains('off'));
    });
  });
}
