import 'config.dart';
import 'test_result.dart';

/// Tracks only the bounded sample for a single endpoint benchmark.
class BenchmarkRun {
  final Map<String, Config> _sample;
  final Set<String> _completed = {};

  BenchmarkRun(Iterable<Config> configs)
      : _sample = {for (final config in configs) config.getHash(): config};

  List<Config> get configs => List.unmodifiable(_sample.values);
  int get total => _sample.length;
  int get completed => _completed.length;

  Config? started(String hash) =>
      _completed.contains(hash) ? null : _sample[hash];

  bool complete(String hash) =>
      _sample.containsKey(hash) && _completed.add(hash);

  /// Reject missing, duplicate, foreign or nonterminal results. Count only
  /// results from this invocation, never older cached library measurements.
  int countResponding(List<TestResult> results) {
    final seen = <String>{};
    var working = 0;
    for (final result in results) {
      if (!_sample.containsKey(result.configHash) ||
          !seen.add(result.configHash) ||
          result.status == TestStatus.testing) {
        throw StateError('Invalid benchmark result inventory');
      }
      if (result.isWorking) working++;
    }
    if (seen.length != total) {
      throw StateError('Incomplete benchmark result inventory');
    }
    return working;
  }
}
