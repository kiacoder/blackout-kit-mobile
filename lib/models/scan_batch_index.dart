import 'config.dart';
import 'test_result.dart';

/// Per-batch identity lookup. Preserve the first occurrence, as the
/// controller's previous firstWhere lookups did for duplicate identities.
class ScanBatchIndex {
  final Map<String, Config> _configs = {};

  ScanBatchIndex(Iterable<Config> batch) {
    for (final config in batch) {
      _configs.putIfAbsent(config.getHash(), () => config);
    }
  }

  Config? operator [](String hash) => _configs[hash];

  /// Retain the existing second-pass ordering, including status precedence,
  /// preference, measured latency and cached latency. No candidates removed.
  void sortForAttempts(List<TestResult> working,
      Map<String, TestResult> cachedResults, String preferred) {
    final preferProtocol = preferred.isNotEmpty && preferred != 'auto';
    final preferredHashes = <String>{
      if (preferProtocol)
        for (final entry in _configs.entries)
          if (entry.value.protocol.toLowerCase() == preferred) entry.key,
    };
    int probeRank(TestResult result) => switch (result.status) {
          TestStatus.success => 0,
          TestStatus.notTested => 1,
          TestStatus.timeout || TestStatus.failed => 2,
          TestStatus.testing => 3,
        };
    working.sort((a, b) {
      final statusOrder = probeRank(a).compareTo(probeRank(b));
      if (statusOrder != 0) return statusOrder;
      final aPreferred = preferredHashes.contains(a.configHash);
      final bPreferred = preferredHashes.contains(b.configHash);
      if (aPreferred != bPreferred) return aPreferred ? -1 : 1;
      final latencyOrder =
          (a.latencyMs ?? 1 << 30).compareTo(b.latencyMs ?? 1 << 30);
      if (latencyOrder != 0) return latencyOrder;
      return (cachedResults[a.configHash]?.latencyMs ?? 1 << 30)
          .compareTo(cachedResults[b.configHash]?.latencyMs ?? 1 << 30);
    });
  }
}
