/// Pure policy for BANE Smart Handover. This module does not grant permissions,
/// bind a socket, request a radio, create a probe or connect a VPN. A platform
/// coordinator must supply attested facts and enforce budgets, route protection,
/// attempt ownership, cancellation and rollback at the execution boundary.
library;

import 'bane_evidence_ledger.dart';

enum BaneAvailability { unknown, available, lost }

enum BaneMetering { unmetered, metered, unknown }

enum BaneThermal { normal, constrained, unknown }

enum BaneBindingMode { unsupported, protectedReconnect, protectedMigration }

enum BaneHandoverAction {
  stay,
  holdProtected,
  verifyAlternative,
  proposeReconnect,
  proposeMigration,
}

enum BaneHandoverReason {
  disabled,
  activeHealthyOrUnknown,
  noEligibleAlternative,
  missingProtection,
  budgetOrThermal,
  cooldownOrBusy,
  verificationRequired,
  verifiedFailover,
  verifiedWifiReturn,
}

/// Identity is a process-local opaque token, not SSID, address or subscriber ID.
/// Trust refers to the user's explicit network selection, not an OS flag.
class BanePath {
  final Object identity;
  final BaneNetworkKind kind;
  final BaneAvailability availability;
  final BaneMetering metering;
  final bool trusted;

  const BanePath({
    required this.identity,
    required this.kind,
    required this.availability,
    required this.metering,
    required this.trusted,
  });
}

/// An independently completed real tunneled traffic observation. The adapter
/// MUST prove that protected upstream sockets were bound to the path and that
/// the observation belongs to this exact active session/observation generation.
/// OS connectivity, a TCP SYN or the name of the chosen network is not proof.
class BaneHandoverSample {
  final Object session;
  final Object path;
  final Duration completedAt;
  final BaneOutcome outcome;
  final bool protectedBindingVerified;
  final BaneProbeKind traffic;

  const BaneHandoverSample({
    required this.session,
    required this.path,
    required this.completedAt,
    required this.outcome,
    required this.protectedBindingVerified,
    required this.traffic,
  });
}

class BaneHandoverSettings {
  final bool enabled;
  final bool allowCellular;
  final bool allowMetered;
  final bool preferWifi;

  const BaneHandoverSettings({
    this.enabled = false,
    this.allowCellular = false,
    this.allowMetered = false,
    this.preferWifi = true,
  });
}

/// Facts maintained by the future coordinator, not reset by polling the
/// decision function. Unknown metered byte allowance is represented by zero.
/// Verification attempts count per recovery episode, including failed attempts.
class BaneHandoverBudget {
  final int remainingMeteredBytes;
  final int verificationAttempts;
  final int switchAttempts;
  final Duration? lastVerificationAt;
  final Duration? lastSwitchAttemptAt;
  final bool busy;
  final BaneThermal thermal;

  const BaneHandoverBudget({
    this.remainingMeteredBytes = 0,
    this.verificationAttempts = 0,
    this.switchAttempts = 0,
    this.lastVerificationAt,
    this.lastSwitchAttemptAt,
    this.busy = false,
    this.thermal = BaneThermal.unknown,
  });
}

class BaneHandoverDecision {
  final BaneHandoverAction action;
  final BaneHandoverReason reason;
  final Object? target;
  final int verificationByteLimit;

  const BaneHandoverDecision._(
    this.action,
    this.reason, {
    this.target,
    this.verificationByteLimit = 0,
  });
}

enum _Health { unknown, healthy, degraded }

class _Assessment {
  final _Health health;
  final Duration stableFor;
  const _Assessment(this.health, this.stableFor);
}

class BaneHandoverPolicy {
  static const maxEvidencePerPath = 4;
  static const evidenceLifetime = Duration(seconds: 25);
  static const minimumSampleSpacing = Duration(seconds: 2);
  static const wifiReturnStability = Duration(seconds: 15);
  static const verificationInterval = Duration(seconds: 5);
  static const switchCooldown = Duration(seconds: 30);
  static const maxVerificationAttempts = 4;
  static const maxSwitchAttempts = 2;
  static const probeByteLimit = 64 * 1024;

  const BaneHandoverPolicy();

  /// Only recent consecutive observations of the required traffic class count.
  /// A duplicate, future, foreign or out-of-order sample invalidates the
  /// supplied assessment rather than accidentally proving health. Repeated
  /// observations at the same timestamp cannot satisfy hysteresis.
  _Assessment _assess(
    Object session,
    BanePath path,
    List<BaneHandoverSample> evidence,
    BaneProbeKind traffic,
    Duration now,
  ) {
    const unknown = _Assessment(_Health.unknown, Duration.zero);
    if (evidence.isEmpty || evidence.length > maxEvidencePerPath) {
      return unknown;
    }
    Duration? previous;
    _Health streakHealth = _Health.unknown;
    Duration? streakStart;
    Duration? lastAccepted;
    var samples = 0;
    for (final item in evidence) {
      if (!identical(item.session, session) ||
          !identical(item.path, path.identity) ||
          item.traffic != traffic ||
          item.completedAt < Duration.zero ||
          item.completedAt > now ||
          (previous != null && item.completedAt <= previous)) {
        return unknown;
      }
      previous = item.completedAt;
      if (now - item.completedAt >= evidenceLifetime) continue;
      final health = !item.protectedBindingVerified
          ? _Health.unknown
          : switch (item.outcome) {
              BaneOutcome.success => _Health.healthy,
              BaneOutcome.failure => _Health.degraded,
              BaneOutcome.unknown => _Health.unknown,
            };
      if (health == _Health.unknown || health != streakHealth) {
        streakHealth = health;
        streakStart = item.completedAt;
        lastAccepted = item.completedAt;
        samples = 1;
      } else if (item.completedAt - lastAccepted! >= minimumSampleSpacing) {
        samples++;
        lastAccepted = item.completedAt;
      }
    }
    if (streakHealth == _Health.unknown || samples < 2) return unknown;
    return _Assessment(streakHealth, lastAccepted! - streakStart!);
  }

  bool _admitted(
      BanePath path, BaneHandoverSettings settings, BaneHandoverBudget budget) {
    if (!path.trusted ||
        path.availability != BaneAvailability.available ||
        path.kind == BaneNetworkKind.unknown) {
      return false;
    }
    if (path.kind == BaneNetworkKind.cellular && !settings.allowCellular) {
      return false;
    }
    final metered = path.kind == BaneNetworkKind.cellular ||
        path.metering != BaneMetering.unmetered;
    return !metered ||
        (settings.allowMetered &&
            budget.remainingMeteredBytes >= probeByteLimit);
  }

  bool _within(Duration now, Duration? previous, Duration interval) =>
      previous != null && (previous > now || now - previous < interval);

  /// Decides among already-authorized, observed paths; never direct traffic.
  /// [session] must change when the VPN owner or observation generation changes.
  /// [protectedContinuity] is a capability established at the execution
  /// boundary, not a request to turn the kill switch on. The caller must
  /// revalidate every capability, consent and budget immediately before use.
  BaneHandoverDecision decide({
    required Object session,
    required BanePath active,
    required BanePath? alternative,
    required List<BaneHandoverSample> activeEvidence,
    required List<BaneHandoverSample> alternativeEvidence,
    required BaneHandoverSettings settings,
    required BaneHandoverBudget budget,
    required BaneBindingMode mode,
    required bool protectedContinuity,
    required Duration now,
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) {
    if (now < Duration.zero ||
        budget.verificationAttempts < 0 ||
        budget.switchAttempts < 0 ||
        (budget.lastVerificationAt?.isNegative ?? false) ||
        (budget.lastSwitchAttemptAt?.isNegative ?? false) ||
        budget.remainingMeteredBytes < 0 ||
        (traffic != BaneProbeKind.tunneledHttps &&
            traffic != BaneProbeKind.tunneledUdp)) {
      throw ArgumentError('Invalid handover decision inputs');
    }
    if (!settings.enabled) {
      return const BaneHandoverDecision._(
          BaneHandoverAction.stay, BaneHandoverReason.disabled);
    }
    final current = _assess(session, active, activeEvidence, traffic, now);
    final degraded = active.availability == BaneAvailability.lost ||
        current.health == _Health.degraded;
    final returning = !degraded &&
        active.availability == BaneAvailability.available &&
        current.health == _Health.healthy &&
        settings.preferWifi &&
        active.kind == BaneNetworkKind.cellular &&
        alternative?.kind == BaneNetworkKind.wifi;
    BaneHandoverDecision decline(BaneHandoverReason reason) =>
        BaneHandoverDecision._(
            degraded
                ? BaneHandoverAction.holdProtected
                : BaneHandoverAction.stay,
            reason);

    if (!degraded && !returning) {
      return decline(BaneHandoverReason.activeHealthyOrUnknown);
    }
    if (mode == BaneBindingMode.unsupported || !protectedContinuity) {
      return decline(BaneHandoverReason.missingProtection);
    }
    if (alternative == null ||
        identical(active.identity, alternative.identity) ||
        !_admitted(alternative, settings, budget)) {
      return decline(BaneHandoverReason.noEligibleAlternative);
    }
    if (budget.thermal != BaneThermal.normal) {
      return decline(BaneHandoverReason.budgetOrThermal);
    }
    if (budget.busy ||
        budget.switchAttempts >= maxSwitchAttempts ||
        _within(now, budget.lastSwitchAttemptAt, switchCooldown)) {
      return decline(BaneHandoverReason.cooldownOrBusy);
    }

    final candidate =
        _assess(session, alternative, alternativeEvidence, traffic, now);
    final ready = candidate.health == _Health.healthy &&
        (!returning || candidate.stableFor >= wifiReturnStability);
    if (!ready) {
      if (budget.verificationAttempts >= maxVerificationAttempts ||
          _within(now, budget.lastVerificationAt, verificationInterval)) {
        return decline(BaneHandoverReason.cooldownOrBusy);
      }
      return BaneHandoverDecision._(BaneHandoverAction.verifyAlternative,
          BaneHandoverReason.verificationRequired,
          target: alternative.identity, verificationByteLimit: probeByteLimit);
    }
    return BaneHandoverDecision._(
        mode == BaneBindingMode.protectedMigration
            ? BaneHandoverAction.proposeMigration
            : BaneHandoverAction.proposeReconnect,
        returning
            ? BaneHandoverReason.verifiedWifiReturn
            : BaneHandoverReason.verifiedFailover,
        target: alternative.identity);
  }
}
