// Opt-in host benchmark, includes index construction and verifies ordering.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/scan_batch_index.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/performance/scan_batch_index_test.dart' show legacySort, profile;

void main() {
  test('matched scan batch ranking and identity lookup', () {
    const count = 500, calls = 30, repeats = 7;
    final batch = List.generate(count, profile);
    final results = [
      for (var i = 0; i < count; i++)
        TestResult.success(configHash: batch[i].getHash(), latencyMs: (i * 13) % 97),
    ]..shuffle(Random(19));
    final cached = <String, TestResult>{};
    final expected = List.of(results);
    legacySort(expected, batch, cached, 'vless');
    final actual = List.of(results);
    ScanBatchIndex(batch).sortForAttempts(actual, cached, 'vless');
    expect(actual, expected);
    int measure(bool indexed) {
      final timer = Stopwatch()..start();
      var found = 0;
      for (var i = 0; i < calls; i++) {
        final rows = List.of(results);
        if (indexed) {
          final index = ScanBatchIndex(batch);
          index.sortForAttempts(rows, cached, 'vless');
          for (final row in rows) {
            if (index[row.configHash] != null) found++;
          }
        } else {
          legacySort(rows, batch, cached, 'vless');
          for (final row in rows) {
            Config? match;
            for (final config in batch) {
              if (config.getHash() == row.configHash) {
                match = config;
                break;
              }
            }
            if (match != null) found++;
          }
        }
      }
      timer.stop();
      expect(found, count * calls);
      return timer.elapsedMicroseconds;
    }
    measure(false);
    measure(true);
    final before = <int>[], after = <int>[];
    for (var i = 0; i < repeats; i++) {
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
      return {'min_us': values.first, 'median_us': values[repeats ~/ 2], 'max_us': values.last};
    }
    stdout.writeln('SCAN_BATCH_BENCHMARK ${jsonEncode({
      'profiles': count, 'calls': calls, 'repetitions': repeats,
      'legacy_linear_lookup': stats(before), 'indexed_lookup': stats(after),
    })}');
  });
}
