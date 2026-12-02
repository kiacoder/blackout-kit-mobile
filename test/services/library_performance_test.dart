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
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

class _MeasuredService extends ConfigService {
  _MeasuredService(MemoryKeyStore store) : super(keyStore: store);
  final batches = <int>[];
  int sourceReads = 0;
  bool failNext = false;
  Completer<void>? gate;

  @override
  List<Config> getConfigsBySource(String sourceId) {
    sourceReads++;
    return super.getConfigsBySource(sourceId);
  }

  @override
  Future<bool> saveLibraryTestResults(Iterable<TestResult> results) async {
    final rows = results.toList();
    batches.add(rows.length);
    final waiting = gate;
    if (waiting != null) await waiting.future;
    if (failNext) {
      failNext = false;
      return false;
    }
    return super.saveLibraryTestResults(rows);
  }
}

Config fixture(int i) => ConfigParser.parse(
    'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!;

void main() {
  late Directory root;
  late MemoryKeyStore key;
  late _MeasuredService service;
  late ConfigController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bk_performance_fixture');
    Hive.init(root.path);
    key = MemoryKeyStore();
    service = _MeasuredService(key);
    await service.initialize();
    controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService());
  });

  tearDown(() async {
    await controller.flushTestResults();
    controller.onClose();
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('1000-profile filter uses in-memory ownership including shared sources',
      () async {
    final configs = List.generate(1000, fixture);
    await service.saveConfigs(configs, sourceId: 's1');
    await service.saveConfigs(configs.take(100).toList(), sourceId: 's2');
    await controller.loadConfigs();
    controller.sources.value = const [
      ConfigSource(id: 's1', name: 'One', owner: 'a', repo: 'a'),
      ConfigSource(id: 's2', name: 'Two', owner: 'b', repo: 'b'),
    ];
    controller.filterSource.value = 's2';
    expect(controller.getFilteredConfigs().length, 100);
    expect(service.sourceReads, 0);
    final first = controller.getFilteredConfigs();
    for (var i = 0; i < 100; i++) {
      expect(identical(controller.getFilteredConfigs(), first), isTrue);
    }
    controller.filterSource.value = 's1';
    expect(controller.getFilteredConfigs().length, 1000);
    expect(service.sourceReads, 0);
  });

  test('1000 updates coalesce into one batch and survive reopen', () async {
    final configs = List.generate(1000, fixture);
    await service.saveConfigs(configs);
    for (final config in configs) {
      controller.recordTestResults(
          [TestResult.success(configHash: config.getHash(), latencyMs: 42)]);
    }
    expect(await controller.flushTestResults(), isTrue);
    expect(service.batches, [1000]);
    await Hive.close();
    final reopened = ConfigService(keyStore: key);
    await reopened.initialize();
    final loaded = reopened.loadTestResults();
    expect(loaded.length, 1000);
    expect(loaded.values.every((r) => r.latencyMs == 42), isTrue);
  });

  test('failed batch retries latest result without losing concurrent update',
      () async {
    final config = fixture(1);
    await service.saveConfig(config);
    final hash = config.getHash();
    service.failNext = true;
    service.gate = Completer<void>();
    controller.recordTestResults(
        [TestResult.success(configHash: hash, latencyMs: 50)]);
    final first = controller.flushTestResults();
    controller.recordTestResults(
        [TestResult.success(configHash: hash, latencyMs: 20)]);
    service.gate!.complete();
    expect(await first, isFalse);
    service.gate = null;
    expect(await controller.flushTestResults(), isTrue);
    expect(service.batches, [1, 1]);
    expect(service.loadTestResults()[hash]!.latencyMs, 20);
  });

  test('queued results cannot recreate a deleted profile measurement',
      () async {
    final config = fixture(1);
    await service.saveConfig(config);
    final hash = config.getHash();
    controller.recordTestResults([TestResult.success(configHash: hash)]);
    expect(await service.deleteConfig(hash), isTrue);
    expect(await controller.flushTestResults(), isTrue);
    expect(service.loadTestResults(), isEmpty);
  });
}
