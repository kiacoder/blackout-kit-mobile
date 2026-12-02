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
  int snapshotReads = 0;
  Completer<void>? snapshotObserved;

  @override
  ConfigLibrarySnapshot loadLibrarySnapshot() {
    snapshotReads++;
    final result = super.loadLibrarySnapshot();
    final observed = snapshotObserved;
    if (observed != null && !observed.isCompleted) observed.complete();
    return result;
  }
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

class _FixtureFeeds extends GitHubService {
  final Map<String, Completer<List<Config>>> pending = {};

  @override
  Future<List<Config>> fetchConfigsFromSource(ConfigSource source,
      {String? filePattern}) =>
      (pending[source.id] ??= Completer<List<Config>>()).future;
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

  test('populated bulk refresh reads one final snapshot, including shared owners',
      () async {
    final feeds = _FixtureFeeds();
    controller = ConfigController(
        configService: service, githubService: feeds,
        testerService: TesterService());
    final old = fixture(0), shared = fixture(1), other = fixture(2);
    await service.saveConfig(old);
    await controller.loadConfigs();
    service.snapshotReads = 0;
    controller.sources.value = const [
      ConfigSource(id: 's1', name: 'One', owner: 'a', repo: 'a'),
      ConfigSource(id: 's2', name: 'Two', owner: 'b', repo: 'b'),
      ConfigSource(id: 's3', name: 'Three', owner: 'c', repo: 'c'),
    ];
    final refresh = controller.fetchFromAllSources(force: true);
    expect(feeds.pending.keys, containsAll(['s1', 's2', 's3']));
    feeds.pending['s1']!.complete([shared]);
    feeds.pending['s2']!.complete([shared, other]);
    feeds.pending['s3']!.completeError(StateError('fixture failure'));
    expect(await refresh, 2);
    expect(service.snapshotReads, 1);
    expect(controller.allConfigs.map((c) => c.getHash()),
        unorderedEquals([old.getHash(), shared.getHash(), other.getHash()]));
    expect(controller.sourceIdsByHash[shared.getHash()], {'s1', 's2'});
    expect(controller.sources.firstWhere((s) => s.id == 's3').error, isNotNull);
    expect(controller.isRefreshing.value, isFalse);
  });

  test('single source refresh still publishes its own snapshot', () async {
    final feeds = _FixtureFeeds();
    controller = ConfigController(
        configService: service, githubService: feeds,
        testerService: TesterService());
    const source = ConfigSource(id: 's1', name: 'One', owner: 'a', repo: 'a');
    controller.sources.value = [source];
    final refresh = controller.fetchFromSource(source);
    feeds.pending['s1']!.complete([fixture(5)]);
    expect(await refresh, 1);
    expect(service.snapshotReads, 1);
    expect(controller.allConfigs, hasLength(1));
  });


  test('empty bulk refresh publishes the first nonempty source before slow peers',
      () async {
    final feeds = _FixtureFeeds();
    controller = ConfigController(
        configService: service, githubService: feeds,
        testerService: TesterService());
    controller.sources.value = const [
      ConfigSource(id: 's1', name: 'One', owner: 'a', repo: 'a'),
      ConfigSource(id: 's2', name: 'Two', owner: 'b', repo: 'b'),
    ];
    service.snapshotObserved = Completer<void>();
    final refresh = controller.fetchFromAllSources(force: true);
    final first = fixture(10), second = fixture(11);
    feeds.pending['s1']!.complete([first]);
    try {
      await service.snapshotObserved!.future.timeout(const Duration(seconds: 5));
      expect(controller.allConfigs.map((c) => c.getHash()), [first.getHash()]);
      expect(controller.isRefreshing.value, isTrue);
    } finally {
      feeds.pending['s2']!.complete([second]);
      await refresh;
    }
    expect(service.snapshotReads, 2);
    expect(controller.allConfigs.map((c) => c.getHash()),
        unorderedEquals([first.getHash(), second.getHash()]));
    expect(controller.isRefreshing.value, isFalse);
  });

}
