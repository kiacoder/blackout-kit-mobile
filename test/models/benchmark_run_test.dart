import 'package:blackout_kit_mobile/models/benchmark_run.dart';
import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:flutter_test/flutter_test.dart';

Config fixture(String host) => ConfigParser.parse(
    'vless://11111111-1111-1111-1111-111111111111@$host.invalid:443?security=none&type=tcp')!;

void main() {
  test('progress ignores foreign and duplicate events', () {
    final a = fixture('a');
    final b = fixture('b');
    final run = BenchmarkRun([a, b, a]);
    expect(run.total, 2);
    expect(run.started(a.getHash()), a);
    expect(run.started('foreign'), isNull);
    expect(run.complete('foreign'), isFalse);
    expect(run.complete(a.getHash()), isTrue);
    expect(run.complete(a.getHash()), isFalse);
    expect(run.started(a.getHash()), isNull);
    expect(run.completed, 1);
    expect(run.complete(b.getHash()), isTrue);
    expect(run.completed, 2);
  });

  test('completion counts only exact current result inventory', () {
    final a = fixture('a');
    final b = fixture('b');
    final run = BenchmarkRun([a, b]);
    final success = TestResult.success(configHash: a.getHash());
    final skipped = TestResult(configHash: b.getHash());
    expect(run.countResponding([success, skipped]), 1);
    expect(
        run.countResponding(
            [TestResult.failed(configHash: a.getHash()), skipped]),
        0);
    for (final invalid in [
      [success],
      [success, success],
      [success, TestResult.success(configHash: 'foreign')],
      [success, TestResult.testing(b.getHash())],
    ]) {
      expect(() => run.countResponding(invalid), throwsStateError);
    }
  });
}
