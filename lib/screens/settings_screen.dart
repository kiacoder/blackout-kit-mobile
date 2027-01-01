/// Settings screen - Manage preferences and VPN sources
/// Includes auto-connect, kill switch, theme, language, and more
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../controllers/config_controller.dart';
import '../controllers/connection_controller.dart';
import '../controllers/settings_controller.dart';
import '../models/dns_provider.dart';
import '../models/vpn_session_options.dart';
import '../services/dns_exit_advisor.dart';
import 'guide_screen.dart';
import '../services/localization_service.dart';
import '../services/dns_leak_prevention_service.dart';
import '../services/ip_info_service.dart';
import '../services/kill_switch_service.dart';
import '../services/update_service.dart';
import '../services/vpn_service.dart';
import 'logs_screen.dart';
import 'split_tunneling_screen.dart';
import 'engine_hub_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _protocolDialogPending = false;
  late final SettingsController _settingsController;
  late final ConfigController _configController;
  String _appVersion = 'Loading…';

  @override
  void initState() {
    super.initState();
    _settingsController = Get.find<SettingsController>();
    _configController = Get.find<ConfigController>();
    _loadAppVersion();
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() => _appVersion = info.version);
    } catch (_) {
      if (!mounted) return;
      setState(() => _appVersion = 'Unknown');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: Text('settings'.tr),
        elevation: 0,
      ),
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _UpdateSection(),
            // VPN Settings Section
            _buildSection(
              context: context,
              title: 'VPN Settings'.tr,
              children: [
                Obx(() => SwitchListTile(
                      title: Text('auto_connect'.tr),
                      subtitle: Text('auto_connect_desc'.tr),
                      value: _settingsController.autoConnect.value,
                      onChanged: _settingsController.toggleAutoConnect,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('kill_switch'.tr),
                      subtitle: Text('block_non_vpn_desc'.tr),
                      value: _settingsController.killSwitchEnabled.value,
                      onChanged: _settingsController.toggleKillSwitch,
                    )),
                // Was a switch that could never move (Android owns this
                // setting; there is no API). Now it is what the user actually
                // needs: one tap to the system screen where "Always-on VPN"
                // and "Block connections without VPN" live — the same deep-link
                // the kill-switch flow already uses.
                ListTile(
                  leading: const Icon(Icons.shield_outlined),
                  title: Text('block_non_vpn'.tr),
                  subtitle: Text(
                    'Managed by Android. Opens system VPN settings for Always-on VPN and “Block connections without VPN”.'.tr,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      Get.find<KillSwitchService>().openSystemSettings(),
                ),
                Obx(() => SwitchListTile(
                      title: Text('split_tunneling'.tr),
                      subtitle: Text('split_tunneling_desc'.tr),
                      value: _settingsController.splitTunnelingEnabled.value,
                      onChanged: _settingsController.toggleSplitTunneling,
                    )),
                ListTile(
                  title: Text('select_apps'.tr),
                  subtitle: Obx(() => Text(
                      '${_settingsController.splitTunnelingApps.length} ${'apps_selected'.tr}')),
                  leading: const Icon(Icons.apps),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Get.to(() => const SplitTunnelingScreen());
                  },
                ),
              ],
            ),
            // Appearance Section
            _buildSection(
              context: context,
              title: 'Appearance',
              children: [
                Obx(() => ListTile(
                      title: Text('theme'.tr),
                      subtitle: Text(_getThemeLabel(
                        _settingsController.theme.value,
                      )),
                      leading: Icon(
                        _settingsController.theme.value == 'dark'
                            ? Icons.dark_mode
                            : (_settingsController.theme.value == 'light'
                                ? Icons.light_mode
                                : Icons.brightness_auto),
                      ),
                      onTap: _showThemeDialog,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('keep_screen_awake'.tr),
                      subtitle: Text('keep_screen_awake_desc'.tr),
                      secondary: const Icon(Icons.wb_incandescent_outlined),
                      value: _settingsController.keepScreenAwake.value,
                      onChanged: _settingsController.toggleKeepScreenAwake,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('show_speed_status_bar'.tr),
                      // Honest subtitle: the tester measures latency, not throughput.
                      // The old copy promised a live speed the app never produced.
                      subtitle: Text(
                        'Shows the latency of the selected config in the notification'.tr,
                      ),
                      value: _settingsController.showSpeedInTray.value,
                      onChanged: (value) {
                        _settingsController.showSpeedInTray.value = value;
                        _settingsController.saveSettings();
                      },
                    )),
              ],
            ),
            // DNS section.
            //
            // The DNS leak prevention service, its settings key, the tunnel
            // plumbing and the README all existed - but no widget ever
            // rendered a control for it, so the feature could not be turned on
            // from the app at all.
            _buildSection(
              context: context,
              title: 'DNS',
              children: [
                Obx(() => SwitchListTile(
                      title: Text('dns_leak_prevention'.tr),
                      subtitle: Text(
                        _settingsController.dnsLeakPreventionEnabled.value
                            ? 'DNS queries are resolved inside the tunnel through ${_dnsSelectionSummary()}.'
                            : 'Off - your provider can see which domains you resolve.'.tr,
                      ),
                      value: _settingsController.dnsLeakPreventionEnabled.value,
                      onChanged: (value) {
                        _settingsController.toggleDnsLeakPrevention(value);
                      },
                    )),
                // "Change DNS only" — the answer to "I just want a different
                // resolver, not a VPN". It builds an interface with the
                // resolver attached and no routes, so nothing is tunnelled.
                Obx(() => SwitchListTile(
                      title: Text('dns_only_mode'.tr),
                      subtitle: Text('dns_only_mode_desc'.tr),
                      secondary: const Icon(Icons.dns),
                      value: _settingsController.dnsOnlyMode.value,
                      onChanged: (value) {
                        _settingsController.setDnsOnlyMode(value);
                        if (Get.isRegistered<ConnectionController>() &&
                            Get.find<ConnectionController>().isConnected) {
                          Get.snackbar(
                            'reconnect_to_apply'.tr,
                            'dns_only_mode_desc'.tr,
                            snackPosition: SnackPosition.BOTTOM,
                            duration: const Duration(seconds: 4),
                          );
                        }
                      },
                    )),
                Obx(() => ListTile(
                      title: Text('dns_resolver'.tr),
                      // Shows the whole pair, not just the primary: the tunnel
                      // advertises both addresses, and hiding the secondary made
                      // the "why is it using 185.51.200.2" question unanswerable.
                      subtitle: Text(_dnsSelectionSummary()),
                      leading: const Icon(Icons.dns_outlined),
                      // Enabled for DNS-only mode as well: picking a resolver is
                      // the whole point of that mode, and gating this on the
                      // leak-prevention toggle made the picker unreachable exactly
                      // when the user wanted it.
                      enabled:
                          _settingsController.dnsLeakPreventionEnabled.value ||
                              _settingsController.dnsOnlyMode.value,
                      onTap:
                          (_settingsController.dnsLeakPreventionEnabled.value ||
                                  _settingsController.dnsOnlyMode.value)
                              ? _showDnsResolverDialog
                              : null,
                    )),
                // Shown only when the resolver's country and the exit's
                // country disagree — see DnsExitAdvisor for why that matters.
                Obx(() {
                  final suggestion = _dnsSuggestion();
                  if (suggestion == null) return const SizedBox.shrink();
                  return Container(
                    color: Colors.orange.withOpacity(0.10),
                    child: ListTile(
                      leading: const Icon(Icons.warning_amber_rounded,
                          color: Colors.orange),
                      title: Text(suggestion.title),
                      subtitle: Text(suggestion.message),
                      trailing: TextButton(
                        onPressed: () {
                          _settingsController
                              .setDnsProvider(suggestion.suggestedKey);
                          _hintDnsTakesEffectOnReconnect();
                        },
                        child: Text('use_global'.tr),
                      ),
                    ),
                  );
                }),
                // The reachability probe existed in the service but nothing
                // ever called it, so there was no way to find out whether the
                // selected resolver answers from this network — the one
                // question that matters when a "connected" tunnel resolves
                // nothing.
                Obx(() => ListTile(
                      title: Text('check_resolvers'.tr),
                      subtitle: Text(
                        'Opens a TCP connection to port 53 on each address. A resolver that fails here can still work over UDP — this is a reachability hint, not a verdict.'.tr,
                      ),
                      leading: const Icon(Icons.network_check),
                      enabled:
                          _settingsController.dnsLeakPreventionEnabled.value ||
                              _settingsController.dnsOnlyMode.value,
                      onTap:
                          (_settingsController.dnsLeakPreventionEnabled.value ||
                                  _settingsController.dnsOnlyMode.value)
                              ? _checkDnsResolvers
                              : null,
                    )),
              ],
            ),
            // General Section
            _buildSection(
              context: context,
              title: 'General',
              children: [
                Obx(() => ListTile(
                      title: Text('language'.tr),
                      subtitle: Text(_getLanguageLabel(
                        _settingsController.selectedLanguage.value,
                      )),
                      leading: const Icon(Icons.language),
                      onTap: _showLanguageDialog,
                    )),
                ListTile(
                  title: Text('guide'.tr),
                  subtitle: Text('guide_subtitle'.tr),
                  leading: const Icon(Icons.menu_book_outlined),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Get.to(() => const GuideScreen()),
                ),
                // "Analytics" claimed to send anonymous usage data while nothing
                // was ever transmitted anywhere. The toggle is kept as a stored
                // preference, but its description now says exactly that.
                Obx(() => SwitchListTile(
                      title: Text('show_my_location'.tr),
                      subtitle: Text(
                        'Asks a third-party service for your IP and country. Off by default - nothing leaves your device while it is off.'.tr,
                      ),
                      value: _settingsController.showMyLocation.value,
                      onChanged: (value) {
                        _settingsController.showMyLocation.value = value;
                        _settingsController.saveSettings();
                        // Apply immediately: the connection controller reads the
                        // service on connect.
                        try {
                          Get.find<IpInfoService>().setLookupsEnabled(value);
                        } catch (_) {}
                        // Turning it off has to take the resolved IPs off the
                        // screen too - the service clears its cache, but the home
                        // screen renders in-memory values that survived. Turning
                        // it back on refreshes them, since nothing else will.
                        try {
                          final connection = Get.find<ConnectionController>();
                          if (value) {
                            connection.refreshHomeIpInfo();
                          } else {
                            connection.clearIpInfo();
                          }
                        } catch (_) {}
                      },
                    )),
                Obx(() => SwitchListTile(
                      title: Text('analytics'.tr),
                      subtitle: Text(
                        'No data leaves your device - this only stores your preference'.tr,
                      ),
                      value: _settingsController.analyticsEnabled.value,
                      onChanged: _settingsController.toggleAnalytics,
                    )),
              ],
            ),
            // Protocol Preference Section
            _buildSection(
              context: context,
              title: 'Protocol & Engines'.tr,
              children: [
                ListTile(
                  title: Text('engine_hub'.tr),
                  subtitle: Text('engine_hub_desc'.tr),
                  leading: const Icon(Icons.memory),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Get.to(() => const EngineHubScreen());
                  },
                ),
                Obx(() => ListTile(
                      title: Text('preferred_protocol'.tr),
                      subtitle: Text(
                        _settingsController.preferredProtocol.value
                            .toUpperCase(),
                      ),
                      leading: const Icon(Icons.security),
                      onTap: _showProtocolDialog,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('auto_select_fastest'.tr),
                      subtitle: Text('auto_select_fastest_desc'.tr),
                      value: _settingsController.autoSelectFastest.value,
                      onChanged: _settingsController.toggleAutoSelectFastest,
                    )),
                Obx(() => ListTile(
                      title: Text('auto_test_interval'.tr),
                      subtitle: Text(
                        '${_settingsController.autoTestIntervalMinutes.value} minutes — while the app is open, re-checks that the tunnel still loads websites (0 disables)'
                            .tr,
                        maxLines: 3,
                      ),
                      leading: const Icon(Icons.timer_outlined),
                      onTap: _showTestIntervalDialog,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('flux_racing'.tr),
                      subtitle: Text('flux_racing_desc'.tr),
                      value: _settingsController.fluxEnabled.value,
                      onChanged: _settingsController.toggleFlux,
                    )),
                Obx(() => _settingsController.fluxEnabled.value
                    ? ListTile(
                        title: Text('flux_concurrency'.tr),
                        subtitle: Text(
                          '${_settingsController.fluxConcurrency.value} simultaneous dials',
                        ),
                        leading: const Icon(Icons.flash_on),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(Icons.remove),
                              onPressed:
                                  _settingsController.fluxConcurrency.value > 1
                                      ? () => _settingsController
                                              .setFluxConcurrency(
                                            _settingsController
                                                    .fluxConcurrency.value -
                                                1,
                                          )
                                      : null,
                            ),
                            Text(
                                '${_settingsController.fluxConcurrency.value}'),
                            IconButton(
                              icon: const Icon(Icons.add),
                              onPressed:
                                  _settingsController.fluxConcurrency.value < 5
                                      ? () => _settingsController
                                              .setFluxConcurrency(
                                            _settingsController
                                                    .fluxConcurrency.value +
                                                1,
                                          )
                                      : null,
                            ),
                          ],
                        ),
                      )
                    : const SizedBox.shrink()),
                Obx(() => ListTile(
                      title: Text('Scan batch size'.tr),
                      subtitle: Text(
                          '${_settingsController.connectScanBatchSize.value} configs per batch'),
                      leading: const Icon(Icons.view_week_outlined),
                      onTap: _showScanBatchSizeDialog,
                    )),
                Obx(() => ListTile(
                      title: Text('Candidate verification'.tr),
                      subtitle: Text(switch (_settingsController
                          .connectVerificationStrategy.value) {
                        'all' =>
                          'Connect and verify every pingable or unknown config'.tr,
                        'hybrid' =>
                          'Try up to ${_settingsController.connectHybridCandidateCount.value} candidates per batch'
                              .tr,
                        _ => 'Try the fastest candidate first'.tr,
                      }),
                      leading: const Icon(Icons.tune),
                      onTap: _showVerificationModeDialog,
                    )),
                Obx(() => ListTile(
                      title: Text('Website pass requirement'.tr),
                      subtitle: Text(_settingsController
                                  .connectWebsitePassThreshold.value <
                              0
                          ? 'All configured websites must pass'.tr
                          : 'At least ${_settingsController.connectWebsitePassThreshold.value} websites must pass'
                              .tr),
                      leading: const Icon(Icons.fact_check_outlined),
                      onTap: _showWebsiteThresholdDialog,
                    )),
                Obx(() => ListTile(
                      title: Text('After a tunnel failure'.tr),
                      subtitle: Text(
                          _settingsController.connectFailureScanPolicy.value ==
                                  'restart'
                              ? 'Restart scan from the first batch'.tr
                              : 'Continue from the next batch'.tr),
                      leading: const Icon(Icons.restart_alt),
                      onTap: _showFailureScanPolicyDialog,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('site_check'.tr),
                      subtitle: Text(
                        'Verify candidate configs by fetching real websites through them, not just pinging the server'.tr,
                      ),
                      value: _settingsController.siteCheckEnabled.value,
                      onChanged: _settingsController.setSiteCheckEnabled,
                    )),
                Obx(() => SwitchListTile(
                      title: Text('verbose_core_logs'.tr),
                      subtitle: Text(
                        'Core reports every packet decision to logcat — for diagnosing a connected-but-nothing-loads tunnel'.tr,
                      ),
                      value: _settingsController.coreDebugLogs.value,
                      onChanged: _settingsController.setCoreDebugLogs,
                    )),
                Obx(() => ListTile(
                      title: Text('site_check_websites'.tr),
                      subtitle: Text(
                        _settingsController.siteCheckUrls.join(', '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      leading: const Icon(Icons.public),
                      onTap: _showSiteCheckUrlsDialog,
                    )),
              ],
            ),
            // Repositories Section
            _buildSection(
              context: context,
              title: 'Repositories',
              children: [
                Obx(() {
                  final sources = _configController.sources;
                  if (sources.isEmpty) {
                    return ListTile(
                      title: Text('no_repositories'.tr),
                    );
                  }
                  // Count for every source in ONE pass. Calling this inside the
                  // per-source loop below re-scanned the whole Hive box once per
                  // repository on every rebuild.
                  final sourceCounts =
                      _configController.configService.countConfigsBySource();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final source in sources)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 4),
                          decoration: BoxDecoration(
                            color:
                                isDark ? theme.cardColor : Colors.grey.shade50,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isDark
                                  ? Colors.grey.shade800
                                  : Colors.grey.shade300,
                            ),
                          ),
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 4),
                            leading: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: (source.isEnabled
                                        ? theme.colorScheme.primary
                                        : Colors.grey)
                                    .withOpacity(0.12),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Icon(
                                Icons.source_outlined,
                                color: source.isEnabled
                                    ? theme.colorScheme.primary
                                    : Colors.grey,
                              ),
                            ),
                            title: Text(
                              source.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                            subtitle: Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                '${source.owner}/${source.repo} (${source.branch ?? "main"}) — ${sourceCounts[source.id] ?? 0} configs',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: isDark
                                      ? Colors.grey.shade400
                                      : Colors.grey.shade600,
                                ),
                              ),
                            ),
                            trailing: Switch(
                              value: source.isEnabled,
                              // Goes through the controller, which updates the
                              // observable list and persists. Writing to
                              // configService directly and reloading used to
                              // lose the change: loadSources() merged the
                              // hardcoded defaults ahead of stored state, so
                              // the saved `isEnabled: false` was discarded and
                              // the switch snapped back on.
                              onChanged: (value) => _configController
                                  .toggleSource(source.id, value),
                            ),
                            onTap: () => _showSourceDetails(context, source),
                          ),
                        ),
                    ],
                  );
                }),
              ],
            ),
            // Advanced Section
            _buildSection(
              context: context,
              title: 'Advanced & Diagnostics'.tr,
              children: [
                ListTile(
                  title: Text('system_logs_inspector'.tr),
                  subtitle: Text('debug_logs_desc'.tr),
                  leading: const Icon(Icons.article_outlined),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Get.to(() => const LogsScreen());
                  },
                ),
              ],
            ),
            // About Section
            _buildSection(
              context: context,
              title: 'About',
              children: [
                ListTile(
                  title: Text('app_version'.tr),
                  subtitle: Text(_appVersion),
                  leading: const Icon(Icons.info_outline),
                ),
                ListTile(
                  title: Text('github'.tr),
                  subtitle:
                      const Text('github.com/kiacoder/blackout-kit-mobile'),
                  leading: const Icon(Icons.code),
                  onTap: () {
                    Get.snackbar(
                      'GitHub Repository'.tr,
                      'github.com/kiacoder/blackout-kit-mobile',
                      backgroundColor: theme.colorScheme.primary,
                      colorText: theme.colorScheme.onPrimary,
                    );
                  },
                ),
                ListTile(
                  title: Text('privacy_policy'.tr),
                  subtitle: Text('analytics_desc'.tr),
                  leading: const Icon(Icons.privacy_tip_outlined),
                  onTap: () {
                    Get.snackbar(
                      'Privacy Policy'.tr,
                      'No user tracking or data collection.'.tr,
                      backgroundColor: theme.colorScheme.primary,
                      colorText: theme.colorScheme.onPrimary,
                    );
                  },
                ),
              ],
            ),
            // Reset Button
            Padding(
              padding: const EdgeInsets.all(24),
              child: SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: _showResetDialog,
                  icon: const Icon(Icons.restore),
                  label: Text('reset_to_defaults'.tr),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSection({
    required BuildContext context,
    required String title,
    required List<Widget> children,
  }) {
    final primaryColor = Theme.of(context).colorScheme.primary;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: primaryColor,
            ),
          ),
        ),
        ...children,
        const Divider(height: 1),
      ],
    );
  }

  String _getThemeLabel(String theme) {
    switch (theme) {
      case 'light':
        return 'Light';
      case 'dark':
        return 'Dark';
      default:
        return 'System';
    }
  }

  String _getLanguageLabel(String lang) =>
      LocalizationService.supportedLanguages[lang] ?? 'English';

  void _showThemeDialog() {
    Get.dialog(
      AlertDialog(
        title: Text('select_theme'.tr),
        content: Obx(() => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RadioListTile(
                  title: Text('theme_system'.tr),
                  value: 'system',
                  groupValue: _settingsController.theme.value,
                  onChanged: (value) {
                    if (value != null) _settingsController.setTheme(value);
                    Get.back();
                  },
                ),
                RadioListTile(
                  title: Text('theme_light'.tr),
                  value: 'light',
                  groupValue: _settingsController.theme.value,
                  onChanged: (value) {
                    if (value != null) _settingsController.setTheme(value);
                    Get.back();
                  },
                ),
                RadioListTile(
                  title: Text('theme_dark'.tr),
                  value: 'dark',
                  groupValue: _settingsController.theme.value,
                  onChanged: (value) {
                    if (value != null) _settingsController.setTheme(value);
                    Get.back();
                  },
                ),
              ],
            )),
      ),
    );
  }

  /// One-line description of the resolver pair currently selected.
  String _dnsSelectionSummary() {
    final primary = _settingsController.customDnsServer.value;
    final secondary = _settingsController.dnsSecondaryServer.value;
    final provider = DnsCatalog.byKey(_settingsController.dnsProviderKey.value);
    if (primary.isEmpty) {
      return 'Not set - pick one to enable leak prevention'.tr;
    }
    if (provider == null) {
      return secondary.isEmpty
          ? LocalizationService.t('@ip (custom)', {'ip': primary})
          : LocalizationService.t('@ip, @secondary (custom)',
              {'ip': primary, 'secondary': secondary});
    }
    return '${provider.localizedName} — ${provider.servers.join(", ")}';
  }

  /// Mismatch between the selected resolver's country and the tunnel's exit.
  ///
  /// Returns null when leak prevention is off, when nothing is connected (no
  /// exit to compare against), or when the pair already matches.
  DnsSuggestion? _dnsSuggestion() {
    if (!_settingsController.dnsLeakPreventionEnabled.value) return null;
    if (!Get.isRegistered<ConnectionController>()) return null;
    final exit =
        Get.find<ConnectionController>().exitIpInfo.value?.countryCode ?? '';
    return DnsExitAdvisor.evaluate(
      providerKey: _settingsController.dnsProviderKey.value,
      exitCountryCode: exit,
    );
  }

  /// Warns that a resolver change only takes effect on the next connect.
  ///
  /// The tunnel's DNS servers are frozen by `Builder.establish()`. The leak
  /// prevention toggle and split tunneling both say "applies after
  /// reconnecting"; picking a different *resolver* did not, so a user could
  /// switch from Cloudflare to Shecan on a live session, watch the row update,
  /// and keep resolving through Cloudflare with no explanation.
  void _hintDnsTakesEffectOnReconnect() {
    if (!Get.isRegistered<ConnectionController>()) return;
    if (!Get.find<ConnectionController>().isConnected) return;
    Get.snackbar(
      'Reconnect to apply'.tr,
      LocalizationService.t(
        'This tunnel keeps the resolvers it was built with. Disconnect and '
        'connect again to use @summary.',
        {'summary': _dnsSelectionSummary()},
      ),
      snackPosition: SnackPosition.BOTTOM,
      duration: const Duration(seconds: 5),
    );
  }

  /// Reports whether each selected resolver answers on TCP port 53.
  ///
  /// Deliberately labelled a hint: a resolver can refuse TCP 53 and still
  /// serve UDP perfectly, so "no answer" here is not proof of a broken choice.
  void _checkDnsResolvers() {
    if (!Get.isRegistered<DNSLeakPreventionService>()) return;
    final service = Get.find<DNSLeakPreventionService>();
    Get.dialog(
      AlertDialog(
        title: Text('resolver_reachability'.tr),
        content: FutureBuilder<Map<String, bool>>(
          future: service.probeResolvers(),
          builder: (context, snapshot) {
            if (!snapshot.hasData) {
              return const SizedBox(
                height: 72,
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final results = snapshot.data!;
            if (results.isEmpty) {
              return Text('no_resolver_selected'.tr);
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final entry in results.entries)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      entry.value
                          ? Icons.check_circle_outline
                          : Icons.help_outline,
                      color: entry.value ? Colors.green : Colors.orange,
                    ),
                    title: Text(entry.key),
                    subtitle: Text(
                      entry.value
                          ? 'TCP 53 answered'.tr
                          : 'No TCP 53 answer - it may still work over UDP'.tr,
                    ),
                  ),
                const SizedBox(height: 8),
                Text(
                  'This opens a TCP connection to port 53. Many resolvers only answer UDP, so treat a miss as inconclusive.'.tr,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(onPressed: Get.back, child: Text('close'.tr)),
        ],
      ),
    );
  }

  /// Picks the resolver pair used while DNS leak prevention is on.
  ///
  /// The list is the shared [DnsCatalog], grouped by category, so the mobile
  /// app and the desktop CLI offer the same addresses. Each row shows both
  /// addresses because both are handed to `VpnService.Builder.addDnsServer`.
  void _showDnsResolverDialog() {
    final controller =
        TextEditingController(text: _settingsController.customDnsServer.value);
    // What the field held when the dialog opened. "Done" only applies the
    // typed address if the user actually changed it — otherwise picking a
    // provider from the list and pressing Done immediately overwrote that
    // choice with the stale text, silently switching the selection back to
    // 'custom' and the old address.
    final openingText = controller.text.trim();
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('dns_resolver'.tr),
        contentPadding: const EdgeInsets.fromLTRB(0, 12, 0, 0),
        content: SizedBox(
          width: 360,
          height: 420,
          child: StatefulBuilder(
            builder: (context, setDialogState) {
              // Recomputed on every rebuild, so the banner disappears the
              // moment the user picks a resolver that matches the exit.
              final suggestion = _dnsSuggestion();
              return Column(
                children: [
                  if (suggestion != null)
                    Container(
                      width: double.infinity,
                      color: Colors.orange.withOpacity(0.12),
                      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                      child: Row(
                        children: [
                          const Icon(Icons.warning_amber_rounded,
                              size: 20, color: Colors.orange),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Your exit is ${suggestion.exitCountry}. ${DnsCatalog.byKey(suggestion.providerKey)?.localizedName ?? suggestion.providerKey} is a ${suggestion.resolverCountry} resolver, so answers will be geo-mismatched.'.tr,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              _settingsController
                                  .setDnsProvider(suggestion.suggestedKey);
                              setDialogState(() {});
                              _hintDnsTakesEffectOnReconnect();
                            },
                            child: Text('use_global'.tr),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        for (final category in DnsCategory.values) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                            child: Text(
                              LocalizationService.t('dns_cat_${category.name}'),
                              style: Theme.of(context).textTheme.labelMedium,
                            ),
                          ),
                          for (final provider
                              in DnsCatalog.inCategory(category))
                            RadioListTile<String>(
                              dense: true,
                              value: provider.key,
                              groupValue:
                                  _settingsController.dnsProviderKey.value,
                              title: Text(provider.localizedName),
                              subtitle: Text(provider.servers.join('  ·  ')),
                              onChanged: (value) {
                                if (value == null) return;
                                _settingsController.setDnsProvider(value);
                                // Mirror the choice in the text field so it
                                // never shows an address the app is not using.
                                controller.text =
                                    _settingsController.customDnsServer.value;
                                setDialogState(() {});
                                _hintDnsTakesEffectOnReconnect();
                              },
                            ),
                        ],
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: TextField(
                      controller: controller,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        labelText: 'Custom (IP address)'.tr,
                        hintText: '1.1.1.1',
                        isDense: true,
                      ),
                      onSubmitted: (value) async {
                        if (await _applyCustomDns(value) && context.mounted && ModalRoute.of(context)?.isCurrent == true) {
                          setDialogState(() {});
                        }
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('cancel'.tr)),
          TextButton(
            onPressed: () async {
              final trimmed = controller.text.trim();
              // `trimmed != openingText` is the part that matters: comparing
              // against the stored value meant a provider picked from the list
              // was replaced by whatever the field still contained.
              if (trimmed.isNotEmpty && trimmed != openingText) {
                // Keep the dialog open when the address is refused, so the
                // user can fix it instead of closing on a silent no-op.
                if (!await _applyCustomDns(trimmed)) return;
              }
              if (dialogContext.mounted && ModalRoute.of(dialogContext)?.isCurrent == true) {
                Navigator.of(dialogContext).pop();
              }
            },
            child: Text('done'.tr),
          ),
        ],
      ),
    );
  }

  /// Validates and stores a hand-typed resolver.
  ///
  /// Goes through [DNSLeakPreventionService] when it is registered, because
  /// that is where address admission lives. IPv6 is permitted only when
  /// the packaged direct Mihomo runtime supports it; session admission
  /// still checks the selected engine on every connection.
  Future<bool> _applyCustomDns(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return false;

    final availability = Get.isRegistered<VPNService>()
        ? await Get.find<VPNService>().getEngineInfo()
        : const EngineAvailability.unknown();
    if (!mounted) return false;
    final allowIpv6Dns = availability.mihomoDirectIpv6Available;
    var problem = VpnSessionOptions.resolverError(trimmed,
        allowIpv6Dns: allowIpv6Dns);
    if (problem == null) {
      if (Get.isRegistered<DNSLeakPreventionService>()) {
        final service = Get.find<DNSLeakPreventionService>();
        await service.setCustomDnsServer(trimmed, allowIpv6Dns: allowIpv6Dns);
        problem = service.lastError.value;
      } else {
        _settingsController.setCustomDnsServer(trimmed);
      }
    }
    if (!mounted) return false;
    if (problem != null) {
      Get.snackbar(
        'Resolver not applied'.tr,
        problem,
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 6),
      );
      return false;
    }
    _hintDnsTakesEffectOnReconnect();
    return true;
  }

  void _showLanguageDialog() {
    Get.dialog(
      AlertDialog(
        title: Text('select_language'.tr),
        content: Obx(() => SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Driven by the catalogue, not a hand-written list: the old
                  // dialog offered nine languages while only three had any
                  // translated body text, so picking Spanish changed almost
                  // nothing and looked broken.
                  for (final entry
                      in LocalizationService.supportedLanguages.entries)
                    _buildLangRadio(entry.value, entry.key),
                ],
              ),
            )),
      ),
    );
  }

  Widget _buildLangRadio(String label, String code) {
    return RadioListTile<String>(
      title: Text(label),
      value: code,
      groupValue: _settingsController.selectedLanguage.value,
      onChanged: (value) {
        if (value != null) _settingsController.setLanguage(value);
        Get.back();
      },
    );
  }

  /// Protocols the bundled engines (Xray & sing-box) can serve.
  static const List<String> _servedProtocols = [
    'vless',
    'vmess',
    'trojan',
    'shadowsocks',
    'wireguard',
    'hysteria2',
    'tuic',
    'amneziawg',
    'warp',
  ];

  /// Protocols that still require external daemons or non-bundled engines.
  static const List<String> _unbundledProtocols = [
    'openvpn',
    'psiphon',
  ];

  Future<void> _showProtocolDialog() async {
    if (_protocolDialogPending) return;
    _protocolDialogPending = true;
    try {
      EngineAvailability availability;
      try {
        availability = await Get.find<VPNService>().getEngineInfo().timeout(const Duration(seconds: 5));
      } catch (_) {
        availability = const EngineAvailability.unknown();
      }
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;

    // If the native layer could not tell us anything (e.g. running on an
    // unsupported host), do not grey anything out — assume the protocol is
    // fine and let the connection attempt produce the real error.
    final served = availability.isKnown
        ? _servedProtocols.where(availability.canConnect).toList()
        : _servedProtocols;
    final blocked = availability.isKnown
        ? [..._servedProtocols, ..._unbundledProtocols].where((p) => !availability.canConnect(p)).toList()
        : <String>[];

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('preferred_protocol'.tr),
        content: Obx(() {
          final preferred = _settingsController.preferredProtocol.value;
          return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final protocol in served)
                    RadioListTile<String>(
                      title: Text(protocol.toUpperCase()),
                      value: protocol,
                      groupValue: preferred,
                      onChanged: (value) {
                        if (value != null) {
                          _settingsController.setPreferredProtocol(value);
                        }
                        Navigator.of(dialogContext).pop();
                      },
                    ),
                  if (blocked.isNotEmpty) ...[
                    const Divider(height: 24),
                    Padding(
                      padding: const EdgeInsets.only(left: 16, bottom: 4),
                      child: Text(
                        'Not available in this build'.tr,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Theme.of(context).hintColor,
                        ),
                      ),
                    ),
                    for (final protocol in blocked)
                      ListTile(
                        enabled: false,
                        dense: true,
                        title: Text(protocol.toUpperCase()),
                        subtitle: Text(availability.restartRequiredProtocols.contains(protocol)
                            ? 'Fully restart the app to switch runtime families.'.tr
                            : 'Not available in this build'.tr),
                      ),
                  ],
                ],
              ),
            );
        }),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('close'.tr)),
        ],
      ),
    );
    } finally {
      _protocolDialogPending = false;
    }
  }

  void _showScanBatchSizeDialog() {
    final field = TextEditingController(
      text: _settingsController.connectScanBatchSize.value.toString(),
    );
    Get.dialog(AlertDialog(
      title: Text('Scan batch size'.tr),
      content: TextField(
        controller: field,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: 'Configs per batch (1–500)'.tr),
      ),
      actions: [
        TextButton(onPressed: Get.back, child: Text('cancel'.tr)),
        ElevatedButton(
          onPressed: () {
            final value = int.tryParse(field.text.trim());
            if (value != null) {
              _settingsController.setConnectScanBatchSize(value);
            }
            Get.back();
          },
          child: Text('save'.tr),
        ),
      ],
    ));
  }

  void _showVerificationModeDialog() {
    Get.dialog(AlertDialog(
      title: Text('Candidate verification'.tr),
      content: Obx(() => Column(mainAxisSize: MainAxisSize.min, children: [
            for (final entry in [
              ('shortlist', 'Try fastest candidate first'.tr),
              ('hybrid', 'Try a configurable number per batch'.tr),
              ('all', 'Connect and verify every candidate'.tr),
            ])
              RadioListTile<String>(
                title: Text(entry.$2),
                value: entry.$1,
                groupValue:
                    _settingsController.connectVerificationStrategy.value,
                onChanged: (value) {
                  if (value != null) {
                    _settingsController.setConnectVerificationMode(value);
                  }
                  Get.back();
                },
              ),
            if (_settingsController.connectVerificationStrategy.value ==
                'hybrid')
              ListTile(
                title: Text('Hybrid candidates per batch'.tr),
                subtitle: Text(
                    '${_settingsController.connectHybridCandidateCount.value}'),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(
                    onPressed: _settingsController
                                .connectHybridCandidateCount.value >
                            1
                        ? () => _settingsController
                            .setConnectHybridCandidateCount(_settingsController
                                    .connectHybridCandidateCount.value -
                                1)
                        : null,
                    icon: const Icon(Icons.remove),
                  ),
                  IconButton(
                    onPressed: _settingsController
                                .connectHybridCandidateCount.value <
                            50
                        ? () => _settingsController
                            .setConnectHybridCandidateCount(_settingsController
                                    .connectHybridCandidateCount.value +
                                1)
                        : null,
                    icon: const Icon(Icons.add),
                  ),
                ]),
              ),
          ])),
      actions: [TextButton(onPressed: Get.back, child: Text('close'.tr))],
    ));
  }

  void _showWebsiteThresholdDialog() {
    Get.dialog(AlertDialog(
      title: Text('Website pass requirement'.tr),
      content: Obx(() => Column(mainAxisSize: MainAxisSize.min, children: [
            RadioListTile<int>(
              title: Text('All configured websites must pass'.tr),
              value: -1,
              groupValue: _settingsController.connectWebsitePassThreshold.value,
              onChanged: (value) {
                if (value != null) {
                  _settingsController.setConnectWebsitePassThreshold(value);
                }
                Get.back();
              },
            ),
            for (final count in [1, 2, 3, 4])
              if (count <= _settingsController.siteCheckUrls.length)
                RadioListTile<int>(
                  title: Text(
                      'At least @count websites'.trParams({'count': '$count'})),
                  value: count,
                  groupValue:
                      _settingsController.connectWebsitePassThreshold.value,
                  onChanged: (value) {
                    if (value != null) {
                      _settingsController.setConnectWebsitePassThreshold(value);
                    }
                    Get.back();
                  },
                ),
          ])),
    ));
  }

  void _showFailureScanPolicyDialog() {
    Get.dialog(AlertDialog(
      title: Text('After a tunnel failure'.tr),
      content: Obx(() => Column(mainAxisSize: MainAxisSize.min, children: [
            RadioListTile<String>(
              title: Text('Continue from the next batch'.tr),
              value: 'next_batch',
              groupValue: _settingsController.connectFailureScanPolicy.value,
              onChanged: (value) {
                if (value != null) {
                  _settingsController.setConnectFailureScanPolicy(value);
                }
                Get.back();
              },
            ),
            RadioListTile<String>(
              title: Text('Restart scan from the first batch'.tr),
              value: 'restart',
              groupValue: _settingsController.connectFailureScanPolicy.value,
              onChanged: (value) {
                if (value != null) {
                  _settingsController.setConnectFailureScanPolicy(value);
                }
                Get.back();
              },
            ),
          ])),
    ));
  }

  /// Edit the site-check host list: one host per line (or comma separated).
  /// Saved through the controller's sanitiser, which strips schemes/paths,
  /// drops invalid entries and falls back to the defaults if nothing usable
  /// remains.
  void _showSiteCheckUrlsDialog() {
    final controller = TextEditingController(
      text: _settingsController.siteCheckUrls.join('\n'),
    );

    Get.dialog(
      AlertDialog(
        title: Text('site_check_websites'.tr),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(
            controller: controller,
            maxLines: 8,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: 'One host per line'.tr,
              hintText: 'google.com\nyoutube.com',
              helperText:
'Checked through each candidate config. Defaults are restored if everything is removed.'.tr,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _settingsController.resetSiteCheckUrls();
              controller.text = _settingsController.siteCheckUrls.join('\n');
            },
            child: Text('reset_to_defaults'.tr),
          ),
          TextButton(
            onPressed: () => Get.back(),
            child: Text('cancel'.tr),
          ),
          ElevatedButton(
            onPressed: () {
              _settingsController.setSiteCheckUrls(
                controller.text.split(RegExp(r'[\n,]')),
              );
              Get.back();
            },
            child: Text('save'.tr),
          ),
        ],
      ),
    );
  }

  void _showTestIntervalDialog() {
    final controller = TextEditingController(
      text: _settingsController.autoTestIntervalMinutes.value.toString(),
    );

    Get.dialog(
      AlertDialog(
        title: Text('auto_test_interval'.tr),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Minutes',
            hintText: '60',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Get.back(),
            child: Text('cancel'.tr),
          ),
          ElevatedButton(
            onPressed: () {
              // The subtitle tells the user "0 disables", and the scheduler
              // already treats <= 0 as "no timer" - but this guard rejected 0,
              // so the advertised way to turn the feature off did nothing.
              final parsed = int.tryParse(controller.text.trim());
              if (parsed != null) {
                _settingsController
                    .setAutoTestInterval(parsed < 0 ? 0 : parsed);
              }
              Get.back();
            },
            child: Text('save'.tr),
          ),
        ],
      ),
    );
  }

  void _showSourceDetails(BuildContext context, dynamic source) {
    final theme = Theme.of(context);
    final cardColor = theme.cardColor;
    // One pass over the config box when the sheet opens, instead of the
    // previous per-rebuild scan.
    final sourceCounts = _configController.configService.countConfigsBySource();

    Get.bottomSheet(
      Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              source.name,
              // Same reason as the tile above: never soft-wrap a single name
              // down to one glyph per line when width is tight.
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Repository: ${source.owner}/${source.repo}',
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            Text(
              'Branch: ${source.branch}',
              style: TextStyle(fontSize: 12, color: theme.hintColor),
            ),
            const SizedBox(height: 8),
            Text(
              // Live count from the config box, not the source record's stored
              // snapshot: a freshly created source reads 0 from configCount
              // even when its configs are already in the library. Resolved
              // once when the dialog opens rather than on every rebuild.
              'Configs: ${sourceCounts[source.id] ?? 0}',
              style: TextStyle(fontSize: 12, color: theme.hintColor),
            ),
            if (source.lastFetched != null) ...[
              const SizedBox(height: 8),
              Text(
                'Last fetched: ${_formatDate(source.lastFetched)}',
                style: TextStyle(fontSize: 12, color: theme.hintColor),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () {
                  Get.back();
                  _configController.fetchFromSource(source);
                },
                icon: const Icon(Icons.refresh),
                label: Text('refresh_configs'.tr),
              ),
            ),
          ],
        ),
      ),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
    );
  }

  void _showResetDialog() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('reset_to_defaults_confirm'.tr),
        content: Text(
          'This will reset all settings to their default values. Your saved configs will not be affected.'.tr,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('cancel'.tr),
          ),
          ElevatedButton(
            onPressed: () async {
              await _settingsController.resetToDefaults();
              if (!dialogContext.mounted || ModalRoute.of(dialogContext)?.isCurrent != true) return;
              Navigator.of(dialogContext).pop();
              Get.snackbar(
                'Reset',
                'Settings have been reset to defaults'.tr,
                backgroundColor: Colors.green,
                colorText: Colors.white,
              );
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red,
              foregroundColor: Colors.white,
            ),
            child: Text('reset'.tr),
          ),
        ],
      ),
    );
  }

  String _formatDate(DateTime date) {
    final now = DateTime.now();
    final diff = now.difference(date);

    if (diff.inHours < 1) {
      return '${diff.inMinutes}m ago';
    } else if (diff.inHours < 24) {
      return '${diff.inHours}h ago';
    } else if (diff.inDays < 7) {
      return '${diff.inDays}d ago';
    } else {
      return '${date.month}/${date.day}/${date.year}';
    }
  }
}

/// In-app self-update: checks GitHub Releases, downloads the arm64 APK and
/// hands it to the package installer. Self-contained so the settings screen
/// stays untouched.
class _UpdateSection extends StatefulWidget {
  const _UpdateSection();

  @override
  State<_UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends State<_UpdateSection> {
  final UpdateService _service = UpdateService();
  String _phase =
      'idle'; // idle | checking | latest | available | downloading | ready | error
  String _currentVersion = '';
  AppUpdate? _update;
  String _error = '';
  String? _apkPath;

  /// The installed app and the update are signed with different keys (e.g. a
  /// debug-signed build trying to take a release-signed update). Retry can
  /// NEVER succeed here, so the tile swaps to a recovery panel instead.
  bool _signerMismatch = false;
  bool _pendingInstallSession = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  Future<void> _check() async {
    if (!mounted) return;
    setState(() {
      _phase = 'checking';
      _error = '';
      _signerMismatch = false;
      _pendingInstallSession = false;
    });
    try {
      final info = await PackageInfo.fromPlatform();
      _currentVersion = '${info.version}+${info.buildNumber}';
    } catch (_) {
      _currentVersion = '';
    }
    try {
      final update = await _service.checkForUpdate();
      if (!mounted) return;
      setState(() {
        _update = update;
        _phase = update == null ? 'latest' : 'available';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = 'error';
        // "Could not check" is not the same as "up to date" - say which.
        _error = 'Could not check for updates: '
            '${e.toString().replaceFirst('Exception: ', '')}';
      });
    }
  }

  /// Hands the downloaded APK to Android's installer.
  Future<void> _startInstaller() async {
    final path = _apkPath;
    final update = _update;
    if (path == null || update == null) return;
    await _service.installApk(path, update).catchError((Object e) {
      if (!mounted) return;
      final code = e is PlatformException ? e.code : '';
      setState(() {
        if (e is FormatException || e is FileSystemException) {
          // Do not retry a damaged or missing cached APK. The next download
          // will replace it only after integrity verification succeeds.
          _apkPath = null;
          _phase = 'error';
          _error = 'installer_failed'.tr + e.toString();
        } else if (code == 'UPDATE_SESSION_ACTIVE') {
          _phase = 'error';
          _pendingInstallSession = true;
          _error = 'update_session_active'.tr;
        } else if (code == 'SIGNER_MISMATCH') {
          // The native check refused BEFORE the installer ran: the update is
          // keyed differently (debug-signed install taking a release-signed
          // update, or the reverse). Retry loops forever, so show recovery.
          _phase = 'error';
          _signerMismatch = true;
          _error = 'signer_mismatch_title'.tr;
        } else {
          _phase = 'error';
          _error = 'installer_failed'.tr +
              e.toString().replaceFirst('Exception: ', '');
        }
      });
    });
  }

  Future<void> _cancelPendingInstall() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('update_cancel_title'.tr),
        content: Text('update_cancel_body'.tr),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text('cancel'.tr),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text('update_cancel_action'.tr),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _service.cancelPendingUpdate();
      if (!mounted) return;
      setState(() {
        _pendingInstallSession = false;
        _phase = _apkPath == null ? 'available' : 'ready';
        _error = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  Future<void> _downloadAndInstall() async {
    final update = _update;
    if (update == null) return;

    // Reuse a finished download. Tapping Retry after Android asked for the
    // "install unknown apps" permission used to call downloadApk() again,
    // which deletes the file it just fetched and pulls the whole APK a second
    // time - 100+ MB for a permission toggle.
    final existing = _apkPath;
    if (existing != null && File(existing).existsSync()) {
      setState(() => _phase = 'ready');
      await _startInstaller();
      return;
    }

    setState(() => _phase = 'downloading');
    try {
      _apkPath = await _service.downloadApk(update);
      if (!mounted) return;
      setState(() => _phase = 'ready');
      // A refused install permission (or a missing installer) used to throw
      // out of this method with no UI update at all - the tile just sat on
      // "downloading" forever.
      await _startInstaller();
      // The OS installer takes over from here; the app may be replaced.
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = 'error';
        // Exception.toString() prefixes "Exception: "; the message alone reads
        // better in a one-line subtitle.
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Card(
        child: ListTile(
          leading: Icon(
            _phase == 'available'
                ? Icons.system_update_alt
                : Icons.system_update,
            color: _phase == 'available' ? Colors.green : null,
          ),
          // Only the downloading label reads an observable, so only that
          // branch is wrapped in Obx. Wrapping the whole switch meant every
          // other phase built an Obx that observed nothing, which GetX
          // rejects with "improper use of a GetX" - and that exception on
          // every build left the whole Settings screen blank.
          title: _phase == 'downloading'
              ? Obx(() => Text(
                    'Downloading ${(_service.progress.value * 100).toStringAsFixed(0)}%',
                  ))
              : Text(switch (_phase) {
                  'checking' => 'Checking for updates...'.tr,
                  'latest' => 'App is up to date'.tr,
                  'available' => 'Update available: ${_update!.tagName}',
                  'ready' => 'Ready to install - tap to open the installer'.tr,
                  'error' => 'Update failed'.tr,
                  _ => 'App update'.tr,
                }),
          // The failure reason (missing install permission, truncated
          // download, ...) is the whole point here, so it gets room to wrap
          // instead of being clipped to one line in the title.
          subtitle: _phase == 'error' && _signerMismatch
              ? Text(
                  'signer_mismatch_body'.tr,
                  maxLines: 12,
                  overflow: TextOverflow.ellipsis,
                )
              : Text(
                  _phase == 'error'
                      ? _error
                      : (_currentVersion.isEmpty
                          ? 'Tap to check for updates'.tr
                          : 'Installed: $_currentVersion'),
                  maxLines: 5,
                  overflow: TextOverflow.ellipsis,
                ),
          trailing: switch (_phase) {
            'checking' || 'downloading' => const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            'available' => ElevatedButton(
                onPressed: _downloadAndInstall,
                child: Text('update'.tr),
              ),
            'ready' => ElevatedButton(
                // _startInstaller, not a bare installApk: the raw call throws
                // on a refused install permission and the tile then sat on
                // "ready" forever with no explanation.
                onPressed: _startInstaller,
                child: Text('install'.tr),
              ),
            'error' when _signerMismatch => TextButton(
                onPressed: () async {
                  // Provide the release page for support to identify the
                  // correct signing key. Preserve the installed app and data.
                  await Clipboard.setData(const ClipboardData(
                      text:
                          'https://github.com/kiacoder/blackout-kit-mobile/releases/latest'));
                  Get.snackbar(
                    'Copied'.tr,
                    'Release link copied - open it in a browser'.tr,
                    backgroundColor: Colors.indigo,
                    colorText: Colors.white,
                  );
                },
                child: Text('copy_release_link'.tr),
              ),
            'error' when _pendingInstallSession => TextButton(
                onPressed: _cancelPendingInstall,
                child: Text('update_cancel_action'.tr),
              ),
            'error' => TextButton(onPressed: _check, child: Text('retry'.tr)),
            _ => IconButton(onPressed: _check, icon: const Icon(Icons.refresh)),
          },
        ),
      ),
    );
  }
}
