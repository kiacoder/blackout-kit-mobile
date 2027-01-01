import 'dart:math';

import 'package:blackout_kit_mobile/models/config.dart';
import 'package:blackout_kit_mobile/models/scan_batch_index.dart';
import 'package:blackout_kit_mobile/models/test_result.dart';
import 'package:flutter_test/flutter_test.dart';

Config profile(int i) => ConfigParser.parse(
    i.isEven
        ? 'vless://11111111-1111-1111-1111-111111111111@fixture$i.invalid:443?security=none&type=tcp#Fixture$i'
        : 'trojan://synthetic@fixture$i.invalid:443?security=tls#Fixture$i')!;

void legacySort(List<TestResult> working, List<Config> batch,
    Map<String, TestResult> cached, String preferred) {
  Config? lookup(String hash) {
    for (final config in batch) {
      if (config.getHash() == hash) return config;
    }
    return null;
  }

  int rank(TestResult result) => switch (result.status) {
        TestStatus.success => 0,
        TestStatus.notTested => 1,
        TestStatus.timeout || TestStatus.failed => 2,
        TestStatus.testing => 3,
      };
  working.sort((a, b) {
    final status = rank(a).compareTo(rank(b));
    if (status != 0) return status;
    final ca = lookup(a.configHash);
    final cb = lookup(b.configHash);
    final ap = preferred.isNotEmpty && preferred != 'auto' &&
        ca?.protocol.toLowerCase() == preferred;
    final bp = preferred.isNotEmpty && preferred != 'auto' &&
        cb?.protocol.toLowerCase() == preferred;
    if (ap != bp) return ap ? -1 : 1;
    final latency = (a.latencyMs ?? 1 << 30).compareTo(b.latencyMs ?? 1 << 30);
    if (latency != 0) return latency;
    return (cached[a.configHash]?.latencyMs ?? 1 << 30)
        .compareTo(cached[b.configHash]?.latencyMs ?? 1 << 30);
  });
}

void main() {
  test('batch lookup preserves first duplicate and unknown semantics', () {
    final first = profile(0);
    final duplicate = profile(0);
    final index = ScanBatchIndex([first, duplicate, profile(1)]);
    expect(identical(index[first.getHash()], first), isTrue);
    expect(index['missing'], isNull);
  });

  test('ordering exactly matches legacy for all statuses and preferences', () {
    final batch = List.generate(500, profile);
    final random = Random(42);
    final working = [
      for (var i = 0; i < batch.length; i++)
        TestResult(configHash: batch[i].getHash(),
          status: TestStatus.values[i % TestStatus.values.length],
          latencyMs: i % 4 == 0 ? null : i % 15),
      const TestResult(configHash: 'missing', status: TestStatus.success),
    ]..shuffle(random);
    final cached = {
      for (var i = 0; i < batch.length; i += 3)
        batch[i].getHash(): TestResult.success(configHash: batch[i].getHash(), latencyMs: i % 10),
    };
    final index = ScanBatchIndex(batch);
    for (final preferred in ['', 'auto', 'vless', 'trojan', 'missing']) {
      final expected = List.of(working);
      final actual = List.of(working);
      legacySort(expected, batch, cached, preferred);
      index.sortForAttempts(actual, cached, preferred);
      expect(actual, expected);
    }
  });
}
