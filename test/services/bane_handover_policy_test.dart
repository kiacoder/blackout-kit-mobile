import 'package:blackout_kit_mobile/services/bane_evidence_ledger.dart';
import 'package:blackout_kit_mobile/services/bane_handover_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const policy = BaneHandoverPolicy();
  final session = Object();
  final wifiId = Object();
  final cellId = Object();
  const now = Duration(seconds: 100);
  const enabled = BaneHandoverSettings(
    enabled: true,
    allowCellular: true,
    allowMetered: true,
  );
  const enough = BaneHandoverBudget(
      thermal: BaneThermal.normal, remainingMeteredBytes: 1024 * 1024);

  BanePath path(
    Object id,
    BaneNetworkKind kind, {
    bool trusted = true,
    BaneAvailability availability = BaneAvailability.available,
    BaneMetering metering = BaneMetering.unmetered,
  }) =>
      BanePath(
          identity: id,
          kind: kind,
          availability: availability,
          metering: metering,
          trusted: trusted);

  final wifi = path(wifiId, BaneNetworkKind.wifi);
  final cell =
      path(cellId, BaneNetworkKind.cellular, metering: BaneMetering.metered);
  BaneHandoverSample sample(
    Object id,
    int at,
    BaneOutcome outcome, {
    Object? owner,
    bool bound = true,
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) =>
      BaneHandoverSample(
          session: owner ?? session,
          path: id,
          completedAt: Duration(seconds: at),
          outcome: outcome,
          protectedBindingVerified: bound,
          traffic: traffic);

  List<BaneHandoverSample> good(Object id) => [
        sample(id, 80, BaneOutcome.success),
        sample(id, 99, BaneOutcome.success),
      ];
  List<BaneHandoverSample> bad(Object id) => [
        sample(id, 96, BaneOutcome.failure),
        sample(id, 99, BaneOutcome.failure),
      ];

  BaneHandoverDecision decide({
    BanePath? activePath,
    BanePath? other,
    bool noAlternative = false,
    List<BaneHandoverSample>? active,
    List<BaneHandoverSample>? alternate,
    BaneHandoverSettings settings = enabled,
    BaneHandoverBudget budget = enough,
    BaneBindingMode mode = BaneBindingMode.protectedReconnect,
    bool protection = true,
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) =>
      policy.decide(
        session: session,
        active: activePath ?? wifi,
        alternative: noAlternative ? null : other ?? cell,
        activeEvidence: active ?? bad(wifiId),
        alternativeEvidence: alternate ?? good(cellId),
        settings: settings,
        budget: budget,
        mode: mode,
        protectedContinuity: protection,
        now: now,
        traffic: traffic,
      );

  test('opt-in is off by default', () {
    final result = decide(settings: const BaneHandoverSettings());
    expect(result.action, BaneHandoverAction.stay);
    expect(result.reason, BaneHandoverReason.disabled);
    expect(result.target, isNull);
  });

  test('healthy or unknown Wi-Fi is not interrupted for better cellular', () {
    for (final evidence in [
      good(wifiId),
      <BaneHandoverSample>[],
      [sample(wifiId, 99, BaneOutcome.failure)],
    ]) {
      expect(decide(active: evidence).action, BaneHandoverAction.stay);
    }
  });

  test('verified failure plus fresh alternate yields reconnect only', () {
    final result = decide();
    expect(result.action, BaneHandoverAction.proposeReconnect);
    expect(result.reason, BaneHandoverReason.verifiedFailover);
    expect(identical(result.target, cellId), isTrue);
    expect(result.verificationByteLimit, 0);
  });

  test('migration capability is opt-in and not fabricated', () {
    expect(decide(mode: BaneBindingMode.protectedMigration).action,
        BaneHandoverAction.proposeMigration);
    for (final result in [
      decide(mode: BaneBindingMode.unsupported),
      decide(protection: false),
    ]) {
      expect(result.action, BaneHandoverAction.holdProtected);
      expect(result.reason, BaneHandoverReason.missingProtection);
      expect(result.target, isNull);
    }
  });

  test(
      'physical loss permits a verified alternate, unknown membership does not',
      () {
    expect(
        decide(
            activePath: path(wifiId, BaneNetworkKind.wifi,
                availability: BaneAvailability.lost),
            active: []).action,
        BaneHandoverAction.proposeReconnect);
    expect(
        decide(
            activePath: path(wifiId, BaneNetworkKind.wifi,
                availability: BaneAvailability.unknown),
            active: []).action,
        BaneHandoverAction.stay);
  });

  test('cellular and metered consent are independently mandatory', () {
    for (final permissions in [
      const BaneHandoverSettings(enabled: true, allowMetered: true),
      const BaneHandoverSettings(enabled: true, allowCellular: true),
    ]) {
      expect(decide(settings: permissions).action,
          BaneHandoverAction.holdProtected);
    }
    // Even a cellular plan reported unmetered requires cellular consent/budget.
    expect(
        decide(
                other: path(cellId, BaneNetworkKind.cellular),
                settings: const BaneHandoverSettings(
                    enabled: true, allowCellular: true))
            .action,
        BaneHandoverAction.holdProtected);
  });

  test('no target, untrusted, unknown, unavailable or same identity is refused',
      () {
    final results = [
      decide(noAlternative: true),
      decide(other: path(cellId, BaneNetworkKind.cellular, trusted: false)),
      decide(other: path(cellId, BaneNetworkKind.unknown)),
      decide(
          other: path(cellId, BaneNetworkKind.cellular,
              availability: BaneAvailability.lost)),
      decide(
          other: path(cellId, BaneNetworkKind.cellular,
              availability: BaneAvailability.unknown)),
      decide(other: path(wifiId, BaneNetworkKind.wifi)),
    ];
    for (final result in results) {
      expect(result.action, BaneHandoverAction.holdProtected);
      expect(result.reason, BaneHandoverReason.noEligibleAlternative);
      expect(result.target, isNull);
    }
  });

  test('metered budget and thermal uncertainty prevent switching and probing',
      () {
    for (final bytes in [0, BaneHandoverPolicy.probeByteLimit - 1]) {
      expect(
          decide(
                  budget: BaneHandoverBudget(
                      thermal: BaneThermal.normal,
                      remainingMeteredBytes: bytes))
              .action,
          BaneHandoverAction.holdProtected);
    }
    for (final thermal in [BaneThermal.unknown, BaneThermal.constrained]) {
      final result = decide(
          alternate: [],
          budget: BaneHandoverBudget(
              thermal: thermal, remainingMeteredBytes: 1000000));
      expect(result.action, BaneHandoverAction.holdProtected);
      expect(result.reason, BaneHandoverReason.budgetOrThermal);
    }
  });

  test('unknown metering is not assumed free', () {
    final other = path(Object(), BaneNetworkKind.ethernet,
        metering: BaneMetering.unknown);
    expect(
        decide(
                other: other,
                settings: const BaneHandoverSettings(enabled: true))
            .action,
        BaneHandoverAction.holdProtected);
  });

  test('unverified candidate is a bounded verification request, not a switch',
      () {
    final result = decide(alternate: []);
    expect(result.action, BaneHandoverAction.verifyAlternative);
    expect(result.reason, BaneHandoverReason.verificationRequired);
    expect(result.verificationByteLimit, BaneHandoverPolicy.probeByteLimit);
    expect(identical(result.target, cellId), isTrue);
  });

  test('busy, repeated attempts, cooldown and future clocks do not flap', () {
    for (final budget in [
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          busy: true),
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          lastSwitchAttemptAt: Duration(seconds: 71)),
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          lastSwitchAttemptAt: Duration(seconds: 101)),
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          switchAttempts: BaneHandoverPolicy.maxSwitchAttempts),
    ]) {
      expect(decide(budget: budget).action, BaneHandoverAction.holdProtected);
    }
    expect(
        decide(
                budget: const BaneHandoverBudget(
                    thermal: BaneThermal.normal,
                    remainingMeteredBytes: 1000000,
                    lastSwitchAttemptAt: Duration(seconds: 70)))
            .action,
        BaneHandoverAction.proposeReconnect);
  });

  test('verification attempts and minimum intervals are enforced', () {
    for (final budget in [
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          verificationAttempts: BaneHandoverPolicy.maxVerificationAttempts),
      const BaneHandoverBudget(
          thermal: BaneThermal.normal,
          remainingMeteredBytes: 1000000,
          lastVerificationAt: Duration(seconds: 96)),
    ]) {
      expect(decide(alternate: [], budget: budget).action,
          BaneHandoverAction.holdProtected);
    }
    expect(
        decide(
                alternate: [],
                budget: const BaneHandoverBudget(
                    thermal: BaneThermal.normal,
                    remainingMeteredBytes: 1000000,
                    lastVerificationAt: Duration(seconds: 95)))
            .action,
        BaneHandoverAction.verifyAlternative);
  });

  test(
      'foreign generation/path, stale, unbound and nontraffic facts never switch',
      () {
    final old = Object();
    for (final history in [
      [
        sample(cellId, 80, BaneOutcome.success, owner: old),
        sample(cellId, 99, BaneOutcome.success),
      ],
      good(wifiId),
      [
        sample(cellId, 70, BaneOutcome.success),
        sample(cellId, 75, BaneOutcome.success),
      ],
      [
        sample(cellId, 80, BaneOutcome.success, bound: false),
        sample(cellId, 99, BaneOutcome.success, bound: false),
      ],
      [
        sample(cellId, 80, BaneOutcome.success, traffic: BaneProbeKind.tcp),
        sample(cellId, 99, BaneOutcome.success, traffic: BaneProbeKind.tcp),
      ],
      [sample(cellId, 99, BaneOutcome.success)],
      [
        sample(cellId, 98, BaneOutcome.success),
        sample(cellId, 99, BaneOutcome.success),
      ],
      [
        sample(cellId, 99, BaneOutcome.success),
        sample(cellId, 99, BaneOutcome.success),
      ],
      [
        sample(cellId, 99, BaneOutcome.success),
        sample(cellId, 98, BaneOutcome.success),
      ],
      [
        sample(cellId, 80, BaneOutcome.success),
        sample(cellId, 101, BaneOutcome.success),
      ],
      List.generate(5, (i) => sample(cellId, 80 + i, BaneOutcome.success)),
    ]) {
      expect(decide(alternate: history).action,
          BaneHandoverAction.verifyAlternative);
    }
  });

  test('unknown or failure breaks consecutive health streak', () {
    for (final outcome in [BaneOutcome.failure, BaneOutcome.unknown]) {
      final result = decide(alternate: [
        sample(cellId, 80, BaneOutcome.success),
        sample(cellId, 90, BaneOutcome.success),
        sample(cellId, 99, outcome),
      ]);
      expect(result.action, BaneHandoverAction.verifyAlternative);
    }
    expect(
        decide(active: [
          ...bad(wifiId),
          sample(wifiId, 100, BaneOutcome.unknown),
        ]).action,
        BaneHandoverAction.stay);
  });

  test('UDP decisions require distinct UDP evidence', () {
    expect(decide(traffic: BaneProbeKind.tunneledUdp).action,
        BaneHandoverAction.stay);
    List<BaneHandoverSample> udp(Object id, BaneOutcome outcome) => [
          sample(id, 80, outcome, traffic: BaneProbeKind.tunneledUdp),
          sample(id, 99, outcome, traffic: BaneProbeKind.tunneledUdp),
        ];
    expect(
        decide(
                traffic: BaneProbeKind.tunneledUdp,
                active: udp(wifiId, BaneOutcome.failure),
                alternate: udp(cellId, BaneOutcome.success))
            .action,
        BaneHandoverAction.proposeReconnect);
  });

  test('return to trusted Wi-Fi requires a longer stable streak', () {
    final result = decide(
        activePath: cell,
        other: wifi,
        active: good(cellId),
        alternate: good(wifiId));
    expect(result.action, BaneHandoverAction.proposeReconnect);
    expect(result.reason, BaneHandoverReason.verifiedWifiReturn);
    expect(
        decide(activePath: cell, other: wifi, active: good(cellId), alternate: [
          sample(wifiId, 90, BaneOutcome.success),
          sample(wifiId, 99, BaneOutcome.success),
        ]).action,
        BaneHandoverAction.verifyAlternative);
    expect(
        decide(
                activePath: cell,
                other: wifi,
                active: good(cellId),
                alternate: good(wifiId),
                settings: const BaneHandoverSettings(
                    enabled: true, preferWifi: false))
            .action,
        BaneHandoverAction.stay);
  });

  test('failed attempt exhausted budget keeps current or fail-closed route',
      () {
    const exhausted = BaneHandoverBudget(
        thermal: BaneThermal.normal,
        switchAttempts: BaneHandoverPolicy.maxSwitchAttempts);
    final result = decide(
        activePath: cell,
        other: wifi,
        active: good(cellId),
        alternate: good(wifiId),
        budget: exhausted);
    expect(result.action, BaneHandoverAction.stay);
    expect(result.target, isNull);
  });

  test('invalid inputs are rejected instead of approving a plan', () {
    expect(() => decide(traffic: BaneProbeKind.dns), throwsArgumentError);
    expect(
        () =>
            decide(budget: const BaneHandoverBudget(remainingMeteredBytes: -1)),
        throwsArgumentError);
    expect(() => decide(budget: const BaneHandoverBudget(switchAttempts: -1)),
        throwsArgumentError);
  });
}
