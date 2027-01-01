import 'package:blackout_kit_mobile/services/bane_evidence_ledger.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Duration now;
  late BaneEvidenceLedger ledger;
  final wifi = Object();
  final mobile = Object();
  const https = BaneProbeKind.tunneledHttps;
  const udp = BaneProbeKind.tunneledUdp;

  setUp(() {
    now = Duration.zero;
    ledger = BaneEvidenceLedger(monotonicClock: () => now);
    ledger.activate(BaneNetworkKind.wifi, identity: wifi);
  });

  void advance(Duration duration) => now += duration;

  void record(String id, BaneProbeKind stage, BaneOutcome outcome,
      {int? latency}) {
    final ticket = ledger.begin(id, stage)!;
    advance(Duration(milliseconds: latency ?? 10));
    expect(ledger.complete(ticket, outcome, latencyMs: latency), isTrue);
  }

  test('transport kinds and distinct upstream identities stay separate', () {
    record('a', https, BaneOutcome.success, latency: 30);
    ledger.activate(BaneNetworkKind.cellular, identity: mobile);
    expect(ledger.evidence('a', https).outcome, BaneOutcome.unknown);
    record('a', https, BaneOutcome.failure);
    ledger.activate(BaneNetworkKind.wifi, identity: Object());
    expect(ledger.evidence('a', https).attempts, 0);
    ledger.activate(BaneNetworkKind.wifi, identity: wifi);
    expect(ledger.evidence('a', https).successes, 1);
    ledger.activate(BaneNetworkKind.cellular, identity: mobile);
    expect(ledger.evidence('a', https).failures, 1);
  });

  test('same coarse transport or unknown does not identify a network', () {
    ledger.activate(BaneNetworkKind.wifi);
    record('a', https, BaneOutcome.success);
    ledger.activate(BaneNetworkKind.wifi);
    expect(ledger.evidence('a', https).attempts, 0);
    ledger.activate(BaneNetworkKind.unknown, identity: wifi);
    record('a', https, BaneOutcome.failure);
    ledger.activate(BaneNetworkKind.unknown, identity: wifi);
    expect(ledger.evidence('a', https).attempts, 0);
  });

  test('switch away and back rejects every outstanding old ticket', () {
    final stale = ledger.begin('a', https)!;
    ledger.activate(BaneNetworkKind.cellular, identity: mobile);
    ledger.activate(BaneNetworkKind.wifi, identity: wifi);
    final current = ledger.begin('a', https)!;
    expect(ledger.complete(stale, BaneOutcome.success), isFalse);
    expect(ledger.complete(current, BaneOutcome.failure), isTrue);
    expect(ledger.complete(current, BaneOutcome.success), isFalse);
    expect(ledger.evidence('a', https).failures, 1);
  });

  test('tickets are ledger local, one-shot and cancelled by deactivate', () {
    final other = BaneEvidenceLedger(monotonicClock: () => now);
    other.activate(BaneNetworkKind.wifi, identity: wifi);
    final ticket = ledger.begin('a', https)!;
    expect(other.complete(ticket, BaneOutcome.success), isFalse);
    ledger.deactivate();
    expect(ledger.begin('a', https), isNull);
    expect(ledger.complete(ticket, BaneOutcome.success), isFalse);
    expect(ledger.evidence('a', https).attempts, 0);
  });

  test('independent stages never imply a working tunnel', () {
    for (final stage in BaneProbeKind.values
        .where((stage) => stage != https && stage != udp)) {
      record('a', stage, BaneOutcome.success, latency: 10);
      expect(ledger.evidence('a', https).attempts, 0);
      expect(ledger.evidence('a', udp).attempts, 0);
    }
    record('a', https, BaneOutcome.success);
    expect(ledger.evidence('a', udp).outcome, BaneOutcome.unknown);
    record('a', udp, BaneOutcome.failure);
    expect(ledger.evidence('a', https).outcome, BaneOutcome.success);
    expect(ledger.evidence('a', udp).outcome, BaneOutcome.failure);
  });

  test('unsupported or cancelled is unknown, not failure', () {
    record('a', https, BaneOutcome.unknown);
    expect(ledger.evidence('a', https).attempts, 0);
    record('a', https, BaneOutcome.success);
    record('a', https, BaneOutcome.unknown);
    expect(ledger.evidence('a', https).attempts, 1);
    expect(ledger.evidence('a', https).medianLatencyMs, isNull);
  });

  test('timeouts, invalid latencies and duplicate completions are rejected',
      () {
    final expired = ledger.begin('a', https)!;
    advance(BaneEvidenceLedger.probeLifetime);
    expect(ledger.complete(expired, BaneOutcome.success), isFalse);
    for (final bad in [-1, 1]) {
      final ticket = ledger.begin('a', https)!;
      expect(ledger.complete(ticket, BaneOutcome.success, latencyMs: bad),
          isFalse);
      expect(ledger.complete(ticket, BaneOutcome.success), isFalse);
    }
    final failed = ledger.begin('a', https)!;
    expect(ledger.complete(failed, BaneOutcome.failure, latencyMs: 0), isFalse);
    expect(ledger.evidence('a', https).attempts, 0);
  });

  test('probe slots are bounded and released after expiry or completion', () {
    final tickets = List.generate(
        BaneEvidenceLedger.maxPending, (i) => ledger.begin('a', https)!);
    expect(ledger.begin('b', https), isNull);
    expect(ledger.complete(tickets.first, BaneOutcome.unknown), isTrue);
    expect(ledger.begin('b', https), isNotNull);
    advance(BaneEvidenceLedger.probeLifetime);
    expect(ledger.begin('c', https), isNotNull);
    expect(ledger.complete(tickets.last, BaneOutcome.success), isFalse);
    expect(ledger.begin('', https), isNull);
    expect(ledger.begin('x' * 129, https), isNull);
  });

  test('bounded samples and precise monotonic evidence expiration', () {
    for (var i = 0; i < 12; i++) {
      record('a', https, BaneOutcome.success, latency: 10 + i);
    }
    expect(ledger.evidence('a', https).attempts, 8);
    expect(ledger.evidence('a', https).medianLatencyMs, 17);
    advance(BaneEvidenceLedger.evidenceLifetime);
    expect(ledger.evidence('a', https).attempts, 0);
    record('a', https, BaneOutcome.failure);
    expect(ledger.evidence('a', https).failures, 1);
  });

  test('bounded candidate and network histories evict least recent writes', () {
    for (var i = 0; i <= BaneEvidenceLedger.maxCandidatesPerNetwork; i++) {
      record('c$i', https, BaneOutcome.success);
    }
    expect(ledger.evidence('c0', https).attempts, 0);
    expect(ledger.evidence('c128', https).attempts, 1);
    for (var i = 0; i < BaneEvidenceLedger.maxNetworks; i++) {
      ledger.activate(BaneNetworkKind.wifi, identity: Object());
      record('a', https, BaneOutcome.success);
    }
    ledger.activate(BaneNetworkKind.wifi, identity: wifi);
    expect(ledger.evidence('c128', https).attempts, 0);
  });

  test('identity reused with a changed transport cannot inherit evidence', () {
    record('a', https, BaneOutcome.success);
    ledger.activate(BaneNetworkKind.cellular, identity: wifi);
    expect(ledger.evidence('a', https).attempts, 0);
  });

  test('ranking uses verified reliability before lower latency', () {
    record('fast', https, BaneOutcome.success, latency: 5);
    record('fast', https, BaneOutcome.failure);
    record('reliable', https, BaneOutcome.success, latency: 80);
    record('reliable', https, BaneOutcome.success, latency: 60);
    record('slow', https, BaneOutcome.success, latency: 100);
    record('slow', https, BaneOutcome.success, latency: 100);
    record('tcp-only', BaneProbeKind.tcp, BaneOutcome.success, latency: 1);
    record('dead', https, BaneOutcome.failure);
    expect(
      ledger.rank(['dead', 'tcp-only', 'slow', 'fast', 'reliable']),
      ['reliable', 'slow', 'fast', 'tcp-only', 'dead'],
    );
    expect(
        ledger.rank(['dead', 'tcp-only'], traffic: udp), ['dead', 'tcp-only']);
    record('dead', udp, BaneOutcome.success);
    expect(
        ledger.rank(['tcp-only', 'dead'], traffic: udp), ['dead', 'tcp-only']);
  });

  test('ranking does not add excluded configs or accept nontraffic stages', () {
    record('excluded', https, BaneOutcome.success);
    expect(ledger.rank(['b', 'a', 'b']), ['a', 'b']);
    expect(() => ledger.rank(['a'], traffic: BaneProbeKind.tcp),
        throwsArgumentError);
    expect(() => ledger.rank(List.filled(129, 'a')), throwsArgumentError);
    expect(() => ledger.rank(['']), throwsArgumentError);
  });

  test('clear drops all histories and refuses outstanding work', () {
    record('a', https, BaneOutcome.success);
    final pending = ledger.begin('b', https)!;
    ledger.clear();
    ledger.activate(BaneNetworkKind.wifi, identity: wifi);
    expect(ledger.evidence('a', https).attempts, 0);
    expect(ledger.complete(pending, BaneOutcome.success), isFalse);
  });

  test('clock rollback is not silently treated as fresh evidence', () {
    record('a', https, BaneOutcome.success);
    now = Duration.zero;
    expect(() => ledger.evidence('a', https), throwsStateError);
  });
}
