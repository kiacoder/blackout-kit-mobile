// Host-only benchmark of result updates during alphabetical browsing.
import 'dart:convert';
import 'dart:io';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import '../test/performance/combined_filter_test.dart' show fixtureController;

void main() {
  test('result updates no longer sort the alphabetical library', () async {
    const calls = 100;
    final root = await Directory.systemTemp.createTemp('bk_sort_cache_bench');
    Hive.init(root.path);
    final controller = await fixtureController(2000);
    try {
      controller.sortBy.value = 'name';
      final expected = controller.getFilteredConfigs();
      final updates = List.generate(calls, (i) => TestResult.success(
          configHash: expected[i % expected.length].getHash(), latencyMs: i));
      List<Config> legacy() => [
        for (final config in controller.visibleConfigs) config,
      ]..sort((a, b) => a.displayName.compareTo(b.displayName));
      expect(legacy(), expected);
      int measure(bool current) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (final result in updates) {
          controller.testResults[result.configHash] = result.copyWith();
          rows += (current ? controller.getFilteredConfigs() : legacy()).length;
        }
        watch.stop();
        expect(rows, calls * expected.length);
        expect(controller.getFilteredConfigs(), expected);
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
      stdout.writeln('SORT_CACHE_BENCHMARK ${jsonEncode({
        'seeded_profiles': 2000, 'visible_profiles': expected.length,
        'updates': calls, 'repetitions': 7,
        'legacy': stats(before), 'current': stats(after),
      })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
