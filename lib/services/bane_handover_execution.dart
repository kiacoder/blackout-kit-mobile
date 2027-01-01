/// BANE's process-local execution ownership contract. It deliberately has no
/// platform side effects. A real adapter must enforce the granted byte cap
/// before every send, keep the TUN/kill switch intact, bind all upstream
/// sockets, and cancel/drain the exact worker before acknowledging cleanup.
library;

import 'dart:math' as math;

import 'bane_evidence_ledger.dart';
import 'bane_handover_policy.dart';

enum BaneExecutionState { ready, running, protectedHold, closed }

enum BaneExecutionResult {
  ignored,
  verifiedAlternative,
  verificationFailed,
  switched,
  protectedHold,
  restored,
}

/// Fresh facts supplied by the host, never by a remote VPN relay. The route
/// epoch is the current controller's lease (unchanged until commit); the
/// report separately supplies the actual new route identity. Metered allowance
/// is an absolute episode ceiling, not bytes remaining after our reservations.
class BaneExecutionSnapshot {
  final Object session;
  final Object routeEpoch;
  final BanePath active;
  final BanePath? alternative;
  final List<BaneHandoverSample> activeEvidence;
  final List<BaneHandoverSample> alternativeEvidence;
  final BaneHandoverSettings settings;
  final BaneBindingMode mode;
  final bool protectedContinuity;
  final BaneThermal thermal;
  final int meteredAllowanceBytes;

  const BaneExecutionSnapshot({
    required this.session,
    required this.routeEpoch,
    required this.active,
    required this.alternative,
    required this.activeEvidence,
    required this.alternativeEvidence,
    required this.settings,
    required this.mode,
    required this.protectedContinuity,
    required this.thermal,
    required this.meteredAllowanceBytes,
  });
}

/// Unforgeable, one-shot local grant. A worker must use only [target] and
/// finish within the deadline and byte limit; there is no direct-route grant.
class BaneExecutionTicket {
  final Object session;
  final Object routeEpoch;
  final Object original;
  final Object target;
  final BaneHandoverAction action;
  final BaneProbeKind traffic;
  final Duration startedAt;
  final Duration deadline;
  final int byteLimit;
  final bool metered;

  BaneExecutionTicket._({
    required this.session,
    required this.routeEpoch,
    required this.original,
    required this.target,
    required this.action,
    required this.traffic,
    required this.startedAt,
    required this.deadline,
    required this.byteLimit,
    required this.metered,
  });
}

/// Host attestation, NOT evidence inferred from a requested route or TCP ping.
/// [workerQuiesced] means no outstanding operation can establish a late socket.
/// [retainedPath] identifies the actual protected application route after a
/// verification-only operation; [actualEpoch] identifies that active route.
class BaneExecutionReport {
  final Object session;
  final Object observedPath;
  final Object retainedPath;
  final Object actualEpoch;
  final BaneProbeKind traffic;
  final BaneOutcome outcome;
  final Duration completedAt;
  final int transferredBytes;
  final bool bindingVerified;
  final bool continuityVerified;
  final bool workerQuiesced;

  const BaneExecutionReport({
    required this.session,
    required this.observedPath,
    required this.retainedPath,
    required this.actualEpoch,
    required this.traffic,
    required this.outcome,
    required this.completedAt,
    required this.transferredBytes,
    required this.bindingVerified,
    required this.continuityVerified,
    required this.workerQuiesced,
  });
}

/// A single VPN owner/episode. It cannot start a new episode, clear the hold,
/// or change its active identity merely because a policy proposed a switch.
/// Only a current, bound, protected traffic attestation can commit a route.
/// Cancellation/timeout requires explicit protected restoration acknowledgement.
class BaneHandoverExecution {
  static const operationTimeout = Duration(seconds: 30);
  static const reportFreshness = Duration(seconds: 5);

  final Object session;
  final Duration Function() _clock;
  Object _active;
  Object _routeEpoch;
  BaneExecutionState _state = BaneExecutionState.ready;
  BaneExecutionTicket? _pending;
  BaneExecutionTicket? _held;
  Duration? _heldAt;
  final Set<Object> _seenEpochs = Set<Object>.identity();
  BaneHandoverDecision? _lastDecision;
  int _chargedMeteredBytes = 0;
  int _verificationAttempts = 0;
  int _switchAttempts = 0;
  Duration? _lastVerificationAt;
  Duration? _lastSwitchAt;
  Duration _lastNow = Duration.zero;

  BaneHandoverExecution({
    required this.session,
    required Object active,
    required Object routeEpoch,
    required Duration Function() monotonicClock,
  })  : _active = active,
        _routeEpoch = routeEpoch,
        _clock = monotonicClock {
    _seenEpochs.add(routeEpoch);
  }

  BaneExecutionState get state => _state;
  Object get active => _active;
  Object get routeEpoch => _routeEpoch;
  int get chargedMeteredBytes => _chargedMeteredBytes;
  int get verificationAttempts => _verificationAttempts;
  int get switchAttempts => _switchAttempts;
  BaneHandoverDecision? get lastDecision => _lastDecision;

  Duration _now() {
    final now = _clock();
    if (now < _lastNow) {
      _hold();
      throw StateError('Handover requires a monotonic clock');
    }
    _lastNow = now;
    return now;
  }

  bool _matches(BaneExecutionSnapshot snapshot) =>
      identical(snapshot.session, session) &&
      identical(snapshot.routeEpoch, _routeEpoch) &&
      identical(snapshot.active.identity, _active);

  bool _metered(BanePath path) =>
      path.kind == BaneNetworkKind.cellular ||
      path.metering != BaneMetering.unmetered;

  bool _permitted(BanePath path, BaneExecutionSnapshot snapshot) {
    final settings = snapshot.settings;
    return settings.enabled &&
        path.trusted &&
        path.kind != BaneNetworkKind.unknown &&
        path.availability == BaneAvailability.available &&
        (path.kind != BaneNetworkKind.cellular || settings.allowCellular) &&
        (!_metered(path) || settings.allowMetered) &&
        snapshot.meteredAllowanceBytes >= _chargedMeteredBytes;
  }

  void _hold() {
    if (_state == BaneExecutionState.closed) return;
    _held ??= _pending;
    _heldAt ??= _lastNow;
    _pending = null;
    _state = BaneExecutionState.protectedHold;
  }

  /// Immediately before execution: decide again from fresh host facts,
  /// reserve the full byte budget pessimistically, and consume attempt count.
  /// No polling or authorization is performed by this object.
  BaneExecutionTicket? begin(
    BaneExecutionSnapshot snapshot, {
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) {
    final now = _now();
    _lastDecision = null;
    if (_state != BaneExecutionState.ready || !_matches(snapshot)) return null;
    if (snapshot.meteredAllowanceBytes < 0) {
      throw ArgumentError('Invalid metered allowance');
    }
    final decision = const BaneHandoverPolicy().decide(
      session: _routeEpoch,
      active: snapshot.active,
      alternative: snapshot.alternative,
      activeEvidence: snapshot.activeEvidence,
      alternativeEvidence: snapshot.alternativeEvidence,
      settings: snapshot.settings,
      budget: BaneHandoverBudget(
        remainingMeteredBytes:
            math.max(0, snapshot.meteredAllowanceBytes - _chargedMeteredBytes),
        verificationAttempts: _verificationAttempts,
        switchAttempts: _switchAttempts,
        lastVerificationAt: _lastVerificationAt,
        lastSwitchAttemptAt: _lastSwitchAt,
        thermal: snapshot.thermal,
      ),
      mode: snapshot.mode,
      protectedContinuity: snapshot.protectedContinuity,
      now: now,
      traffic: traffic,
    );
    _lastDecision = decision;
    if (decision.action == BaneHandoverAction.holdProtected) {
      // No operation began. A later fresh decision may proceed if conditions
      // improve; the real host must retain its existing protected route.
      return null;
    }
    final target = snapshot.alternative;
    if (target == null || !identical(decision.target, target.identity)) {
      return null;
    }
    final verifying = decision.action == BaneHandoverAction.verifyAlternative;
    if (!verifying &&
        decision.action != BaneHandoverAction.proposeReconnect &&
        decision.action != BaneHandoverAction.proposeMigration) {
      return null;
    }
    final metered = _metered(target);
    const cap = BaneHandoverPolicy.probeByteLimit;
    if (metered) _chargedMeteredBytes += cap;
    if (verifying) {
      _verificationAttempts++;
      _lastVerificationAt = now;
    } else {
      _switchAttempts++;
      _lastSwitchAt = now;
    }
    final ticket = BaneExecutionTicket._(
      session: session,
      routeEpoch: _routeEpoch,
      original: _active,
      target: target.identity,
      action: decision.action,
      traffic: traffic,
      startedAt: now,
      deadline: now + operationTimeout,
      byteLimit: cap,
      metered: metered,
    );
    _pending = ticket;
    _state = BaneExecutionState.running;
    return ticket;
  }

  bool _fresh(BaneExecutionTicket ticket, BaneExecutionReport report,
          Duration now) =>
      report.completedAt >= ticket.startedAt &&
      report.completedAt <= now &&
      now - report.completedAt <= reportFreshness &&
      now < ticket.deadline &&
      report.completedAt < ticket.deadline;

  bool _stillAllowed(
      BaneExecutionTicket ticket, BaneExecutionSnapshot snapshot) {
    final target = snapshot.alternative;
    return _matches(snapshot) &&
        target != null &&
        identical(target.identity, ticket.target) &&
        _metered(target) == ticket.metered &&
        _permitted(target, snapshot) &&
        snapshot.protectedContinuity &&
        snapshot.thermal == BaneThermal.normal &&
        snapshot.mode != BaneBindingMode.unsupported &&
        (ticket.action != BaneHandoverAction.proposeMigration ||
            snapshot.mode == BaneBindingMode.protectedMigration);
  }

  /// The adapter should call this on consent, membership, thermal or owner
  /// changes. A false result means cancel the exact worker, then acknowledge
  /// cleanup/restoration; no replacement operation can start in the meantime.
  bool revalidate(BaneExecutionTicket ticket, BaneExecutionSnapshot snapshot) {
    final now = _now();
    if (!identical(ticket, _pending)) return false;
    if (now >= ticket.deadline || !_stillAllowed(ticket, snapshot)) {
      _hold();
      return false;
    }
    return true;
  }

  BaneExecutionResult complete(
    BaneExecutionTicket ticket,
    BaneExecutionSnapshot snapshot,
    BaneExecutionReport report,
  ) {
    final now = _now();
    if (!identical(ticket, _pending)) return BaneExecutionResult.ignored;
    if (!_stillAllowed(ticket, snapshot) ||
        !_fresh(ticket, report, now) ||
        !identical(report.session, session) ||
        !identical(report.observedPath, ticket.target) ||
        report.traffic != ticket.traffic ||
        report.transferredBytes < 0 ||
        report.transferredBytes > ticket.byteLimit ||
        (report.outcome == BaneOutcome.success &&
            report.transferredBytes == 0) ||
        !report.bindingVerified ||
        !report.continuityVerified ||
        !report.workerQuiesced) {
      _hold();
      return BaneExecutionResult.protectedHold;
    }
    final verifying = ticket.action == BaneHandoverAction.verifyAlternative;
    if (verifying) {
      if (!identical(report.retainedPath, ticket.original) ||
          !identical(report.actualEpoch, ticket.routeEpoch)) {
        _hold();
        return BaneExecutionResult.protectedHold;
      }
    } else if (report.outcome != BaneOutcome.success ||
        !identical(report.retainedPath, ticket.target) ||
        _seenEpochs.contains(report.actualEpoch)) {
      _hold();
      return BaneExecutionResult.protectedHold;
    }
    // Refund only unused reserved bytes following a bounded, quiesced report.
    // Timeouts, malformed reports and cancelled workers retain full charge.
    if (ticket.metered) {
      _chargedMeteredBytes -= ticket.byteLimit - report.transferredBytes;
    }
    _pending = null;
    _state = BaneExecutionState.ready;
    if (verifying) {
      return report.outcome == BaneOutcome.success
          ? BaneExecutionResult.verifiedAlternative
          : BaneExecutionResult.verificationFailed;
    }
    _active = ticket.target;
    _routeEpoch = report.actualEpoch;
    _seenEpochs.add(_routeEpoch);
    return BaneExecutionResult.switched;
  }

  bool cancel(BaneExecutionTicket ticket) {
    _now();
    if (!identical(ticket, _pending)) return false;
    _hold();
    return true;
  }

  /// An independently bound and protected verification on the original path
  /// AFTER cleanup may restore ownership. This is an acknowledgement, never
  /// permission to reconnect unsafely. Keep the full reservation on failures.
  /// External restoration must itself be authorized and separately budgeted.
  BaneExecutionResult acknowledgeRestoration(
    BaneExecutionTicket ticket,
    BaneExecutionSnapshot current,
    BaneExecutionReport proof,
  ) {
    final now = _now();
    if (_state != BaneExecutionState.protectedHold ||
        !identical(ticket, _held)) {
      return BaneExecutionResult.ignored;
    }
    if (!_matches(current) ||
        !_permitted(current.active, current) ||
        !current.protectedContinuity ||
        !identical(proof.session, session) ||
        !identical(proof.observedPath, ticket.original) ||
        !identical(proof.retainedPath, ticket.original) ||
        proof.traffic != ticket.traffic ||
        proof.outcome != BaneOutcome.success ||
        proof.completedAt < _heldAt! ||
        proof.completedAt > now ||
        now - proof.completedAt > reportFreshness ||
        proof.transferredBytes <= 0 ||
        proof.transferredBytes > BaneHandoverPolicy.probeByteLimit ||
        _seenEpochs.contains(proof.actualEpoch) ||
        (_metered(current.active) &&
            _chargedMeteredBytes + proof.transferredBytes >
                current.meteredAllowanceBytes) ||
        !proof.bindingVerified ||
        !proof.continuityVerified ||
        !proof.workerQuiesced) {
      return BaneExecutionResult.protectedHold;
    }
    _active = ticket.original;
    _routeEpoch = proof.actualEpoch;
    _seenEpochs.add(_routeEpoch);
    if (_metered(current.active)) {
      _chargedMeteredBytes += proof.transferredBytes;
    }
    _held = null;
    _heldAt = null;
    _state = BaneExecutionState.ready;
    return BaneExecutionResult.restored;
  }

  /// Host must separately stop/drain the worker and retain or release TUN
  /// according to the actual service policy. No old result may ever commit.
  void close() {
    _pending = null;
    _held = null;
    _heldAt = null;
    _state = BaneExecutionState.closed;
  }
}
