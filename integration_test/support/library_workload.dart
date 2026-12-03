// Shared profile-mode and host functional workload. Synthetic data only.
import 'dart:io';

import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/controllers/connection_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/screens/library_screen.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/github_service.dart';
import 'package:blackout_kit_mobile/services/localization_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:blackout_kit_mobile/widgets/config_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

class _OfflineConnection extends GetxController implements ConnectionController {
  @override
  Future<void> ensureEngineAvailability() async {}

  @override
  bool isProtocolSupported(String protocol) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected connection operation in offline UI lab');
}

class SyntheticLibraryWorkload {
  static const profileCount = 2000;
  static const searchChanges = 20;
  static const scrollDrags = 12;
  late final Directory directory;
  late final ConfigController controller;

  Future<void> initialize() async {
    directory = await Directory.systemTemp.createTemp('blackout_ui_lab_');
    Hive.init(directory.path);
    final logger = Logger(level: Level.off);
    final service = ConfigService(keyStore: MemoryKeyStore(), logger: logger);
    await service.initialize();
    expect(service.isVaultLocked, isFalse);
    final scanner = TesterService(logger: logger);
    controller = Get.put(ConfigController(
      configService: service,
      githubService: GitHubService(logger: logger),
      testerService: scanner,
      logger: logger,
    ));
    await controller.initialize();
    Get.put<ConnectionController>(_OfflineConnection());
    final profiles = List.generate(profileCount, (i) => ConfigParser.parse(
        'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
    controller.allConfigs.value = profiles;
    controller.testResults.value = {
      for (var i = 0; i < profileCount; i++)
        profiles[i].getHash(): TestResult.success(configHash: profiles[i].getHash(), latencyMs: i + 1),
    };
  }

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(GetMaterialApp(
      translations: LocalizationService(), locale: const Locale('en'),
      theme: ThemeData(useMaterial3: true), home: const LibraryScreen(),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(LibraryScreen), findsOneWidget);
    expect(controller.getFilteredConfigs(), hasLength(profileCount));
  }

  Future<void> exercise(WidgetTester tester) async {
    const expectedCounts = [1, 1111, 111, 111, 111, 111, 111, 111, 111, 111];
    for (var i = 0; i < searchChanges; i++) {
      final digit = i % 10;
      final query = 'fixture$digit';
      controller.searchQuery.value = query;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(controller.getFilteredConfigs(), hasLength(expectedCounts[digit]));
      final tiles = tester.widgetList<ConfigTile>(find.byType(ConfigTile));
      expect(tiles, isNotEmpty);
      expect(tiles.every((tile) => tile.config.displayName.toLowerCase().startsWith(query)), isTrue);
    }
    controller.searchQuery.value = '';
    await tester.pumpAndSettle();
    expect(controller.getFilteredConfigs(), hasLength(profileCount));
    final list = find.byType(ListView);
    expect(list, findsOneWidget);
    final scrollable = find.descendant(of: list, matching: find.byType(Scrollable));
    expect(scrollable, findsOneWidget);
    final position = tester.state<ScrollableState>(scrollable).position;
    for (var i = 0; i < scrollDrags; i++) {
      final before = position.pixels;
      // Upward drags only: never trigger the pull-to-refresh network action.
      await tester.drag(list, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(before));
    }
    expect(controller.isRefreshing.value, isFalse);
    expect(tester.takeException(), isNull);
  }

  Future<void> close() async {
    Get.reset();
    await Hive.close();
    await directory.delete(recursive: true);
  }
}
