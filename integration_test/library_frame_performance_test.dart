// Run only on an explicitly authorized disposable device, in profile mode.
// Synthetic encrypted temporary Hive store; no app.main(), VPN or network work.
import 'dart:io';
import 'dart:ui' show FrameTiming;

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
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:integration_test/integration_test.dart';
import 'package:logger/logger.dart';

import 'support/frame_summary.dart';

// The real controller has startup platform work. This UI fixture only
// implements the two read-only capability calls exercised by LibraryScreen.
class _OfflineConnection extends GetxController implements ConnectionController {
  @override
  Future<void> ensureEngineAvailability() async {}

  @override
  bool isProtocolSupported(String protocol) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected connection operation in offline UI lab');
}

class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network disabled for synthetic UI performance test');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('BLACKOUT_PERFORMANCE_LAB');
  testWidgets('profile synthetic library search and scroll', (tester) async {
    expect(kProfileMode, isTrue, reason: 'Debug/JIT frames are not acceptance evidence');
    const count = 2000;
    final directory = await Directory.systemTemp.createTemp('blackout_ui_lab_');
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = _OfflineHttp();
    Hive.init(directory.path);
    try {
      final logger = Logger(level: Level.off);
      final service = ConfigService(keyStore: MemoryKeyStore(), logger: logger);
      await service.initialize();
      expect(service.isVaultLocked, isFalse);
      final scanner = TesterService(logger: logger);
      final controller = Get.put(ConfigController(
        configService: service, githubService: GitHubService(logger: logger),
        testerService: scanner, logger: logger,
      ));
      await controller.initialize();
      Get.put<ConnectionController>(_OfflineConnection());
      final profiles = List.generate(count, (i) => ConfigParser.parse(
          'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      controller.allConfigs.value = profiles;
      controller.testResults.value = {
        for (var i = 0; i < count; i++)
          profiles[i].getHash(): TestResult.success(configHash: profiles[i].getHash(), latencyMs: i + 1),
      };
      await tester.pumpWidget(GetMaterialApp(
        translations: LocalizationService(), locale: const Locale('en'),
        theme: ThemeData(useMaterial3: true), home: const LibraryScreen(),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(LibraryScreen), findsOneWidget);
      expect(controller.getFilteredConfigs(), hasLength(count));
      // Flush engine batches from setup before taking bounded measurements.
      await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
      final samples = <FrameTiming>[];
      void collect(List<FrameTiming> frames) => samples.addAll(frames);
      binding.addTimingsCallback(collect);
      try {
        for (var i = 0; i < 20; i++) {
          final query = 'fixture${i % 10}';
          controller.searchQuery.value = query;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 32));
          expect(controller.getFilteredConfigs(), isNotEmpty);
        }
        controller.searchQuery.value = '';
        await tester.pumpAndSettle();
        final list = find.byType(ListView);
        expect(list, findsOneWidget);
        for (var i = 0; i < 12; i++) {
          await tester.drag(list, Offset(0, i < 6 ? -220 : 220));
          await tester.pumpAndSettle();
        }
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
      } finally {
        binding.removeTimingsCallback(collect);
      }
      expect(tester.takeException(), isNull);
      binding.reportData ??= <String, dynamic>{};
      binding.reportData!['blackout_library_frames'] = {
        'scope': 'profile-mode synthetic library; no VPN or production data',
        'profiles': count, 'search_changes': 20, 'scroll_drags': 12,
        'budget_reference_us': 16667,
        'build': summarizeFrameMicros(samples.map((f) => f.buildDuration.inMicroseconds).toList()),
        'raster': summarizeFrameMicros(samples.map((f) => f.rasterDuration.inMicroseconds).toList()),
        'total_span': summarizeFrameMicros(samples.map((f) => f.totalSpan.inMicroseconds).toList()),
      };
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      Get.reset();
      await Hive.close();
      await directory.delete(recursive: true);
      HttpOverrides.global = previousHttp;
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 3)));
}
