import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import '../tool/vault_disk_experiment.dart';
import '../tool/vault_generation_experiment.dart';
import '../tool/vault_migration_experiment.dart';
import '../tool/vault_record_experiment.dart';

void main() {
  const generation = '0123456789abcdef0123456789abcdef';
  final oldKey = List<int>.generate(32, (i) => i);
  final newKey = List<int>.generate(32, (i) => 255 - i);
  late Directory root;
  late Directory target;
  late Map<String, Map<dynamic, dynamic>> source;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bk_migration_fixture');
    target = await Directory('${root.path}/target').create();
    Hive.init(root.path);
    source = {
      'configs': {
        'profile-canary': {
          'protocol': 'openvpn',
          'openVpnLogin': {
            'username': 'fixture-account',
            'password': 'fixture-secret'
          },
          'sourceIds': ['fixture-source'],
          'enabled': true,
        },
        '_dedup_hashes': {'fixture-hash': true},
      },
      'sources': {
        'fixture-source': {
          'url': 'https://fixture.invalid/token',
          'enabled': false
        },
      },
      'test_results': {
        'fixture-result': {'latency': 23.5, 'attempts': 3, 'error': null},
      },
    };
    for (final entry in source.entries) {
      final box = await Hive.openBox<dynamic>('fixture_${entry.key}_v2',
          encryptionCipher: HiveAesCipher(oldKey), crashRecovery: false);
      await box.putAll(entry.value);
      await box.flush();
      await box.close();
    }
  });

  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  Future<Map<String, Map<dynamic, dynamic>>> readLegacy() async {
    final result = <String, Map<dynamic, dynamic>>{};
    for (final name in VaultMigrationExperiment.boxes) {
      final box = await Hive.openBox<dynamic>('fixture_${name}_v2',
          encryptionCipher: HiveAesCipher(oldKey), crashRecovery: false);
      try {
        result[name] = box.toMap();
      } finally {
        await box.close();
      }
    }
    return result;
  }

  Future<void> migrate(Map<String, Map<dynamic, dynamic>> values,
          {void Function(VaultDiskBoundary)? checkpoint, List<int>? key}) =>
      VaultMigrationExperiment(VaultDiskExperiment(target)).migrate(
          source: values,
          legacyKey: oldKey,
          newKey: key ?? newKey,
          generation: generation,
          checkpoint: checkpoint);

  test('encrypted Hive fixture migrates all boxes, preserving originals',
      () async {
    final legacy = await readLegacy();
    expect(legacy, source);
    await migrate(legacy);
    final records = await VaultDiskExperiment(target)
        .readCommittedRecords(key: newKey, generation: generation);
    expect(records.length, 4);
    for (final record in records) {
      final data = await VaultRecordExperiment().open(
          key: newKey,
          box: record.box,
          recordKey: record.recordKey,
          envelope: record.envelope);
      expect(
          jsonDecode(utf8.decode(data)), source[record.box]![record.recordKey]);
      data.fillRange(0, data.length, 0);
    }
    expect(await readLegacy(), source);
    expect(
        await VaultDiskExperiment(target).inspect(
            key: oldKey, generation: generation, expectCommitted: true),
        VaultGenerationState.locked);
    await for (final entity in Directory('${target.path}/$generation').list()) {
      if (entity is File) {
        expect(latin1.decode(await entity.readAsBytes()),
            isNot(contains('fixture-secret')));
      }
    }
  });

  for (final boundary in VaultDiskBoundary.values) {
    test('interrupted migration at ${boundary.name} preserves legacy',
        () async {
      await expectLater(
          migrate(await readLegacy(), checkpoint: (step) {
            if (step == boundary) throw StateError('synthetic interruption');
          }),
          throwsStateError);
      expect(await readLegacy(), source);
      final state = await VaultDiskExperiment(target)
          .inspect(key: newKey, generation: generation, expectCommitted: true);
      expect(
          state,
          boundary == VaultDiskBoundary.commitFlushed
              ? VaultGenerationState.committed
              : VaultGenerationState.locked);
      await expectLater(migrate(await readLegacy()), throwsStateError);
    });
  }

  test('unsupported nested types and missing boxes fail before staging',
      () async {
    for (final bad in [
      Uint8List(3),
      DateTime(2026),
      double.nan,
      {1: 'bad'}
    ]) {
      final copy = await readLegacy();
      copy['test_results']!['bad'] = {'bad': bad};
      await expectLater(migrate(copy), throwsFormatException);
      expect(await target.list().isEmpty, isTrue);
    }
    final incomplete = await readLegacy()
      ..remove('sources');
    await expectLater(migrate(incomplete), throwsFormatException);
    expect(await target.list().isEmpty, isTrue);
    expect(await readLegacy(), source);
  });

  test('refuses reuse of old key and leaves no staged generation', () async {
    await expectLater(
        migrate(await readLegacy(), key: oldKey), throwsArgumentError);
    expect(await target.list().isEmpty, isTrue);
  });
}
