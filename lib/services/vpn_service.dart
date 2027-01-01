/// VPN service for platform channel integration.
/// Bridges to native Android VPN service and iOS NEVPNManager.
/// Handles connect, disconnect, and status checks.
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:logger/logger.dart';
import '../models/config.dart';
import '../models/openvpn_profile.dart';
import 'openvpn_credentials.dart';
import '../models/vpn_session_options.dart';
import 'xray_config.dart';
import 'singbox_config.dart';

enum VPNStatus {
  disconnected,
  connecting,
  connected,
  disconnecting,
  error,
}

class VPNService {
  static const platform = MethodChannel('com.blackoutkit.vpn/service');
  final Logger _log;

  VPNStatus _status = VPNStatus.disconnected;
  String? _connectedConfigHash;
  String? _lastError;

  /// Fires on every status the native service pushes.
  ///
  /// Without this hook the pushed statuses only updated this object's private
  /// `_status` while the UI kept rendering "Connected" with a ticking uptime
  /// over a tunnel that had already died, been revoked by the system, or been
  /// replaced by another VPN app. The controller subscribes to reconcile.
  void Function(String status, String? error)? onStatusChanged;

  /// Loopback port the bundled engine exposes its SOCKS listener on.
  /// Must match BlackoutVpnService.DEFAULT_SOCKS_PORT on the native side.
  static const int defaultSocksPort = 10808;

  /// TUN interface MTU. Must match BlackoutVpnService.VPN_MTU.
  ///
  /// 1400 rather than 1500: the payload is re-encapsulated, so a full-size
  /// inner packet plus outer IP/TCP/TLS (or QUIC) headers exceeds a 1500-byte
  /// path and either fragments or black-holes. The failure mode is silent —
  /// large responses stall while small ones work.
  static const int tunMtu = 1400;

  /// Address the Xray netstack answers on. Must share a subnet with
  /// BlackoutVpnService.VPN_ADDRESS_V4 (10.111.222.1/30) or replies written
  /// back into the tunnel are dropped by the interface.
  static const String tunGatewayCidr = '10.111.222.2/30';

  VPNService({Logger? logger}) : _log = logger ?? Logger();

  VPNStatus get status => _status;
  String? get connectedConfigHash => _connectedConfigHash;
  String? get lastError => _lastError;
  bool get isConnected => _status == VPNStatus.connected;

  /// Initialize platform channel listeners
  void initialize() {
    platform.setMethodCallHandler(_handleMethodCall);
    _log.i('VPNService initialized');
  }

  /// Android requires explicit user consent before the first tunnel.
  /// Returns true when consent is already granted or the user just granted it.
  /// Ask for the Android 13+ notification permission so the VPN status
  /// notification is actually shown. Returns false when the grant was refused
  /// or no activity is available to prompt with.
  Future<bool> requestNotificationPermission() async {
    try {
      final result =
          await platform.invokeMethod<bool>('requestNotificationPermission');
      return result ?? false;
    } catch (e) {
      return false;
    }
  }

  Future<void>? _startupNotificationPermission;

  /// Request the notification grant after drawing the initial UI. Keep VPN
  /// consent serialized with it, even if a connect is requested immediately.
  Future<void> scheduleStartupNotificationPermission() {
    final existing = _startupNotificationPermission;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _startupNotificationPermission = completion.future;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await requestNotificationPermission();
      } catch (_) {
        // Notification permission is optional; do not block VPN consent.
      } finally {
        completion.complete();
      }
    });
    return completion.future;
  }

  Future<bool> prepare() async {
    try {
      final startup = _startupNotificationPermission;
      if (startup != null) await startup;
      final result = await platform.invokeMethod<bool>('prepare');
      return result ?? false;
    } on PlatformException catch (e) {
      _lastError = e.message ?? e.code;
      _log.e('VPN prepare failed');
      return false;
    } catch (e) {
      _lastError = e.toString();
      _log.e('VPN prepare failed');
      return false;
    }
  }

  /// Which engines this build can actually run.
  ///
  /// Lets the UI grey out protocols with no bundled engine instead of letting
  /// the user pick one and hit a dead end.
  Future<EngineAvailability> getEngineInfo() async {
    try {
      final result = await platform.invokeMethod<Map>('getEngineInfo');
      if (result == null) return const EngineAvailability.unknown();
      return EngineAvailability.fromMap(Map<String, dynamic>.from(result));
    } catch (e) {
      _log.w('Could not read engine info');
      return const EngineAvailability.unknown();
    }
  }

  /// Runs the installed engine checker, not merely the document parser.
  /// Does not start a VPN or claim that any server is reachable.
  Future<Map<String, dynamic>> validateNativeConfiguration(Config config) async {
    String engine;
    String document;
    try {
      if (config is MihomoConfig) {
        engine = 'mihomo';
        document = config.buildRuntimeJson(socksPort: defaultSocksPort);
      } else if (isSingboxProtocol(config.protocol)) {
        engine = 'sing-box';
        document = const SingboxConfigBuilder().buildJson(config);
      } else {
        return {'valid': false, 'code': 'CHECK_UNAVAILABLE',
          'message': 'No standalone native checker is exposed for this profile.'};
      }
    } on ArgumentError {
      // Builder exceptions may include profile values. Return a fixed message
      // rather than echoing imported credentials or native configuration.
      return {'valid': false, 'code': 'PROFILE_REFUSED',
        'message': 'This profile contains invalid or unsupported runtime options.'};
    } on FormatException {
      return {'valid': false, 'code': 'PROFILE_REFUSED',
        'message': 'This profile cannot be encoded for the installed engine.'};
    }
    try {
      final value = await platform.invokeMethod<Map>('validateEngineConfig',
          {'engine': engine, 'config': document});
      return value == null
          ? {'valid': false, 'message': 'Native checker returned no result.'}
          : Map<String, dynamic>.from(value);
    } on PlatformException {
      return {'valid': false, 'message': 'Native checker is busy or unavailable.'};
    } on MissingPluginException {
      return {'valid': false, 'message': 'Native checker is unavailable on this platform.'};
    }
  }

  /// Start a DNS-only session: change the resolver, route nothing.
  ///
  /// No config is needed and no core is started — the native side creates a
  /// `VpnService` interface with the resolvers attached and **no routes**, so
  /// ordinary traffic keeps using the physical network while every app's name
  /// lookups move to [servers]. This is the "I only want a different DNS" case
  /// that used to require a full tunnel.
  ///
  /// [servers] must be IPv4 literals; `VpnSessionOptions.validationError`
  /// enforces the same rule for the tunnel path.
  Future<bool> connectDnsOnly(List<String> servers) async {
    final usable = List<String>.of(servers);
    final problem = VpnSessionOptions(dnsServers: usable).validationError;
    if (problem != null) {
      _status = VPNStatus.error;
      _lastError = problem;
      _log.e('Refusing DNS-only connect: invalid resolver inventory');
      return false;
    }

    try {
      _status = VPNStatus.connecting;
      _log.i('Starting DNS-only session');

      final result = await platform.invokeMethod('connectDnsOnly', {
        'protocol': 'dns',
        'displayName': 'Blackout DNS',
        'socksPort': defaultSocksPort,
        'dns': usable.first,
        'dnsServers': usable,
        'routeDnsThroughProxy': false,
        'holdTunnelOnEngineFailure': false,
        'allowedApps': const <String>[],
        'disallowedApps': const <String>[],
      });

      if (result == true) {
        _status = VPNStatus.connected;
        _lastError = null;
        _log.i('DNS-only session up');
        return true;
      }
      _status = VPNStatus.error;
      _lastError = 'The DNS-only session failed to start';
      return false;
    } on PlatformException catch (e) {
      _status = VPNStatus.error;
      _lastError = e.message ?? e.code;
      _log.e('Platform error starting DNS-only');
      return false;
    } catch (e) {
      _status = VPNStatus.error;
      _lastError = e.toString();
      _log.e('Error starting DNS-only');
      return false;
    }
  }

  /// Connect to VPN using config
  ///
  /// [options] carries the split tunneling, DNS and kill switch decisions. They
  /// are builder-time inputs, so they must be supplied here rather than applied
  /// afterwards — `Builder.establish()` freezes them into the tunnel.
  Future<bool> connect(Config config, {VpnSessionOptions? options}) =>
      _connect(config, options: options);

  Future<bool> connectAuthenticatedOpenVpn(OpenVpnConfig config,
      OpenVpnCredentials credentials, {VpnSessionOptions? options}) async {
    try {
      return await _connect(config, options: options, credentials: credentials);
    } finally {
      credentials.clear();
    }
  }

  Future<bool> _connect(Config config, {VpnSessionOptions? options,
      OpenVpnCredentials? credentials}) async {
    try {
      final session =
          options ?? VpnSessionOptions(dnsServers: dnsServersForConfig(config));

      final allowIpv6Dns = config is MihomoConfig &&
          Platform.isAndroid &&
          (await getEngineInfo()).mihomoDirectIpv6Available;
      final configProblem = session.validationErrorFor(allowIpv6Dns: allowIpv6Dns);
      if (configProblem != null) {
        _status = VPNStatus.error;
        _lastError = configProblem;
        _log.e('Refusing to connect');
        return false;
      }

      _lastError = null;
      _status = VPNStatus.connecting;
      _log.i('Connecting to config');

      // Xray-family protocols are carried by the in-process core, which needs a
      // complete config document rather than loose credentials.
      String? nativeTunnelConfig;
      if (Platform.isAndroid &&
          (config is WireGuardConfig || config is AmneziaWGConfig)) {
        final engines = await getEngineInfo();
        final nativeAvailable = config is AmneziaWGConfig
            ? engines.nativeAmneziawgAvailable
            : engines.nativeWireguardAvailable;
        if (nativeAvailable) {
          // Preserve all peers and modern AWG fields from the original profile.
          // Native parsing rejects unsupported directives rather than dropping them.
          nativeTunnelConfig = config.rawUri;
        } else if (config is AmneziaWGConfig) {
          _status = VPNStatus.error;
          _lastError = engines.restartRequiredProtocols.contains(config.protocol)
              ? 'Fully restart the app before switching VPN runtime families.'
              : 'AmneziaWG requires an enabled private native-tunnel build.';
          return false;
        }
      }
      String? openVpnConfig;
      if (config is OpenVpnConfig) {
        final availability = await getEngineInfo();
        if (!Platform.isAndroid || !availability.openVpnAvailable ||
            !OpenVpnProfile.admitsRuntime(config.configContent)) {
          _status = VPNStatus.error;
          _lastError = 'OpenVPN requires a private Android candidate, a self-contained profile with exact verify-x509-name rule.';
          return false;
        }
        final profile = OpenVpnProfile.parse(config.configContent);
        final interactive = profile?.directives.contains('auth-user-pass') == true;
        final hasCert = profile?.inlineBlocks.contains('cert') == true;
        final hasKey = profile?.inlineBlocks.contains('key') == true;
        if (profile == null || !profile.inlineBlocks.contains('ca') ||
            hasCert != hasKey || (!interactive && !hasCert)) {
          _status = VPNStatus.error;
          _lastError = 'OpenVPN requires an inline CA and either a certificate/key pair or interactive authentication.';
          return false;
        }
        final encryptedKey = OpenVpnProfile.needsKeyPassword(config.configContent);
        if ((interactive || encryptedKey) &&
            credentials?.validFor(interactive: interactive, encryptedKey: encryptedKey) != true) {
          _status = VPNStatus.error;
          _lastError = 'OpenVPN requires authentication material. Connect directly to enter credentials.';
          return false;
        }
        openVpnConfig = config.configContent;
      }
      String? mihomoJson;
      if (config is MihomoConfig) {
        final availability = await getEngineInfo();
        if (!Platform.isAndroid || !availability.mihomoAvailable) {
          _status = VPNStatus.error;
          _lastError = 'Mihomo requires an experimental Android build with a verified native artifact.';
          return false;
        }
        try {
          mihomoJson = config.buildRuntimeJson(socksPort: defaultSocksPort);
        } on ArgumentError catch (e) {
          _status = VPNStatus.error;
          _lastError = e.message.toString();
          return false;
        }
      }
      String? xrayJson;
      if (nativeTunnelConfig == null && isXrayProtocol(config.protocol)) {
        try {
          xrayJson = XrayConfigBuilder(
            socksPort: defaultSocksPort,
            mtu: tunMtu,
            gatewayCidr: tunGatewayCidr,
            dnsServers: session.dnsServers,
            routeDnsThroughProxy: session.routeDnsThroughProxy,
          ).buildJson(config);
        } on ArgumentError catch (e) {
          _status = VPNStatus.error;
          _lastError = e.message?.toString() ?? e.toString();
          _log.e('Refusing to build an Xray config');
          return false;
        }
      }

      // sing-box-family protocols are carried by the bundled sing-box binary.
      //
      // On iOS the ONLY core is libbox inside the tunnel extension, and it
      // serves the whole kLibboxProtocols set — including the Xray-family
      // protocols. So on that platform every config goes out as a sing-box
      // document built in libbox mode; on Android nothing changes.
      String? singboxJson;
      final wantLibbox = Platform.isIOS;
      if (nativeTunnelConfig == null && (wantLibbox || isSingboxProtocol(config.protocol))) {
        try {
          singboxJson = SingboxConfigBuilder(
            socksPort: defaultSocksPort,
            dnsServers: session.dnsServers,
            routeDnsThroughProxy: session.routeDnsThroughProxy,
            libboxMode: wantLibbox,
          ).buildJson(config);
        } on ArgumentError catch (e) {
          _status = VPNStatus.error;
          _lastError = e.message?.toString() ?? e.toString();
          _log.e('Refusing to build a sing-box config');
          return false;
        }
      }

      // Android now carries an embedded libbox core as well (same pinned
      // grammar as iOS): the native layer prefers it over the subprocess
      // runner. The subprocess config above stays as the last-resort
      // fallback, so an old core that cannot serve a document still works.
      String? libboxJson;
      if (nativeTunnelConfig == null && Platform.isAndroid && kSingboxProtocols.contains(config.protocol)) {
        try {
          libboxJson = SingboxConfigBuilder(
            socksPort: defaultSocksPort,
            dnsServers: session.dnsServers,
            routeDnsThroughProxy: session.routeDnsThroughProxy,
            libboxMode: true,
          ).buildJson(config);
        } on ArgumentError {
          _log.w(
              'libbox-mode config refused');
        }
      }

      // Every tunnel is carried by one of the two cores, and each needs a
      // config document built here. A protocol that produces neither is one
      // this build cannot dial - say so instead of handing the native layer a
      // connect request it will serve from a stale config file.
      if (nativeTunnelConfig == null && openVpnConfig == null && xrayJson == null && singboxJson == null && mihomoJson == null) {
        _status = VPNStatus.error;
        _lastError = 'This build cannot dial "${config.protocol}" configs. '
            'Use a VLESS, VMess, Trojan, Shadowsocks, Hysteria2, TUIC or AnyTLS '
            'config, or update the app.';
        _log.e('Refusing to connect');
        return false;
      }

      _lastError = null;
      final result = await platform.invokeMethod('connect', {
        'protocol': config.protocol,
        'displayName': config.displayName,
        'address': config.address,
        'port': config.port,
        'rawUri': config.rawUri,
        // Loopback port for engines that bridge the TUN through SOCKS.
        'socksPort': defaultSocksPort,
        ...session.toChannelMap(),
        if (xrayJson != null) 'xrayConfig': xrayJson,
        if (singboxJson != null) 'singboxConfig': singboxJson,
        if (libboxJson != null) 'libboxConfig': libboxJson,
        if (mihomoJson != null) 'mihomoConfig': mihomoJson,
        if (openVpnConfig != null) 'openVpnConfig': openVpnConfig,
        if (openVpnConfig != null && session.routeDnsThroughProxy)
          'openVpnCustomDns': session.dnsServers,
        if (openVpnConfig != null && credentials != null) ...{
          'openVpnUsername': credentials.username,
          'openVpnPassword': credentials.password,
          'openVpnKeyPassword': credentials.keyPassword,
        },
        if (nativeTunnelConfig != null) 'nativeTunnelConfig': nativeTunnelConfig,
      });

      if (result == true) {
        _status = VPNStatus.connected;
        _connectedConfigHash = config.getHash();
        _lastError = null;
        _log.i('Connected to config');
        return true;
      } else {
        _status = VPNStatus.error;
        _lastError = 'The tunnel failed to come up';
        _log.e('Failed to connect');
        return false;
      }
    } on PlatformException catch (e) {
      // The native side reports the real reason (missing engine, revoked
      // consent, establish() failure) instead of a generic error.
      _status = VPNStatus.error;
      _lastError = config is OpenVpnConfig ? 'OpenVPN connection failed.' : e.message ?? e.code;
      _log.e('Platform error connecting');
      return false;
    } catch (e) {
      _status = VPNStatus.error;
      _lastError = config is OpenVpnConfig ? 'OpenVPN connection failed.' : e.toString();
      _log.e('Error connecting');
      return false;
    }
  }

  /// DNS servers to hand the core, taken from the config where it specifies any.
  ///
  /// Non-literal entries (a profile may carry a hostname resolver) and IPv6
  /// entries are dropped: `VpnSessionOptions.validationError` refuses anything
  /// that is not an IPv4 literal, and the tunnel has no IPv6 address, so a v6
  /// resolver would be black-holed. Letting one through would either block the
  /// whole connect or produce a tunnel with no working DNS.
  static List<String> dnsServersForConfig(Config config) {
    final dns = switch (config) {
      WireGuardConfig c when c.dns.isNotEmpty => c.dns,
      AmneziaWGConfig c when c.dns != null && c.dns!.isNotEmpty => c.dns!,
      _ => '',
    };
    if (dns.isEmpty) return const ['1.1.1.1', '8.8.8.8'];

    final parsed = dns
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && VpnSessionOptions.isTunnelDns(e))
        .toList();
    return parsed.isEmpty ? const ['1.1.1.1', '8.8.8.8'] : parsed;
  }

  /// Disconnect from VPN
  Future<bool> disconnect() async {
    try {
      _status = VPNStatus.disconnecting;
      _log.i('Disconnecting VPN');

      final result = await platform.invokeMethod('disconnect');

      if (result == true) {
        _status = VPNStatus.disconnected;
        _connectedConfigHash = null;
        _log.i('Disconnected from VPN');
        return true;
      } else {
        _status = VPNStatus.error;
        _log.e('Failed to disconnect');
        return false;
      }
    } on PlatformException {
      _status = VPNStatus.error;
      _log.e('Platform error disconnecting');
      return false;
    } catch (e) {
      _status = VPNStatus.error;
      _log.e('Error disconnecting');
      return false;
    }
  }

  /// Check if VPN is running
  Future<bool> isRunning() async {
    try {
      final result = await platform.invokeMethod('isRunning');
      return result == true;
    } on PlatformException {
      _log.e('Platform error checking status');
      return false;
    } catch (e) {
      _log.e('Error checking status');
      return false;
    }
  }

  /// Get current VPN status
  Future<Map<String, dynamic>> getStatus() async {
    try {
      final result = await platform.invokeMethod<Map>('getStatus');
      return Map<String, dynamic>.from(result ?? {});
    } on PlatformException {
      _log.e('Platform error getting status');
      return {};
    } catch (e) {
      _log.e('Error getting status');
      return {};
    }
  }

  /// Get current connected IP (if available)
  Future<String?> getConnectedIP() async {
    try {
      final result = await platform.invokeMethod<String>('getConnectedIP');
      return result;
    } on PlatformException {
      _log.e('Platform error getting IP');
      return null;
    } catch (e) {
      _log.e('Error getting IP');
      return null;
    }
  }

  // ── Headless probe engine (site check) ──────────────────────────────────
  //
  // These three methods run a *second* core instance that serves a loopback
  // SOCKS inbound only — no VpnService, no tun fd, no consent dialog — so a
  // candidate config can be exercised end to end before it is selected.
  // Refuses with BUSY while the live tunnel is up: both share the singleton
  // XrayEngine, and a probe must never tear the tunnel down.

  /// Starts the headless probe core with [xrayConfig] (must be a SOCKS-only
  /// config — `XrayConfigBuilder(tunEnabled: false)`). Returns false with a
  /// reason in [lastError] when the core refuses the config.
  /// Starts the headless probe core.
  ///
  /// Exactly one document is expected: an Xray config for the Xray-family
  /// protocols, a sing-box config for hysteria2/tuic/anytls. The probe used to
  /// take only the Xray document, so the site check had nothing to send for
  /// the sing-box protocols and reported them unsupported.
  Future<bool> probeStart({
    String? xrayConfig,
    String? singboxConfig,
    int socksPort = 10809,
  }) async {
    try {
      final result = await platform.invokeMethod<bool>('probeStart', {
        if (xrayConfig != null) 'xrayConfig': xrayConfig,
        if (singboxConfig != null) 'singboxConfig': singboxConfig,
        'socksPort': socksPort,
      });
      return result ?? false;
    } on PlatformException catch (e) {
      _lastError = e.message ?? e.code;
      _log.w('Probe start failed');
      return false;
    }
  }

  /// Stops the headless probe core. Safe to call when nothing is running.
  Future<void> probeStop() async {
    try {
      await platform.invokeMethod('probeStop');
    } catch (_) {
      _log.w('Probe stop failed');
    }
  }

  /// Fetches [urls] through the probe core's loopback SOCKS inbound.
  /// Returns one map per URL: {host, ok, statusCode, latencyMs, error}.
  Future<List<Map<String, dynamic>>> probeSites(
    int socksPort,
    List<String> urls, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      final result = await platform.invokeMethod<List>('probeSites', {
        'socksPort': socksPort,
        'urls': urls,
        'timeoutMs': timeout.inMilliseconds,
      });
      if (result == null) return const [];
      return result.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } on PlatformException {
      _log.w('Site check failed');
      return const [];
    }
  }

  /// Fetches [url] through the live tunnel's loopback SOCKS inbound and
  /// returns the response body, or null on any failure.
  ///
  /// Used for the exit-address geo lookup: a direct request from this app
  /// would bypass the tunnel (the app is a disallowed application of its own
  /// VPN) and describe the wrong location.
  Future<String?> tunnelFetch(
    String url, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      return await platform.invokeMethod<String>('tunnelFetch', {
        'url': url,
        'socksPort': defaultSocksPort,
        'timeoutMs': timeout.inMilliseconds,
      });
    } on PlatformException {
      _log.w('Tunnel fetch failed');
      return null;
    } catch (e) {
      _log.w('Tunnel fetch failed');
      return null;
    }
  }

  /// Handle method calls from native side
  Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onStatusChanged':
        final status = call.arguments['status'] as String?;
        _handleStatusChange(status, error: call.arguments['error'] as String?);
        break;
      case 'onError':
        final error = call.arguments['error'] as String?;
        _handleError(error);
        break;
      default:
        _log.w('Unknown method');
    }
  }

  void _handleStatusChange(String? status, {String? error}) {
    switch (status) {
      case 'connected':
        _status = VPNStatus.connected;
        _log.i('VPN status changed: connected');
        break;
      case 'disconnected':
        _status = VPNStatus.disconnected;
        _connectedConfigHash = null;
        _log.i('VPN status changed: disconnected');
        break;
      case 'reconnecting':
      case 'connecting':
        _status = VPNStatus.connecting;
        _log.i('VPN status changed: connecting');
        break;
      case 'disconnecting':
        _status = VPNStatus.disconnecting;
        _log.i('VPN status changed: disconnecting');
        break;
      case 'blocked':
        // The kill switch held the tunnel open after the engine died. Traffic
        // is being dropped on purpose; this is not a clean disconnect.
        _status = VPNStatus.error;
        _lastError = 'The VPN interface is retained after failure. '
            'System lockdown is needed for full protection.';
        _log.w('VPN status changed: blocked (kill switch holding the tunnel)');
        break;
      case 'cleanup_pending':
      case 'error':
        // The engine died with the kill switch OFF and the tunnel was torn
        // down. This used to fall into default and be ignored, leaving the
        // UI showing "Connected" with a ticking uptime over a dead tunnel.
        _status = VPNStatus.error;
        _lastError = (error != null && error.isNotEmpty)
            ? error
            : 'The VPN engine stopped unexpectedly. Reconnect to try again.';
        _log.e('VPN status changed: error');
        break;
      default:
        _log.w('Unknown status');
    }
    // Always notify — including 'disconnected' and the failure statuses.
    try {
      onStatusChanged?.call(status ?? 'unknown', _lastError);
    } catch (_) {
      _log.w('Status listener threw');
    }
  }

  void _handleError(String? error) {
    _status = VPNStatus.error;
    _log.e('VPN error');
  }
}

/// What this build can actually connect.
///
/// Reported by the native layer so the UI can stop offering protocols that have
/// no bundled engine. [isKnown] is false when the platform channel is absent
/// (iOS, tests, desktop), in which case callers should not grey anything out.
class EngineAvailability {
  final bool isKnown;
  final bool runtimeRestartRequired;
  final List<String> restartRequiredProtocols;
  final bool packagedCapabilities;
  final bool xrayAvailable;
  final String? xrayVersion;
  final List<String> xrayProtocols;
  final bool singboxAvailable;
  final String? singboxVersion;
  final bool mihomoAvailable;
  final bool mihomoDirectIpv6Available;
  final bool openVpnAvailable;
  final bool nativeWireguardAvailable;
  final bool nativeAmneziawgAvailable;
  final List<String> singboxProtocols;

  /// Protocols the native layer has explicitly declared unusable.
  final List<String> unavailableProtocols;

  /// Profile formats accepted for local configuration, even when this build
  /// has no connection runtime for them yet.
  final List<String> configurableProtocols;

  /// Endpoint-gated profiles whose server contract or endpoint is not yet ready.
  final List<String> endpointGatedProtocols;

  const EngineAvailability({
    required this.isKnown,
    this.runtimeRestartRequired = false,
    this.restartRequiredProtocols = const [],
    this.packagedCapabilities = false,
    required this.xrayAvailable,
    required this.xrayVersion,
    required this.xrayProtocols,
    required this.singboxAvailable,
    this.singboxVersion,
    this.mihomoAvailable = false,
    this.mihomoDirectIpv6Available = false,
    this.openVpnAvailable = false,
    this.nativeWireguardAvailable = false,
    this.nativeAmneziawgAvailable = false,
    required this.singboxProtocols,
    required this.unavailableProtocols,
    this.configurableProtocols = const [],
    this.endpointGatedProtocols = const [],
  });

  const EngineAvailability.unknown()
      : isKnown = false,
        runtimeRestartRequired = false,
        restartRequiredProtocols = const [],
        packagedCapabilities = false,
        xrayAvailable = false,
        xrayVersion = null,
        xrayProtocols = const [],
        singboxAvailable = false,
        mihomoAvailable = false,
        mihomoDirectIpv6Available = false,
        openVpnAvailable = false,
        nativeWireguardAvailable = false,
        nativeAmneziawgAvailable = false,
        singboxVersion = null,
        singboxProtocols = const [],
        unavailableProtocols = const [],
        configurableProtocols = const [],
        endpointGatedProtocols = const [];

  factory EngineAvailability.fromMap(Map<String, dynamic> map) {
    List<String> strings(String key) =>
        (map[key] as List?)?.map((e) => e.toString()).toList() ?? const [];
    return EngineAvailability(
      isKnown: true,
      runtimeRestartRequired: map['runtimeRestartRequired'] == true,
      restartRequiredProtocols: strings('restartRequiredProtocols'),
      packagedCapabilities: map['capabilitySource'] == 'packaged',
      xrayAvailable: map['xrayAvailable'] == true,
      xrayVersion: map['xrayVersion'] as String?,
      xrayProtocols: strings('xrayProtocols'),
      singboxAvailable: map['singboxAvailable'] == true,
      singboxVersion: map['singboxVersion'] as String?,
      mihomoAvailable: map['mihomoAvailable'] == true,
      mihomoDirectIpv6Available: map['mihomoAvailable'] == true &&
          map['mihomoDirectIpv6Available'] == true,
      openVpnAvailable: map['openVpnAvailable'] == true,
      nativeWireguardAvailable: map['nativeWireguardAvailable'] == true,
      nativeAmneziawgAvailable: map['nativeAmneziawgAvailable'] == true,
      singboxProtocols: strings('singboxProtocols'),
      unavailableProtocols: strings('unavailableProtocols'),
      configurableProtocols: strings('configurableProtocols'),
      endpointGatedProtocols: strings('endpointGatedProtocols'),
    );
  }

  /// Every protocol this build can serve.
  List<String> get supportedProtocols => [
        if (xrayAvailable) ...xrayProtocols,
        if (singboxAvailable) ...singboxProtocols,
        if (mihomoAvailable) 'mihomo',
        if (openVpnAvailable) 'openvpn',
        if (nativeWireguardAvailable) 'wireguard',
        if (nativeAmneziawgAvailable) 'amneziawg',
      ];

  bool canConnect(String protocol) =>
      isKnown ? supportedProtocols.contains(protocol) : true;

  /// Human-readable summary, e.g. for a settings or about screen.
  String get summary {
    if (!isKnown) {
      return 'Engine support could not be determined on this platform.';
    }
    if (supportedProtocols.isEmpty) {
      return runtimeRestartRequired
          ? 'Restart the app before switching VPN runtime families.'
          : 'No engine is bundled in this build.';
    }
    final bundled = <String>[
      if (mihomoAvailable) 'Mihomo (experimental)',
      if (openVpnAvailable) 'OpenVPN (experimental)',
      if (nativeWireguardAvailable) 'WireGuard native (experimental)',
      if (nativeAmneziawgAvailable) 'AmneziaWG native (experimental)',
      if (xrayAvailable) 'Xray ${xrayVersion ?? ""}'.trim(),
      if (singboxAvailable) 'sing-box ${singboxVersion ?? ""}'.trim(),
    ];
    final configurableOnly = configurableProtocols
        .where((p) => !supportedProtocols.contains(p))
        .toList();
    return '${bundled.join(" + ")} - ${supportedProtocols.join(", ")}'
        '${configurableOnly.isEmpty ? "" : " | configurable only: ${configurableOnly.join(", ")}"}'
        '${packagedCapabilities ? " | packaged; runtime checked at connection" : ""}'
        '${runtimeRestartRequired ? " | fully restart the app before switching runtime families" : ""}';
  }
}
