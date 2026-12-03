import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/config_source.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/services/github_service.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

Config fixture(int index) => ConfigParser.parse(
    'vless://11111111-1111-1111-1111-111111111111@fixture$index.invalid:443?security=none&type=tcp#Fixture$index')!;

void main() {
  late Directory root;
  late ConfigService service;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bk_library_snapshot');
    Hive.init(root.path);
    service = ConfigService(keyStore: MemoryKeyStore());
    await service.initialize();
  });
  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('single snapshot matches separate passes for a large valid library',
      () async {
    final configs = List.generate(1000, fixture);
    expect(
        await service.saveConfigs(configs.take(500).toList(), sourceId: 's1'),
        500);
    expect(
        await service.saveConfigs(configs.skip(500).toList(), sourceId: 's2'),
        500);
    expect(await service.saveConfigs(configs.take(50).toList(), sourceId: 's2'),
        0);
    final manual = fixture(1001);
    expect(await service.saveConfig(manual), isTrue);
    final snapshot = service.loadLibrarySnapshot();
    expect(snapshot.configs.map((c) => c.getHash()),
        service.getAllConfigs().map((c) => c.getHash()));
    expect(snapshot.configs.length, 1001);
    expect(snapshot.sourceByHash, service.loadHashToSource());
    expect(snapshot.sourcesByHash, service.loadHashToSourceIds());
    expect(snapshot.savedAtByHash, service.loadHashToSavedAt());
    expect(snapshot.sourcesByHash[configs.first.getHash()], {'s1', 's2'});
    expect(snapshot.sourcesByHash.containsKey(manual.getHash()), isFalse);
  });

  test(
      'malformed ownership and inconsistent identity do not leak into visible snapshot',
      () async {
    final a = fixture(1);
    final b = fixture(2);
    final c = fixture(3);
    await service.saveConfigs([a, b, c], sourceId: 's1');
    final box = Hive.box<Map>('configs_v2');
    final aKey = 'config_${a.getHash()}';
    final bKey = 'config_${b.getHash()}';
    final aRecord = Map.of(box.get(aKey)!);
    final bRecord = Map.of(box.get(bKey)!);
    await box.put(aKey, {
      ...aRecord,
      'sourceIds': ['s1', 42]
    });
    await box.put(bKey, {...bRecord, 'rawUri': a.rawUri});
    final snapshot = service.loadLibrarySnapshot();
    expect(snapshot.configs.map((c) => c.getHash()), [c.getHash()]);
    expect(snapshot.sourcesByHash, {
      c.getHash(): {'s1'}
    });
    expect(box.containsKey(aKey), isTrue);
    expect(box.containsKey(bKey), isTrue);
  });

  test('cached identity stays equal to UTF-8 SHA-256 across repeated lookups',
      () {
    final config = ConfigParser.parse(
        'vless://11111111-1111-1111-1111-111111111111@fixture.invalid:443?security=none&type=tcp#آزمایش')!;
    final expected = sha256.convert(utf8.encode(config.rawUri)).toString();
    final digest = config.getHash();
    expect(digest, expected);
    for (var i = 0; i < 50; i++) {
      expect(identical(config.getHash(), digest), isTrue);
    }
    expect(fixture(1).getHash(), isNot(digest));
  });

  test('unavailable storage clears an earlier controller snapshot', () async {
    final config = fixture(1);
    final controller = ConfigController(
        configService: ConfigService(keyStore: MemoryKeyStore()),
        githubService: GitHubService(),
        testerService: TesterService());
    controller.allConfigs.value = [config];
    controller.sourceIdByHash[config.getHash()] = 'old';
    controller.sourceIdsByHash[config.getHash()] = {'old'};
    controller.savedAtByHash[config.getHash()] = DateTime(2026);
    await controller.loadConfigs();
    expect(controller.allConfigs, isEmpty);
    expect(controller.sourceIdByHash, isEmpty);
    expect(controller.sourceIdsByHash, isEmpty);
    expect(controller.savedAtByHash, isEmpty);
  });

  test('legacy single owner and unknown timestamp survive snapshot loading',
      () async {
    final config = fixture(1);
    await service.saveConfig(config, sourceId: 'old');
    final box = Hive.box<Map>('configs_v2');
    final key = 'config_${config.getHash()}';
    final record = Map.of(box.get(key)!)
      ..remove('sourceIds')
      ..remove('savedAt');
    await box.put(key, record);
    final snapshot = service.loadLibrarySnapshot();
    expect(snapshot.configs.single.getHash(), config.getHash());
    expect(snapshot.sourceByHash[config.getHash()], 'old');
    expect(snapshot.sourcesByHash[config.getHash()], {'old'});
    expect(snapshot.savedAtByHash, isEmpty);
  });

  test('benchmark ordering cache tracks results and visibility, not Library filters', () async {
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService());
    await controller.initialize();
    try {
      final a = fixture(1), b = fixture(2), c = fixture(3);
      controller.allConfigs.value = [a, b, c];
      controller.sources.value = const [
        ConfigSource(id: 's1', name: 'Source', owner: 'fixture', repo: 'one'),
      ];
      controller.sourceIdsByHash[b.getHash()] = {'s1'};
      controller.testResults[a.getHash()] =
          TestResult.success(configHash: a.getHash(), latencyMs: 100);
      controller.testResults[b.getHash()] =
          TestResult.success(configHash: b.getHash(), latencyMs: 10);
      final initial = controller.getBenchmarkConfigs();
      expect(initial, [b, a, c]);
      expect(identical(initial, controller.getBenchmarkConfigs()), isTrue);
      expect(() => initial.clear(), throwsUnsupportedError);
      controller.searchQuery.value = 'missing';
      controller.sortBy.value = 'name';
      controller.visibleConfigLimit.value = 100;
      expect(identical(initial, controller.getBenchmarkConfigs()), isTrue);
      expect(controller.visibleConfigLimit.value, 100);
      controller.testResults[c.getHash()] =
          TestResult.success(configHash: c.getHash(), latencyMs: 1);
      expect(controller.getBenchmarkConfigs(), [c, b, a]);
      controller.sources.value = const [
        ConfigSource(id: 's1', name: 'Source', owner: 'fixture', repo: 'one',
            isEnabled: false),
      ];
      expect(controller.getBenchmarkConfigs(), [c, a]);
      controller.allConfigs.value = [a];
      expect(controller.getBenchmarkConfigs(), [a]);
    } finally {
      controller.onClose();
    }
  });


  test('search corpus tracks ownership, names and visible profile replacement',
      () async {
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService());
    await controller.initialize();
    try {
      final a = fixture(1), b = fixture(2);
      controller.allConfigs.value = [a, b];
      controller.sources.value = [
        const ConfigSource(id: 's1', name: 'Alpha Feed', owner: 'fixture', repo: 'one'),
        const ConfigSource(id: 's2', name: 'Beta Feed', owner: 'fixture', repo: 'two'),
      ];
      controller.sourceIdsByHash[a.getHash()] = {'s1', 's2'};
      controller.sourceIdByHash[b.getHash()] = 's2';
      List<Config> search(String query) {
        controller.searchQuery.value = query;
        return controller.getFilteredConfigs();
      }
      expect(search(' ALPHA feed '), [a]);
      expect(search('vless alpha'), [a]);
      expect(search('fixture2.invalid'), [b]);
      expect(search('beta feed'), unorderedEquals([a, b]));
      controller.sources[0] = controller.sources[0].copyWith(name: 'Renamed');
      expect(search('alpha feed'), isEmpty);
      expect(search('renamed'), [a]);
      controller.sourceIdsByHash[a.getHash()] = {'s2'};
      expect(search('renamed'), isEmpty);
      expect(search('beta feed'), unorderedEquals([a, b]));
      controller.sources[1] = controller.sources[1].copyWith(isEnabled: false);
      expect(search('beta feed'), isEmpty);
      controller.allConfigs.value = [fixture(3)];
      expect(search('fixture3.invalid'), hasLength(1));
      expect(search('fixture2.invalid'), isEmpty);
    } finally {
      controller.onClose();
    }
  });


  test('source status updates preserve caches but policy changes invalidate them',
      () async {
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService());
    await controller.initialize();
    try {
      final a = fixture(1), b = fixture(2);
      controller.allConfigs.value = [a, b];
      controller.sources.value = [
        const ConfigSource(id: 's1', name: 'Feed', owner: 'fixture', repo: 'one'),
      ];
      controller.sourceIdsByHash[a.getHash()] = {'s1'};
      controller.searchQuery.value = 'feed';
      final visible = controller.visibleConfigs;
      final filtered = controller.getFilteredConfigs();
      final ranked = controller.getBenchmarkConfigs();
      expect(filtered, [a]);
      controller.visibleConfigLimit.value = 100;
      controller.sources[0] = controller.sources[0].copyWith(
          lastFetched: DateTime.utc(2026), configCount: 20, error: 'synthetic');
      expect(identical(controller.visibleConfigs, visible), isTrue);
      expect(identical(controller.getFilteredConfigs(), filtered), isTrue);
      expect(identical(controller.getBenchmarkConfigs(), ranked), isTrue);
      expect(controller.visibleConfigLimit.value, 100);
      expect(controller.sources.single.error, 'synthetic');
      controller.sources[0] = controller.sources[0].copyWith(
          name: 'Renamed', clearError: true);
      expect(controller.getFilteredConfigs(), isEmpty);
      controller.searchQuery.value = 'renamed';
      expect(controller.getFilteredConfigs(), [a]);
      controller.sources[0] = controller.sources[0].copyWith(isEnabled: false);
      expect(controller.visibleConfigs, [b]);
      expect(controller.getFilteredConfigs(), isEmpty);
      controller.sources[0] = controller.sources[0].copyWith(isEnabled: true);
      expect(controller.getFilteredConfigs(), [a]);
      controller.sources.clear();
      expect(controller.visibleConfigs, [b]);
    } finally {
      controller.onClose();
    }
  });


  test('duplicate batch skips identity index writes but persists new owners',
      () async {
    final a = fixture(1), b = fixture(2), c = fixture(3);
    await service.saveConfigs([a, b], sourceId: 's1');
    final box = Hive.box<Map>('configs_v2');
    const key = '_dedup_hashes';
    final initial = Map.of(box.get(key)!);
    final events = <BoxEvent>[];
    final subscription = box.watch(key: key).listen(events.add);
    try {
      expect(await service.saveConfigs([a, b, a], sourceId: 's1'), 0);
      expect(await service.saveConfigs([a, a], sourceId: 's2'), 0);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
      expect(box.get(key), initial);
      expect(service.loadLibrarySnapshot().sourcesByHash[a.getHash()], {'s1', 's2'});
      expect(await service.saveConfigs([a, c, c], sourceId: 's3'), 1);
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(box.get(key)!.keys, unorderedEquals([a.getHash(), b.getHash(), c.getHash()]));
      expect(service.loadLibrarySnapshot().sourcesByHash[a.getHash()], {'s1', 's2', 's3'});
      expect(service.loadLibrarySnapshot().sourcesByHash[c.getHash()], {'s3'});
      expect(box.get(key)![a.getHash()], initial[a.getHash()]);
    } finally {
      await subscription.cancel();
    }
  });


  test('duplicate ownership no-ops preserve record identity and ordered owners', () async {
    final a = fixture(1);
    await service.saveConfig(a, sourceId: 's1');
    await service.saveConfig(a, sourceId: 's2');
    final box = Hive.box<Map>('configs_v2');
    final key = 'config_${a.getHash()}';
    final original = box.get(key)!;
    final events = <BoxEvent>[];
    final subscription = box.watch(key: key).listen(events.add);
    try {
      expect(await service.saveConfigs(List.filled(20, a), sourceId: 's1'), 0);
      expect(await service.saveConfig(a, sourceId: 's2'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
      expect(identical(box.get(key), original), isTrue);
      expect(original['sourceId'], 's2');
      expect(original['sourceIds'], ['s1', 's2']);
      expect(await service.saveConfigs(List.filled(20, a), sourceId: 's3'), 0);
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(box.get(key)!['sourceId'], 's3');
      expect(box.get(key)!['sourceIds'], ['s2', 's1', 's3']);
      expect(original['sourceIds'], ['s1', 's2']);
    } finally {
      await subscription.cancel();
    }
  });


  test('ordering caches ignore unrelated result and date updates', () async {
    final controller = ConfigController(configService: service,
        githubService: GitHubService(), testerService: TesterService());
    await controller.initialize();
    try {
      final a = fixture(1), b = fixture(2);
      controller.allConfigs.value = [b, a];
      controller.sortBy.value = 'name';
      final names = controller.getFilteredConfigs();
      expect(names, [a, b]);
      controller.visibleConfigLimit.value = 100;
      controller.recordTestResults([
        TestResult.success(configHash: a.getHash(), latencyMs: 30),
        TestResult.success(configHash: b.getHash(), latencyMs: 10),
      ]);
      expect(identical(controller.getFilteredConfigs(), names), isTrue);
      expect(controller.visibleConfigLimit.value, 100);
      expect(controller.getStats()['working'], 2);
      expect(controller.getBenchmarkConfigs(), [b, a]);
      controller.savedAtByHash.value = {
        a.getHash(): DateTime.utc(2026, 1, 1),
        b.getHash(): DateTime.utc(2026, 1, 2),
      };
      expect(identical(controller.getFilteredConfigs(), names), isTrue);
      controller.sortBy.value = 'recently_added';
      final dates = controller.getFilteredConfigs();
      expect(dates, [b, a]);
      controller.visibleConfigLimit.value = 100;
      controller.testResults[a.getHash()] =
          TestResult.success(configHash: a.getHash(), latencyMs: 1);
      expect(identical(controller.getFilteredConfigs(), dates), isTrue);
      expect(controller.visibleConfigLimit.value, 100);
      controller.savedAtByHash[a.getHash()] = DateTime.utc(2026, 1, 3);
      expect(controller.getFilteredConfigs(), [a, b]);
      controller.sortBy.value = 'speed';
      final speed = controller.getFilteredConfigs();
      expect(speed, [a, b]);
      controller.savedAtByHash[b.getHash()] = DateTime.utc(2026, 1, 4);
      expect(identical(controller.getFilteredConfigs(), speed), isTrue);
      controller.testResults[b.getHash()] =
          TestResult.success(configHash: b.getHash(), latencyMs: 0);
      expect(controller.getFilteredConfigs(), [b, a]);
      controller.sources.value = [
        const ConfigSource(id: 's1', name: 'Feed', owner: 'fixture', repo: 'one'),
      ];
      controller.sourceIdsByHash[b.getHash()] = {'s1'};
      controller.sources[0] = controller.sources[0].copyWith(isEnabled: false);
      expect(controller.getFilteredConfigs(), [a]);
      expect(await controller.flushTestResults(), isTrue);
    } finally {
      controller.onClose();
    }
  });


  test('uninitialized controller does not reuse an untracked filter cache', () {
    final controller = ConfigController(configService: service,
        githubService: GitHubService(), testerService: TesterService());
    try {
      final a = fixture(1), b = fixture(2);
      controller.allConfigs.value = [a];
      expect(controller.getFilteredConfigs(), [a]);
      controller.allConfigs.value = [b];
      expect(controller.getFilteredConfigs(), [b]);
    } finally {
      controller.onClose();
    }
  });


  test('measurement caches ignore date updates but follow results and ownership', () async {
    final controller = ConfigController(configService: service,
        githubService: GitHubService(), testerService: TesterService());
    await controller.initialize();
    try {
      final a = fixture(1), b = fixture(2), c = fixture(3);
      controller.allConfigs.value = [a, b, c];
      controller.sources.value = [
        const ConfigSource(id: 's1', name: 'Feed', owner: 'fixture', repo: 'one'),
      ];
      controller.sourceIdsByHash[a.getHash()] = {'s1'};
      expect(controller.getTopConfigs(limit: 1), isEmpty);
      controller.testResults.value = {
        a.getHash(): TestResult.success(configHash: a.getHash(), latencyMs: 1),
        b.getHash(): TestResult.success(configHash: b.getHash(), latencyMs: 1),
        c.getHash(): TestResult.success(configHash: c.getHash()),
      };
      final ranked = controller.getBenchmarkConfigs();
      final stats = controller.getStats();
      final top = controller.getTopConfigs(limit: 1);
      expect(top, [a]);
      top.clear();
      expect(controller.getTopConfigs(limit: 1), [a]);
      controller.savedAtByHash[a.getHash()] = DateTime.utc(2026, 12, 3);
      expect(identical(controller.getBenchmarkConfigs(), ranked), isTrue);
      expect(identical(controller.getStats(), stats), isTrue);
      expect(controller.getTopConfigs(limit: 1), [a]);
      controller.sources[0] = controller.sources[0].copyWith(isEnabled: false);
      expect(controller.getTopConfigs(limit: 1), [b]);
      expect(controller.getBenchmarkConfigs(), [b, c]);
      expect(controller.getStats()['working'], 2);
      controller.testResults[b.getHash()] =
          TestResult.failed(configHash: b.getHash(), error: 'synthetic');
      expect(controller.getTopConfigs(limit: 1), [c]);
      controller.testResults.clear();
      expect(controller.getTopConfigs(limit: 1), isEmpty);
      expect(controller.getStats()['working'], 0);
      controller.allConfigs.value = [a];
      controller.sources[0] = controller.sources[0].copyWith(isEnabled: true);
      controller.recordTestResults([
        TestResult.success(configHash: a.getHash(), latencyMs: 3),
      ]);
      expect(controller.getTopConfigs(limit: 1), [a]);
      expect(await controller.flushTestResults(), isTrue);
    } finally {
      controller.onClose();
    }
  });

}
