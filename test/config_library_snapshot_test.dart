import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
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
}
