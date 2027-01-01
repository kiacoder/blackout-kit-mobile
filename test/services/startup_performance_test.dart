import 'dart:async';
import 'dart:io';

import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/config_source.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/github_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:blackout_kit_mobile/services/vpn_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';

class _LocalGitHub extends GitHubService {
  final fetched = <String>[];

  @override
  Future<List<Config>> fetchConfigsFromSource(ConfigSource source,
      {String? filePattern}) async {
    fetched.add(source.id);
    return [];
  }
}

class _GatedStorage extends ConfigService {
  _GatedStorage() : super(keyStore: MemoryKeyStore());
  Completer<void>? retireGate;

  @override
  Future<bool> deleteSource(String id) async {
    final gate = retireGate;
    if (gate != null) await gate.future;
    return super.deleteSource(id);
  }
}

Config fixture(int index) => ConfigParser.parse(
    'vless://11111111-1111-1111-1111-111111111111@fixture$index.invalid:443?security=none&type=tcp#Fixture$index')!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      'notification permission waits for first frame and serializes VPN consent',
      (tester) async {
    final calls = <String>[];
    final notification = Completer<bool>();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(VPNService.platform, (call) async {
      calls.add(call.method);
      if (call.method == 'requestNotificationPermission') {
        return notification.future;
      }
      if (call.method == 'prepare') return true;
      throw PlatformException(code: 'unexpected');
    });
    addTearDown(
        () => messenger.setMockMethodCallHandler(VPNService.platform, null));
    final service = VPNService();
    final pending = service.scheduleStartupNotificationPermission();
    expect(identical(pending, service.scheduleStartupNotificationPermission()),
        isTrue);
    final prepare = service.prepare();
    expect(calls, isEmpty);
    await tester.pumpWidget(const MaterialApp(home: Text('Ready')));
    expect(find.text('Ready'), findsOneWidget);
    expect(calls, ['requestNotificationPermission']);
    notification.complete(false);
    await tester.pump();
    await pending;
    expect(await prepare, isTrue);
    expect(calls, ['requestNotificationPermission', 'prepare']);
  });

  group('local library startup', () {
    late Directory root;
    late _GatedStorage service;
    late _LocalGitHub github;
    late ConfigController controller;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('bk_startup_fixture');
      Hive.init(root.path);
      service = _GatedStorage();
      await service.initialize();
      github = _LocalGitHub();
      controller = ConfigController(
          configService: service,
          githubService: github,
          testerService: TesterService());
    });

    tearDown(() async {
      await controller.flushTestResults();
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    });

    test('empty refresh waits for stored sources and runs once across remounts',
        () async {
      for (final source in TrustedSources.sources) {
        await service.saveSource(source.copyWith(isEnabled: false));
      }
      await service.saveSource(const ConfigSource(
          id: 'trusted-1', name: 'Retired', owner: 'fixture', repo: 'retired'));
      await service.saveSource(const ConfigSource(
          id: 'local-fixture',
          name: 'Fixture',
          owner: 'fixture',
          repo: 'source',
          isEnabled: true));
      service.retireGate = Completer<void>();
      final init = controller.initialize();
      expect(identical(init, controller.initialize()), isTrue);
      final refresh = controller.refreshEmptyLibraryOnce();
      expect(identical(refresh, controller.refreshEmptyLibraryOnce()), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(github.fetched, isEmpty);
      service.retireGate!.complete();
      await refresh;
      await controller.refreshEmptyLibraryOnce();
      expect(github.fetched, ['local-fixture']);
    });

    test('populated startup does not refresh automatically', () async {
      await service.saveConfig(fixture(1));
      await controller.refreshEmptyLibraryOnce();
      expect(controller.allConfigs.length, 1);
      expect(github.fetched, isEmpty);
    });

    test('visibility and stats caches invalidate immediately after mutations',
        () async {
      final a = fixture(1);
      final b = fixture(2);
      await service.saveConfigs([a, b], sourceId: 's1');
      await controller.initialize();
      controller.sources.assignAll([
        const ConfigSource(id: 's1', name: 'One', owner: 'a', repo: 'a'),
        const ConfigSource(
            id: 's2', name: 'Two', owner: 'b', repo: 'b', isEnabled: false),
      ]);
      final visible = controller.visibleConfigs;
      final stats = controller.getStats();
      expect(visible.length, 2);
      expect(identical(visible, controller.visibleConfigs), isTrue);
      expect(identical(stats, controller.getStats()), isTrue);
      expect(() => visible.clear(), throwsUnsupportedError);
      expect(() => stats.clear(), throwsUnsupportedError);
      controller.recordTestResults([
        TestResult.success(
            configHash: a.getHash(),
            latencyMs: 42,
            successCount: 1,
            totalCount: 1)
      ]);
      expect(identical(visible, controller.visibleConfigs), isTrue);
      expect(controller.getStats()['working'], 1);
      controller.sourceIdsByHash[a.getHash()] = {'s2'};
      expect(controller.visibleConfigs.map((c) => c.getHash()), [b.getHash()]);
      expect(controller.getStats()['working'], 0);
      expect(controller.getFilteredConfigs().length, 1);
      controller.sources[1] = controller.sources[1].copyWith(isEnabled: true);
      expect(controller.getFilteredConfigs().length, 2);
      expect(controller.getStats()['working'], 1);
      // The original instance is different from the rehydrated object.
      expect(await controller.deleteConfig(b), isTrue);
      expect(controller.getStats()['total'], 1);
    });
  });
}
