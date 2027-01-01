// Matched duplicate-only workload, pre-change branch directly on encrypted Hive.
import 'dart:convert';
import 'dart:io';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

void main() {
  test('matched unchanged-feed import', () async {
    const count = 2000, calls = 30;
    final root = await Directory.systemTemp.createTemp('bk_noop_bench');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    try {
      await service.initialize();
      final profiles = List.generate(count, (i) => ConfigParser.parse(
          'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      expect(await service.saveConfigs(profiles, sourceId: 's1'), count);
      expect(await service.saveConfigs(profiles, sourceId: 's2'), 0);
      final box = Hive.box<Map>('configs_v2');
      Future<void> legacy() async {
        final dedup = box.get('_dedup_hashes')!;
        final batch = <String, Map<String, dynamic>>{};
        for (final config in profiles) {
          final hash = config.getHash();
          if (!dedup.containsKey(hash)) throw StateError('Expected duplicate');
          final key = 'config_$hash';
          final existing = box.get(key)!;
          final next = Map<String, dynamic>.from(existing);
          final ids = <String>{
            if (existing['sourceId'] is String) existing['sourceId'] as String,
            ...((existing['sourceIds'] as List?)?.cast<String>() ?? const []),
          };
          if (ids.add('s1')) {
            next['sourceIds'] = ids.toList();
            next['sourceId'] = 's1';
            batch[key] = next;
          }
        }
        if (batch.isNotEmpty) throw StateError('Unexpected writes');
      }

      Future<int> measure(bool current, int iterations) async {
        final watch = Stopwatch()..start();
        for (var i = 0; i < iterations; i++) {
          if (current) {
            expect(await service.saveConfigs(profiles, sourceId: 's1'), 0);
          } else {
            await legacy();
          }
        }
        return watch.elapsedMicroseconds;
      }

      final events = <BoxEvent>[];
      final subscription = box.watch().listen(events.add);
      try {
        await measure(false, 2);
        await measure(true, 2);
        final before = <int>[], after = <int>[];
        for (var i = 0; i < 7; i++) {
          if (i.isEven) {
            before.add(await measure(false, calls));
            after.add(await measure(true, calls));
          } else {
            after.add(await measure(true, calls));
            before.add(await measure(false, calls));
          }
        }
        await Future<void>.delayed(Duration.zero);
        expect(events, isEmpty);
        final snapshot = service.loadLibrarySnapshot();
        expect(snapshot.configs.length, count);
        for (final profile in profiles) {
          expect(snapshot.sourcesByHash[profile.getHash()], {'s1', 's2'});
          expect(snapshot.sourceByHash[profile.getHash()], 's2');
        }
        Map<String, int> stats(List<int> values) {
          values.sort();
          return {'min_us': values.first, 'median_us': values[3], 'max_us': values.last};
        }
        stdout.writeln('DUPLICATE_NOOP_BENCHMARK ${jsonEncode({
          'profiles': count, 'calls': calls, 'repetitions': 7,
          'legacy': stats(before), 'current': stats(after),
        })}');
      } finally {
        await subscription.cancel();
      }
    } finally {
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
