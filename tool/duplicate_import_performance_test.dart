// Opt-in host benchmark for the duplicate-only portion of saveConfigs.
// Actual encrypted Hive writes; no network, production profiles or keys.
import 'dart:convert';
import 'dart:io';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

Future<void> legacyDuplicateImport(
    Box<Map> box, List<Config> profiles, String sourceId) async {
  final dedup = Map<dynamic, dynamic>.of(box.get('_dedup_hashes')!);
  final batch = <String, Map<String, dynamic>>{};
  for (final config in profiles) {
    final hash = config.getHash();
    if (!dedup.containsKey(hash)) {
      throw StateError('Expected duplicate-only fixture');
    }
    final key = 'config_$hash';
    final existing = box.get(key)!;
    final next = Map<String, dynamic>.from(existing);
    final ids = <String>{
      if (existing['sourceId'] is String) existing['sourceId'] as String,
      ...((existing['sourceIds'] as List?)?.cast<String>() ?? const []),
    };
    if (ids.add(sourceId)) {
      next['sourceIds'] = ids.toList();
      next['sourceId'] = sourceId;
      batch[key] = next;
    }
  }
  if (batch.isEmpty) return;
  await box.putAll(batch);
  await box.put('_dedup_hashes', dedup);
}

Map<String, int> stats(List<int> values) {
  final sorted = List.of(values)..sort();
  return {
    'min_us': sorted.first,
    'median_us': sorted[sorted.length ~/ 2],
    'max_us': sorted.last,
  };
}

void main() {
  test('matched duplicate import on encrypted library', () async {
    const count = 2000, repeats = 7, subset = 100, noopCalls = 30;
    final root = await Directory.systemTemp.createTemp('bk_duplicate_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    try {
      await service.initialize();
      final profiles = List.generate(count, (i) => ConfigParser.parse(
          'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      expect(await service.saveConfigs(profiles, sourceId: 'original'), count);
      final box = Hive.box<Map>('configs_v2');
      final oldProfiles = profiles.take(subset).toList();
      final newProfiles = profiles.skip(subset).take(subset).toList();
      Future<int> measure(bool indexed, String source, int calls) async {
        final watch = Stopwatch()..start();
        for (var i = 0; i < calls; i++) {
          if (indexed) {
            final saved = await service.saveConfigs(newProfiles, sourceId: source);
            if (saved != 0) throw StateError('Duplicate admitted as new');
          } else {
            await legacyDuplicateImport(box, oldProfiles, source);
          }
        }
        watch.stop();
        return watch.elapsedMicroseconds;
      }
      await measure(false, 'original', 1);
      await measure(true, 'original', 1);
      final oldNoop = <int>[], newNoop = <int>[];
      final oldOwner = <int>[], newOwner = <int>[];
      for (var i = 0; i < repeats; i++) {
        final source = 'owner-$i';
        if (i.isEven) {
          oldNoop.add(await measure(false, 'original', noopCalls));
          newNoop.add(await measure(true, 'original', noopCalls));
          oldOwner.add(await measure(false, source, 1));
          newOwner.add(await measure(true, source, 1));
        } else {
          newNoop.add(await measure(true, 'original', noopCalls));
          oldNoop.add(await measure(false, 'original', noopCalls));
          newOwner.add(await measure(true, source, 1));
          oldOwner.add(await measure(false, source, 1));
        }
      }
      final snapshot = service.loadLibrarySnapshot();
      expect(snapshot.configs.length, count);
      expect(box.get('_dedup_hashes')!.length, count);
      final owners = {'original', for (var i = 0; i < repeats; i++) 'owner-$i'};
      for (final profile in [...oldProfiles, ...newProfiles]) {
        expect(snapshot.sourcesByHash[profile.getHash()], owners);
      }
      stdout.writeln('DUPLICATE_IMPORT_BENCHMARK ${jsonEncode({
        'profiles': count, 'subset': subset, 'repetitions': repeats,
        'noop_calls': noopCalls, 'legacy_noop': stats(oldNoop),
        'current_noop': stats(newNoop), 'legacy_attribution': stats(oldOwner),
        'current_attribution': stats(newOwner),
      })}');
    } finally {
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
