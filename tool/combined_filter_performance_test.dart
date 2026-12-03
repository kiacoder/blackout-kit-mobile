import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import '../test/performance/combined_filter_test.dart' show fixtureController, warmCorpus, legacyCombinedFilters;

void main() {
  test('matched warm corpus combined filter workload', () async {
    final root = await Directory.systemTemp.createTemp('bk_combined_filter_bench');
    Hive.init(root.path);
    final c = await fixtureController(2000);
    try {
      final corpus = warmCorpus(c);
      final cases = [
        for (final query in ['fixture', 'alpha', 'fixture1', ''])
          for (final protocol in ['all', 'vless', 'trojan'])
            for (final sort in ['speed', 'name', 'recently_added'])
              (query, protocol, 's1', sort),
      ];
      void select((String, String, String, String) item) {
        c.searchQuery.value = item.$1;
        c.filterProtocol.value = item.$2;
        c.filterSource.value = item.$3;
        c.sortBy.value = item.$4;
      }
      int expected = 0;
      for (final item in cases) {
        select(item);
        final old = legacyCombinedFilters(c, corpus);
        expect(c.getFilteredConfigs(), old);
        expected += old.length;
      }
      int measure(bool current) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (final item in cases) {
          select(item);
          rows += (current ? c.getFilteredConfigs() : legacyCombinedFilters(c, corpus)).length;
        }
        watch.stop();
        expect(rows, expected);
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
      stdout.writeln('COMBINED_FILTER_BENCHMARK ${jsonEncode({
        'profiles': 2000, 'cases': cases.length, 'repetitions': 7,
        'legacy': stats(before), 'current': stats(after),
      })}');
    } finally {
      c.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
