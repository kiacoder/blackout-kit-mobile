/// Offline BANE evidence ledger. No network access, timers, persistence or
/// connection side effects. A future platform adapter must supply verified
/// network identities and prove that probes used the intended upstream.
library;

import 'dart:collection';

enum BaneNetworkKind { unknown, wifi, cellular, ethernet }

enum BaneProbeKind {
  dns,
  tcp,
  udp,
  authenticatedTls,
  engineReady,
  tunneledHttps,
  tunneledUdp,
}

enum BaneOutcome { unknown, success, failure }

/// A ticket belongs to one ledger and one active network generation.
/// Construction is private; completion consumes the ticket exactly once.
class BaneProbeTicket {
  final String _candidate;
  final BaneProbeKind _kind;
  final Duration _started;

  BaneProbeTicket._(this._candidate, this._kind, this._started);
}

class BaneEvidence {
  final int successes;
  final int failures;
  final int? medianLatencyMs;

  const BaneEvidence._(this.successes, this.failures, this.medianLatencyMs);

  int get attempts => successes + failures;

  /// Summary of historical evidence, not current connection state.
  BaneOutcome get outcome => successes > 0
      ? BaneOutcome.success
      : failures > 0
          ? BaneOutcome.failure
          : BaneOutcome.unknown;
}

class _Sample {
  final Duration completed;
  final bool ok;
  final int? latencyMs;

  const _Sample(this.completed, this.ok, this.latencyMs);
}

class _NetworkHistory {
  final BaneNetworkKind kind;
  final candidates = <String, Map<BaneProbeKind, List<_Sample>>>{};

  _NetworkHistory(this.kind);
}

/// Bounded, process-local observations, isolated by opaque identity tokens.
/// A platform adapter may reuse an identity only for the same known upstream;
/// coarse transport kind is NOT an identity (two Wi-Fi networks differ).
/// Null/unknown identities never retain history across activations.
class BaneEvidenceLedger {
  static const maxNetworks = 4;
  static const maxCandidatesPerNetwork = 128;
  static const maxSamplesPerStage = 8;
  static const maxPending = 8;
  static const maxCandidateIdLength = 128;
  static const evidenceLifetime = Duration(hours: 12);
  static const probeLifetime = Duration(seconds: 30);

  final Duration Function() _clock;
  final _histories = LinkedHashMap<Object, _NetworkHistory>.identity();
  final _pending = <BaneProbeTicket>{};
  _NetworkHistory? _active;
  Duration _lastTime = Duration.zero;

  BaneEvidenceLedger({Duration Function()? monotonicClock})
      : _clock = monotonicClock ?? _defaultClock();

  static Duration Function() _defaultClock() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsed;
  }

  Duration _now() {
    final value = _clock();
    if (value < _lastTime) {
      throw StateError('BANE requires a monotonic clock');
    }
    _lastTime = value;
    return value;
  }

  /// Called for each actual network activation/change, even when returning to
  /// a previously known network. Never accept a delayed result after a switch.
  /// Unknown identities deliberately get a fresh ephemeral bucket.
  void activate(BaneNetworkKind kind, {Object? identity}) {
    _pending.clear();
    if (identity == null || kind == BaneNetworkKind.unknown) {
      _active = _NetworkHistory(kind);
      return;
    }
    final previous = _histories.remove(identity);
    final history = previous?.kind == kind ? previous! : _NetworkHistory(kind);
    _histories[identity] = history;
    while (_histories.length > maxNetworks) {
      _histories.remove(_histories.keys.first);
    }
    _active = history;
  }

  void deactivate() {
    _pending.clear();
    _active = null;
  }

  void clear() {
    deactivate();
    _histories.clear();
  }

  void _expirePending(Duration now) {
    _pending.removeWhere((t) => now - t._started >= probeLifetime);
  }

  bool _validId(String candidate) =>
      candidate.isNotEmpty && candidate.length <= maxCandidateIdLength;

  /// The caller must use a local config ID, never a URI or credential.
  /// A null ticket means no active context, invalid ID or exhausted budget.
  BaneProbeTicket? begin(String candidate, BaneProbeKind kind) {
    final now = _now();
    _expirePending(now);
    if (_active == null ||
        !_validId(candidate) ||
        _pending.length >= maxPending) {
      return null;
    }
    final ticket = BaneProbeTicket._(candidate, kind, now);
    _pending.add(ticket);
    return ticket;
  }

  /// Unknown means unsupported/cancelled/not performed and creates no sample.
  /// A failed stage has no success latency. No stage implies another stage.
  /// A caller must independently verify the actual routing and target outcome.
  bool complete(BaneProbeTicket ticket, BaneOutcome outcome, {int? latencyMs}) {
    final now = _now();
    _expirePending(now);
    if (!_pending.remove(ticket) || _active == null) return false;
    if (latencyMs != null &&
        (outcome != BaneOutcome.success ||
            latencyMs < 0 ||
            latencyMs > (now - ticket._started).inMilliseconds)) {
      return false;
    }
    if (outcome == BaneOutcome.unknown) return true;
    final candidates = _active!.candidates;
    final stages = candidates.remove(ticket._candidate) ??
        <BaneProbeKind, List<_Sample>>{};
    candidates[ticket._candidate] = stages;
    while (candidates.length > maxCandidatesPerNetwork) {
      candidates.remove(candidates.keys.first);
    }
    final samples = stages.putIfAbsent(ticket._kind, () => []);
    samples.removeWhere((s) => now - s.completed >= evidenceLifetime);
    samples.add(_Sample(now, outcome == BaneOutcome.success, latencyMs));
    if (samples.length > maxSamplesPerStage) samples.removeAt(0);
    return true;
  }

  BaneEvidence evidence(String candidate, BaneProbeKind kind) =>
      _evidence(candidate, kind, _now());

  BaneEvidence _evidence(String candidate, BaneProbeKind kind, Duration now) {
    final samples = _active?.candidates[candidate]?[kind];
    if (samples == null) return const BaneEvidence._(0, 0, null);
    var successes = 0;
    var failures = 0;
    final latencies = <int>[];
    for (final sample in samples) {
      if (now - sample.completed >= evidenceLifetime) continue;
      if (sample.ok) {
        successes++;
        if (sample.latencyMs != null) latencies.add(sample.latencyMs!);
      } else {
        failures++;
      }
    }
    latencies.sort();
    final n = latencies.length;
    final median =
        n == 0 ? null : (latencies[(n - 1) ~/ 2] + latencies[n ~/ 2]) ~/ 2;
    return BaneEvidence._(successes, failures, median);
  }

  /// Rank only a caller-provided, engine-admitted shortlist. This is a
  /// recommendation, not a connect action or capability admission.
  /// Verified tunnel success first, unknown next, known failures last;
  /// reliability first, then evidence count, median measured latency, ID.
  /// TCP/DNS/TLS/engine readiness cannot substitute for tunneled traffic.
  List<String> rank(
    Iterable<String> eligible, {
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) {
    if (traffic != BaneProbeKind.tunneledHttps &&
        traffic != BaneProbeKind.tunneledUdp) {
      throw ArgumentError('Ranking requires a tunneled traffic stage');
    }
    final now = _now();
    // Bound ranking work without silently truncating an admitted shortlist.
    final scored = <String, BaneEvidence>{};
    var seen = 0;
    for (final candidate in eligible) {
      if (++seen > maxCandidatesPerNetwork || !_validId(candidate)) {
        throw ArgumentError('Invalid or oversized candidate shortlist');
      }
      scored[candidate] = _evidence(candidate, traffic, now);
    }
    int tier(BaneEvidence e) => e.successes > 0
        ? 0
        : e.failures == 0
            ? 1
            : 2;
    final keys = scored.keys.toList();
    keys.sort((a, b) {
      final x = scored[a]!;
      final y = scored[b]!;
      var comparison = tier(x).compareTo(tier(y));
      if (comparison != 0) return comparison;
      comparison =
          (y.successes * x.attempts).compareTo(x.successes * y.attempts);
      if (comparison != 0) return comparison;
      if (x.successes > 0) {
        comparison = y.successes.compareTo(x.successes);
        if (comparison != 0) return comparison;
        comparison = (x.medianLatencyMs ?? 1 << 30)
            .compareTo(y.medianLatencyMs ?? 1 << 30);
        if (comparison != 0) return comparison;
      }
      return a.compareTo(b);
    });
    return List.unmodifiable(keys);
  }
}
