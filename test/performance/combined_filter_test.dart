import 'dart:io';
import 'package:blackout_kit_mobile/controllers/config_controller.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/config_source.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:blackout_kit_mobile/services/config_service.dart';
import 'package:blackout_kit_mobile/services/github_service.dart';
import 'package:blackout_kit_mobile/services/secure_vault.dart';
import 'package:blackout_kit_mobile/services/tester_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

List<Config> legacyCombinedFilters(ConfigController c, Map<String, String> corpus) {
    var filtered = List<Config>.of(c.visibleConfigs);

    // Search across the display fields without repeated Hive reads. Resolve
    // source labels from the already-loaded source and attribution maps.
    final query = c.searchQuery.value.trim().toLowerCase();
    if (query.isNotEmpty) {
      final searchable = corpus;
      filtered = filtered.where((config) =>
          searchable[config.getHash()]!.contains(query)).toList();
    }

    // Filter by protocol
    if (c.filterProtocol.value != 'all') {
      filtered = filtered
          .where((row) => row.protocol == c.filterProtocol.value)
          .toList();
    }

    // Filter by source.
    //
    // The loaded snapshot already has all owners, including shared sources.
    // No Hive reads, parsing or hashing of stored documents on a filter change.
    final selectedSource = c.filterSource.value;
    if (selectedSource != 'all') {
      filtered = filtered.where((config) {
        final hash = config.getHash();
        return c.sourceIdsByHash[hash]?.contains(selectedSource) ??
            c.sourceIdByHash[hash] == selectedSource;
      }).toList();
    }

    // Sort
    filtered.sort((a, b) {
      switch (c.sortBy.value) {
        case 'speed':
          // Throughput is not measured (see TesterService), so "speed" ranks by
          // latency: lower is better. Untested configs sort last rather than
          // being treated as 0 ms, which would put them at the top.
          final aMs = c.testResults[a.getHash()]?.latencyMs;
          final bMs = c.testResults[b.getHash()]?.latencyMs;
          if (aMs == null && bMs == null) return 0;
          if (aMs == null) return 1;
          if (bMs == null) return -1;
          return aMs.compareTo(bMs);
        case 'name':
          return a.displayName.compareTo(b.displayName);
        case 'recently_added':
          // Newest first. savedAt is written with every stored record; configs
          // from before that field existed sort last instead of jittering.
          final aAt = c.savedAtByHash[a.getHash()];
          final bAt = c.savedAtByHash[b.getHash()];
          if (aAt == null && bAt == null) return 0;
          if (aAt == null) return 1;
          if (bAt == null) return -1;
          return bAt.compareTo(aAt);
        default:
          return 0;
      }
    });

    return filtered;
  }

Map<String, String> warmCorpus(ConfigController controller) {
  final names = {for (final s in controller.sources) s.id: s.name.toLowerCase()};
  return {
    for (final row in controller.visibleConfigs)
      row.getHash(): <String>[
        row.displayName, row.address, row.protocol,
        ...(controller.sourceIdsByHash[row.getHash()] ??
            (controller.sourceIdByHash[row.getHash()] == null
                ? const <String>{}
                : {controller.sourceIdByHash[row.getHash()]!}))
            .map((id) => names[id] ?? id),
      ].join(' ').toLowerCase(),
  };
}

Future<ConfigController> fixtureController(int count) async {
  final logger = Logger(level: Level.off);
  final service = ConfigService(keyStore: MemoryKeyStore(), logger: logger);
  await service.initialize();
  final c = ConfigController(configService: service,
      githubService: GitHubService(logger: logger),
      testerService: TesterService(logger: logger), logger: logger);
  await c.initialize();
  final rows = List.generate(count, (i) => ConfigParser.parse(
      i.isEven
          ? 'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i'
          : 'trojan://synthetic@fixture$i.invalid:443?security=tls#Fixture$i')!);
  c.allConfigs.value = rows;
  c.sources.value = const [
    ConfigSource(id: 's1', name: 'Alpha', owner: 'a', repo: 'one'),
    ConfigSource(id: 's2', name: 'Beta', owner: 'b', repo: 'two'),
    ConfigSource(id: 's3', name: 'Disabled', owner: 'c', repo: 'three', isEnabled: false),
  ];
  c.sourceIdsByHash.value = {
    for (var i = 0; i < count; i++)
      if (i % 5 != 0) rows[i].getHash(): {if (i % 2 == 0) 's1', if (i % 3 == 0) 's2', 's3'},
  };
  c.sourceIdByHash.value = {
    for (var i = 0; i < count; i += 5) rows[i].getHash(): 's1',
  };
  c.testResults.value = {
    for (var i = 0; i < count; i++)
      if (i % 4 != 0) rows[i].getHash(): TestResult.success(configHash: rows[i].getHash(), latencyMs: i % 23),
  };
  c.savedAtByHash.value = {
    for (var i = 0; i < count; i++)
      if (i % 4 != 0) rows[i].getHash(): DateTime.utc(2026, 1, 1, 0, i % 13),
  };
  return c;
}

void main() {
  test('combined predicates preserve exact legacy ordering for every filter mode', () async {
    final root = await Directory.systemTemp.createTemp('bk_combined_filter_test');
    Hive.init(root.path);
    final c = await fixtureController(250);
    try {
      final corpus = warmCorpus(c);
      for (final query in ['', 'fixture1', 'alpha', 'not found']) {
        for (final protocol in ['all', 'vless', 'trojan']) {
          for (final source in ['all', 's1', 's2', 's3']) {
            for (final sort in ['speed', 'name', 'recently_added', 'unknown']) {
              c.searchQuery.value = query;
              c.filterProtocol.value = protocol;
              c.filterSource.value = source;
              c.sortBy.value = sort;
              expect(c.getFilteredConfigs(), legacyCombinedFilters(c, corpus));
            }
          }
        }
      }
    } finally {
      c.onClose();
      await Hive.close();
      await root.delete(recursive: true);
    }
  });
}
