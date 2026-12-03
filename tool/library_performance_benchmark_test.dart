// Opt-in host benchmark: flutter test --no-pub tool/library_performance_benchmark_test.dart
// Synthetic encrypted Hive library, no network traffic and no real profiles.
import 'dart:convert';
import 'dart:io';

import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/benchmark_run.dart';
import 'package:blackout_kit_mobile/models/config_source.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/github_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

Map<String, int> stats(List<int> values) {
  final sorted = values.toList()..sort();
  return {
    'min_us': sorted.first,
    'median_us': sorted[sorted.length ~/ 2],
    'max_us': sorted.last
  };
}

void main() {
  test('matched library filtering and persistence benchmark', () async {
    const count = 2000;
    const repetitions = 7;
    const filterCalls = 20;
    final root = await Directory.systemTemp.createTemp('bk_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    await service.initialize();
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService(),
        logger: Logger(level: Level.off));
    try {
      final profiles = List.generate(
          count,
          (i) => ConfigParser.parse(
              'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      expect(
          await service.saveConfigs(profiles.take(count ~/ 2).toList(),
              sourceId: 's1'),
          count ~/ 2);
      expect(
          await service.saveConfigs(profiles.skip(count ~/ 2).toList(),
              sourceId: 's2'),
          count ~/ 2);
      await controller.loadConfigs();
      controller.sources.value = const [
        ConfigSource(id: 's1', name: 'One', owner: 'fixture', repo: 'one'),
        ConfigSource(id: 's2', name: 'Two', owner: 'fixture', repo: 'two'),
      ];
      controller.sortBy.value = 'name';

      List<Config> legacyFilter(String source) {
        final visible = controller.visibleConfigs.toList();
        final hashes =
            service.getConfigsBySource(source).map((c) => c.getHash()).toSet();
        return visible.where((c) => hashes.contains(c.getHash())).toList()
          ..sort((a, b) => a.displayName.compareTo(b.displayName));
      }

      List<Config> currentFilter(String source) {
        controller.filterSource.value = source;
        return controller.getFilteredConfigs();
      }

      for (final source in ['s1', 's2']) {
        expect(currentFilter(source).map((c) => c.getHash()),
            legacyFilter(source).map((c) => c.getHash()));
      }

      int measureFilter(List<Config> Function(String) action) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (var i = 0; i < filterCalls; i++) {
          rows += action(i.isEven ? 's1' : 's2').length;
        }
        watch.stop();
        expect(rows, filterCalls * count ~/ 2);
        return watch.elapsedMicroseconds;
      }

      Future<int> measureWrite(bool batch, int latency) async {
        final rows = profiles
            .take(1000)
            .map((config) => TestResult.success(
                configHash: config.getHash(), latencyMs: latency))
            .toList();
        final watch = Stopwatch()..start();
        if (batch) {
          expect(await service.saveLibraryTestResults(rows), isTrue);
        } else {
          // The previous controller scheduled individual writes without
          // awaiting each one. Wait for the whole queue, not each request.
          await Future.wait(rows.map(service.saveTestResult));
        }
        watch.stop();
        final readback = service.loadTestResults();
        expect(readback.length, 1000);
        expect(readback.values.every((r) => r.latencyMs == latency), isTrue);
        return watch.elapsedMicroseconds;
      }

      // Warmup both paths and alternate ordering to reduce ordering bias.
      measureFilter(legacyFilter);
      measureFilter(currentFilter);
      await measureWrite(false, 10);
      await measureWrite(true, 11);
      final oldFilter = <int>[], newFilter = <int>[];
      final oldWrite = <int>[], newWrite = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          oldFilter.add(measureFilter(legacyFilter));
          newFilter.add(measureFilter(currentFilter));
          oldWrite.add(await measureWrite(false, 20 + i));
          newWrite.add(await measureWrite(true, 40 + i));
        } else {
          newFilter.add(measureFilter(currentFilter));
          oldFilter.add(measureFilter(legacyFilter));
          newWrite.add(await measureWrite(true, 40 + i));
          oldWrite.add(await measureWrite(false, 20 + i));
        }
      }
      // Match the old Home stats path, which reconstructed visibility and
      // walked the library repeatedly even when all inputs were unchanged.
      await controller.initialize();
      controller.sources.value = const [
        ConfigSource(id: 's1', name: 'One', owner: 'fixture', repo: 'one'),
        ConfigSource(id: 's2', name: 'Two', owner: 'fixture', repo: 'two'),
      ];
      Map<String, dynamic> legacyStats() {
        final enabled = controller.sources
            .where((s) => s.isEnabled)
            .map((s) => s.id)
            .toSet();
        final visible = controller.allConfigs.where((c) {
          final ids = controller.sourceIdsByHash[c.getHash()];
          return ids == null || ids.isEmpty || ids.any(enabled.contains);
        }).toList();
        return {
          'total': visible.length,
          'stored': controller.allConfigs.length,
          'tested': visible
              .where((c) => controller.testResults.containsKey(c.getHash()))
              .length,
          'working': visible
              .where((c) =>
                  controller.testResults[c.getHash()]?.isWorking ?? false)
              .length,
          'protocols': visible.map((c) => c.protocol).toSet().toList(),
          'sources': controller.sources.where((s) => s.isEnabled).length,
          'average_reliability': controller.testerService
              .getAverageReliability(controller.testResults.values.toList()),
        };
      }

      expect(controller.getStats(), legacyStats());
      const statsCalls = 200;
      int measureStats(Map<String, dynamic> Function() action) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (var i = 0; i < statsCalls; i++) {
          rows += action()['total'] as int;
        }
        watch.stop();
        expect(rows, statsCalls * count);
        return watch.elapsedMicroseconds;
      }

      measureStats(legacyStats);
      measureStats(controller.getStats);
      final oldStats = <int>[], newStats = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          oldStats.add(measureStats(legacyStats));
          newStats.add(measureStats(controller.getStats));
        } else {
          newStats.add(measureStats(controller.getStats));
          oldStats.add(measureStats(legacyStats));
        }
      }
      // No wall-clock threshold in CI: actual timings depend on host/JIT/disk.
      stdout.writeln('LIBRARY_BENCHMARK ${jsonEncode({
            'scope': 'host Flutter test, synthetic encrypted Hive, not Android',
            'profiles': count,
            'repetitions': repetitions,
            'filter_calls': filterCalls,
            'write_rows': 1000,
            'legacy_filter': stats(oldFilter),
            'current_filter': stats(newFilter),
            'legacy_write': stats(oldWrite),
            'current_write': stats(newWrite),
            'stats_calls': statsCalls,
            'legacy_stats': stats(oldStats),
            'cached_stats': stats(newStats),
          })}');
    } finally {
      await controller.flushTestResults();
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('matched single fastest selection benchmark', () async {
    const count = 2000;
    const repetitions = 7;
    const calls = 100;
    final root = await Directory.systemTemp.createTemp('bk_fastest_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    await service.initialize();
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService(),
        logger: Logger(level: Level.off));
    try {
      await controller.initialize();
      final profiles = List.generate(
          count,
          (i) => ConfigParser.parse(
              'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      controller.allConfigs.value = profiles;
      // Unique but shuffled latencies avoid tie-order differences.
      controller.testResults.value = {
        for (var i = 0; i < count; i++)
          profiles[i].getHash(): TestResult.success(
              configHash: profiles[i].getHash(),
              latencyMs: 1 + (i * 1979) % count),
      };
      List<Config> legacy() {
        final working = controller.visibleConfigs
            .where((c) => controller.testResults[c.getHash()]?.isWorking ?? false)
            .toList()
          ..sort((a, b) {
            final aMs = controller.testResults[a.getHash()]?.latencyMs ?? 1 << 30;
            final bMs = controller.testResults[b.getHash()]?.latencyMs ?? 1 << 30;
            return aMs.compareTo(bMs);
          });
        return working.take(1).toList();
      }

      List<Config> current() => controller.getTopConfigs(limit: 1);
      expect(legacy(), [profiles.first]);
      expect(current(), legacy());
      int measure(List<Config> Function() action) {
        final watch = Stopwatch()..start();
        Config? selected;
        for (var i = 0; i < calls; i++) {
          selected = action().single;
        }
        watch.stop();
        expect(selected, profiles.first);
        return watch.elapsedMicroseconds;
      }

      measure(legacy);
      measure(current);
      final before = <int>[], after = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          before.add(measure(legacy));
          after.add(measure(current));
        } else {
          after.add(measure(current));
          before.add(measure(legacy));
        }
      }
      stdout.writeln('FASTEST_BENCHMARK ${jsonEncode({
            'scope': 'host Flutter test, synthetic in-memory profiles',
            'profiles': count,
            'calls': calls,
            'repetitions': repetitions,
            'legacy_sort': stats(before),
            'single_pass': stats(after),
          })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));


  test('matched benchmark completion accounting', () {
    const count = 2000;
    const sampleSize = 150;
    const calls = 100;
    const repetitions = 7;
    final profiles = List.generate(
        count,
        (i) => ConfigParser.parse(
            'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp')!);
    final results = [
      for (var i = 0; i < count; i++)
        i.isEven
            ? TestResult.success(configHash: profiles[i].getHash(), latencyMs: i)
            : TestResult.failed(configHash: profiles[i].getHash()),
    ];
    final sample = profiles.take(sampleSize).toList();
    final returned = results.take(sampleSize).toList();
    final run = BenchmarkRun(sample);
    int legacy() => results
        .where((r) => sample.any((c) => c.getHash() == r.configHash))
        .where((r) => r.isWorking)
        .length;
    int current() => run.countResponding(returned);
    expect(legacy(), 75);
    expect(current(), legacy());
    int measure(int Function() action) {
      final watch = Stopwatch()..start();
      var sum = 0;
      for (var i = 0; i < calls; i++) {
        sum += action();
      }
      watch.stop();
      expect(sum, calls * 75);
      return watch.elapsedMicroseconds;
    }

    measure(legacy);
    measure(current);
    final before = <int>[], after = <int>[];
    for (var i = 0; i < repetitions; i++) {
      if (i.isEven) {
        before.add(measure(legacy));
        after.add(measure(current));
      } else {
        after.add(measure(current));
        before.add(measure(legacy));
      }
    }
    stdout.writeln('COMPLETION_BENCHMARK ${jsonEncode({
          'scope': 'host Flutter test, synthetic results',
          'profiles': count,
          'sample_size': sampleSize,
          'calls': calls,
          'repetitions': repetitions,
          'legacy_library_scan': stats(before),
          'current_inventory_validation': stats(after),
        })}');
  });


  test('matched unchanged benchmark ranking reads', () async {
    const count = 2000;
    const calls = 100;
    const repetitions = 7;
    final root = await Directory.systemTemp.createTemp('bk_ranking_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    await service.initialize();
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService(),
        logger: Logger(level: Level.off));
    try {
      await controller.initialize();
      final profiles = List.generate(
          count,
          (i) => ConfigParser.parse(
              'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp')!);
      controller.allConfigs.value = profiles;
      controller.testResults.value = {
        for (var i = 0; i < count; i++)
          profiles[i].getHash(): TestResult.success(
              configHash: profiles[i].getHash(),
              latencyMs: (i * 1979) % count),
      };
      List<Config> legacy() => List<Config>.of(controller.visibleConfigs)
        ..sort((a, b) {
          final aMs = controller.testResults[a.getHash()]?.latencyMs ?? 1 << 30;
          final bMs = controller.testResults[b.getHash()]?.latencyMs ?? 1 << 30;
          return aMs.compareTo(bMs);
        });
      final expected = legacy();
      expect(controller.getBenchmarkConfigs(), expected);
      int measure(List<Config> Function() action) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (var i = 0; i < calls; i++) {
          final ranked = action();
          rows += ranked.length;
          if (!identical(ranked.first, expected.first)) {
            throw StateError('Ranking changed');
          }
        }
        watch.stop();
        expect(rows, calls * count);
        return watch.elapsedMicroseconds;
      }

      measure(legacy);
      measure(controller.getBenchmarkConfigs);
      final before = <int>[], after = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          before.add(measure(legacy));
          after.add(measure(controller.getBenchmarkConfigs));
        } else {
          after.add(measure(controller.getBenchmarkConfigs));
          before.add(measure(legacy));
        }
      }
      stdout.writeln('RANKING_BENCHMARK ${jsonEncode({
            'scope': 'host Flutter test, unchanged synthetic ranking reads',
            'profiles': count,
            'calls': calls,
            'repetitions': repetitions,
            'legacy_sort': stats(before),
            'cached_ranking': stats(after),
          })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));


  test('matched repeated search queries on unchanged display corpus', () async {
    const count = 2000;
    const repetitions = 7;
    final root = await Directory.systemTemp.createTemp('bk_search_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    await service.initialize();
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService(),
        logger: Logger(level: Level.off));
    try {
      await controller.initialize();
      final profiles = List.generate(count, (i) => ConfigParser.parse(
          'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      controller.allConfigs.value = profiles;
      controller.sources.value = const [
        ConfigSource(id: 's1', name: 'Alpha Feed', owner: 'fixture', repo: 'one'),
        ConfigSource(id: 's2', name: 'Beta Feed', owner: 'fixture', repo: 'two'),
      ];
      controller.sourceIdsByHash.value = {
        for (var i = 0; i < count; i++)
          profiles[i].getHash(): {if (i.isEven) 's1', 's2'},
      };
      controller.sortBy.value = 'name';
      final queries = [
        for (var i = 0; i < 10; i++) ...['fixture$i', '$i.invalid vless'],
        'alpha feed', 'beta feed', 'not found',
      ];
      List<Config> legacy(String query) {
        final sourceNames = {
          for (final source in controller.sources)
            source.id: source.name.toLowerCase(),
        };
        final filtered = controller.visibleConfigs.where((config) {
          final hash = config.getHash();
          final owners = controller.sourceIdsByHash[hash] ??
              (controller.sourceIdByHash[hash] == null
                  ? const <String>{}
                  : {controller.sourceIdByHash[hash]!});
          return <String>[
            config.displayName, config.address, config.protocol,
            ...owners.map((id) => sourceNames[id] ?? id),
          ].join(' ').toLowerCase().contains(query);
        }).toList()
          ..sort((a,b) => a.displayName.compareTo(b.displayName));
        return filtered;
      }
      List<Config> current(String query) {
        controller.searchQuery.value = query;
        return controller.getFilteredConfigs();
      }
      final expected = <List<Config>>[for (final q in queries) legacy(q)];
      for (var i = 0; i < queries.length; i++) {
        expect(current(queries[i]), expected[i]);
      }
      final expectedCount = expected.fold<int>(0, (n, rows) => n + rows.length);
      int measure(List<Config> Function(String) action) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (final q in queries) {
          rows += action(q).length;
        }
        watch.stop();
        expect(rows, expectedCount);
        return watch.elapsedMicroseconds;
      }
      measure(legacy);
      measure(current);
      final before = <int>[], after = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          before.add(measure(legacy));
          after.add(measure(current));
        } else {
          after.add(measure(current));
          before.add(measure(legacy));
        }
      }
      stdout.writeln('SEARCH_CORPUS_BENCHMARK ${jsonEncode({
        'scope': 'host, warm unchanged display corpus, synthetic profiles',
        'profiles': count,
        'distinct_queries': queries.length,
        'repetitions': repetitions,
        'legacy_rebuild_text': stats(before),
        'cached_display_text': stats(after),
      })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));


  test('matched metadata refresh cache preservation', () async {
    const count = 2000, calls = 30, repetitions = 7;
    final root = await Directory.systemTemp.createTemp('bk_metadata_benchmark');
    Hive.init(root.path);
    final service = ConfigService(
        keyStore: MemoryKeyStore(), logger: Logger(level: Level.off));
    await service.initialize();
    final controller = ConfigController(
        configService: service,
        githubService: GitHubService(),
        testerService: TesterService(),
        logger: Logger(level: Level.off));
    try {
      await controller.initialize();
      final profiles = List.generate(count, (i) => ConfigParser.parse(
          'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i')!);
      controller.allConfigs.value = profiles;
      controller.sources.value = [
        const ConfigSource(id: 's1', name: 'Alpha Feed', owner: 'fixture', repo: 'one'),
      ];
      controller.sourceIdsByHash.value = {
        for (final profile in profiles) profile.getHash(): {'s1'},
      };
      controller.searchQuery.value = 'alpha feed';
      controller.sortBy.value = 'name';
      final baseline = controller.getFilteredConfigs();
      final replacement = List.of(profiles);
      final updates = List.generate(calls, (i) =>
          controller.sources.single.copyWith(configCount: i, lastFetched: DateTime.utc(2026, 1, 1, 0, i)));
      int measure(bool forceInvalidation) {
        final watch = Stopwatch()..start();
        var rows = 0;
        for (final update in updates) {
          controller.sources[0] = update;
          // Emulate old unconditional invalidation with the same profile
          // instances and ownership, forcing all dependent caches to rebuild.
          if (forceInvalidation) controller.allConfigs.value = List.of(replacement);
          rows += controller.getFilteredConfigs().length;
          rows += controller.getBenchmarkConfigs().length;
        }
        watch.stop();
        expect(rows, calls * count * 2);
        expect(controller.getFilteredConfigs(), baseline);
        return watch.elapsedMicroseconds;
      }
      measure(true);
      measure(false);
      final before = <int>[], after = <int>[];
      for (var i = 0; i < repetitions; i++) {
        if (i.isEven) {
          before.add(measure(true));
          after.add(measure(false));
        } else {
          after.add(measure(false));
          before.add(measure(true));
        }
      }
      stdout.writeln('SOURCE_METADATA_BENCHMARK ${jsonEncode({
        'scope': 'host, simulated unconditional invalidation vs projected metadata invalidation',
        'profiles': count, 'updates': calls, 'repetitions': repetitions,
        'forced_rebuild': stats(before), 'preserved_caches': stats(after),
      })}');
    } finally {
      controller.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

}
