import 'dart:io';

import 'package:blackout_kit_mobile/controllers/settings_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late SettingsController settings;

  setUp(() async {
    await Hive.close();
    directory = await Directory.systemTemp.createTemp('bk_settings_batch');
    Hive.init(directory.path);
    settings = SettingsController();
    await settings.initialize();
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('overlapping saves preserve last submitted snapshot after disk reopen', () async {
    final writes = <Future<void>>[];
    for (var i = 0; i < 40; i++) {
      settings.customDnsServer.value = '192.0.2.${i + 1}';
      settings.dnsProviderKey.value = 'custom';
      settings.dnsSecondaryServer.value = '';
      settings.killSwitchEnabled.value = i.isOdd;
      settings.splitTunnelingApps.value = ['fixture.app.$i'];
      writes.add(settings.saveSettings());
    }
    await Future.wait(writes);
    await Hive.close();
    final reloaded = SettingsController();
    await reloaded.initialize();
    expect(reloaded.customDnsServer.value, '192.0.2.40');
    expect(reloaded.dnsProviderKey.value, 'custom');
    expect(reloaded.dnsSecondaryServer.value, isEmpty);
    expect(reloaded.killSwitchEnabled.value, isTrue);
    expect(reloaded.splitTunnelingApps, ['fixture.app.39']);
  });

  test('one save publishes complete resolver inventory before its first await', () async {
    final box = Hive.box('settings');
    settings.setDnsProvider('google');
    expect(box.get('dnsProviderKey'), 'google');
    expect(box.get('customDnsServer'), '8.8.8.8');
    expect(box.get('dnsSecondaryServer'), '8.8.4.4');
    await settings.saveSettings();
  });

  test('drain saves before close preserves the latest toggle', () async {
    settings.toggleKillSwitch(true);
    settings.setDnsProvider('google');
    await settings.drainPendingSaves();
    await Hive.close();
    final reloaded = SettingsController();
    await reloaded.initialize();
    expect(reloaded.killSwitchEnabled.value, isTrue);
    expect(reloaded.dnsProviderKey.value, 'google');
    expect(reloaded.customDnsServer.value, '8.8.8.8');
    expect(reloaded.dnsSecondaryServer.value, '8.8.4.4');
  });
}
