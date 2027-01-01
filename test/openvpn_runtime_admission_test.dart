import 'package:blackout_kit_mobile/models/openvpn_profile.dart';
import 'package:flutter_test/flutter_test.dart';

const base = 'client\ndev tun\nproto udp\nremote vpn.example 1194\n'
    'remote-cert-tls server\nverify-x509-name fixture name\n<ca>\nfixture\n</ca>\n';

void main() {
  test('self-contained certificate profile with interactive auth admitted', () {
    expect(OpenVpnProfile.admitsRuntime(base), isFalse);
    expect(OpenVpnProfile.admitsRuntime('${base}auth-user-pass'), isTrue);
    expect(
        OpenVpnProfile.admitsRuntime('$base<key>\nfixture\n</key>'), isFalse);
    expect(
        OpenVpnProfile.admitsRuntime(
            '$base<cert>\nfixture\n</cert>\n<key>\nfixture\n</key>'),
        isTrue);
  });

  test('static key comments do not count as key material', () {
    for (final block in ['tls-auth', 'tls-crypt', 'tls-crypt-v2']) {
      expect(
          OpenVpnProfile.admitsRuntime(
              '${base}auth-user-pass\n<$block>\n# OpenVPN static key\nfixture\n</$block>'),
          isTrue);
      expect(
          OpenVpnProfile.admitsRuntime(
              '${base}auth-user-pass\n<$block>\n# comment only\n</$block>'),
          isFalse);
    }
  });

  test('import remains broader than runtime admission', () {
    for (final directive in [
      'up /tmp/test',
      'plugin external.so',
      'script-security 2',
      'config other.ovpn',
      'ca other.crt',
      'key other.key',
      'auth-user-pass credentials.txt',
      'auth-user-pass ""',
      'management 127.0.0.1 8080',
      'unknown-option yes',
      'dev tap',
      'remote-cert-tls client',
      '<auth-user-pass>\nfixture\n</auth-user-pass>',
      '<ca>\nsecond\n</ca>',
      'auth-user-pass',
      'remote "other.example" 443',
      'remote-random-hostname',
      'peer-fingerprint aa',
      '<connection>\nremote other.example 443\n</connection>',
      '<cert>\nfixture\n</cert>',
      'verb 3 # trailing comment',
      'verb\t3',
      '# ${List.filled(4097, 'x').join()}',
      '<connection>\nremote other.example 443\nremote-cert-tls server\n</connection>',
    ]) {
      final profile = '${base}auth-user-pass\n$directive';
      expect(OpenVpnProfile.parse(profile), isNotNull);
      expect(OpenVpnProfile.admitsRuntime(profile), isFalse, reason: directive);
    }
  });

  test('every remote and default port uses the same bounded decimal policy',
      () {
    const profile = '${base}auth-user-pass\n';
    const multi = '${profile}remote 2001:db8::1 443 tcp-client\n'
        'remote backup.example 65535 udp\nrport 1194\n';
    expect(OpenVpnProfile.admitsRuntime(multi), isTrue);
    expect(
        OpenVpnProfile.admitsRuntime(multi.replaceAll('\n', '\r\n')), isTrue);
    for (final extra in [
      'remote backup.example 0',
      'remote backup.example 65536',
      'remote backup.example 0x443',
      'remote backup.example +443',
      'remote backup.example nope',
      'remote /tmp/fixture 443',
      'remote backup.example 999999999999',
      'port 0',
      'rport 65536',
      'port 443 extra',
    ]) {
      expect(OpenVpnProfile.admitsRuntime(profile + extra), isFalse,
          reason: extra);
    }
    expect(
        OpenVpnProfile.admitsRuntime(profile.replaceAll('\n', '\r')), isFalse);
  });

  test('no unverified server or empty certificate accepted', () {
    for (final profile in [
      'client\ndev tun\nremote vpn.example 443',
      base.replaceFirst('remote-cert-tls server\n', ''),
      base.replaceFirst('verify-x509-name fixture name\n', ''),
      base.replaceFirst('fixture name', 'fixture name-prefix'),
      base.replaceFirst('<ca>\nfixture\n</ca>', '<ca>\n</ca>'),
      base.replaceFirst('dev tun', 'dev tap'),
    ]) {
      expect(OpenVpnProfile.admitsRuntime(profile), isFalse);
    }
  });
}
