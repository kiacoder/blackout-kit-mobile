// Host-only comparison of prior measurement paths on unchanged/date-only reads.
import 'dart:convert';
import 'dart:io';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import '../test/performance/combined_filter_test.dart' show fixtureController;

void main() {
  test('reuse measurement selection and ranking across date updates', () async {
    const calls = 100;
    final root = await Directory.systemTemp.createTemp('bk_measurement_cache');
    Hive.init(root.path);
    final controller = await fixtureController(2000);
    try {
      final profiles = controller.visibleConfigs;
      controller.testResults.value = {
        for (var i = 0; i < profiles.length; i++)
          profiles[i].getHash(): TestResult.success(
              configHash: profiles[i].getHash(),
              latencyMs: 1 + (i * 1979) % profiles.length),
      };
      final expectedTop = controller.getTopConfigs(limit: 1).single;
      final expectedRank = controller.getBenchmarkConfigs();
      Config? legacyTop() {
        Config? fastest;
        int? fastestMs;
        for (final config in controller.visibleConfigs) {
          final result = controller.testResults[config.getHash()];
          if (result?.isWorking != true) continue;
          final latency = result!.latencyMs ?? (1 << 30);
          if (fastestMs == null || latency < fastestMs) {
            fastest = config;
            fastestMs = latency;
          }
        }
        return fastest;
      }

      List<Config> legacyRank() => List<Config>.of(controller.visibleConfigs)
        ..sort((a, b) {
          final aMs = controller.testResults[a.getHash()]?.latencyMs ?? (1 << 30);
          final bMs = controller.testResults[b.getHash()]?.latencyMs ?? (1 << 30);
          return aMs.compareTo(bMs);
        });

      expect(legacyTop(), expectedTop);
      expect(legacyRank(), expectedRank);
      final dates = List.generate(calls, (i) => DateTime.utc(2026, 1, 1, 0, i));
      int measure(bool current) {
        final watch = Stopwatch()..start();
        Config? top;
        List<Config>? ranked;
        var count = 0;
        for (final date in dates) {
          controller.savedAtByHash[profiles.first.getHash()] = date;
          top = current ? controller.getTopConfigs(limit: 1).single : legacyTop();
          ranked = current ? controller.getBenchmarkConfigs() : legacyRank();
          count += ranked.length;
        }
        watch.stop();
        expect(top, expectedTop);
        expect(ranked, expectedRank);
        expect(count, profiles.length * calls);
        return watch.elapsedMicroseconds;
      }

      measure(false);
      measure(true);
      final before = <int>[], after = <int>[];
      for (var i = 0; i < 7; i++) {
        if (i.isEven) {
          before.add(measure(false));
          after.add(measure(true));
        } else {
          after.add(measure(true));
          before.add(measure(false));
        }
      }
      Map<String, int> stats(List<int> values) {
        values.sort();
        return {'min_us': values.first, 'median_us': values[3], 'max_us': values.last};
      }
      stdout.writeln('MEASUREMENT_CACHE_BENCHMARK ${jsonEncode({
        'seeded_profiles': 2000, 'visible_profiles': profiles.length,
        'date_updates': calls, 'repetitions': 7,
        'legacy': stats(before), 'current': stats(after),
      })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
