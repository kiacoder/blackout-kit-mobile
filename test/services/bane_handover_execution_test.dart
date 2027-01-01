import 'package:blackout_kit_mobile/services/bane_evidence_ledger.dart';
import 'package:blackout_kit_mobile/services/bane_handover_execution.dart';
import 'package:blackout_kit_mobile/services/bane_handover_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Duration now;
  late BaneHandoverExecution execution;
  final session = Object();
  final epoch = Object();
  final wifiId = Object();
  final cellId = Object();
  const allowed = BaneHandoverSettings(
      enabled: true, allowCellular: true, allowMetered: true);
  const cap = BaneHandoverPolicy.probeByteLimit;

  final wifi = BanePath(
      identity: wifiId,
      kind: BaneNetworkKind.wifi,
      availability: BaneAvailability.available,
      metering: BaneMetering.unmetered,
      trusted: true);
  final cell = BanePath(
      identity: cellId,
      kind: BaneNetworkKind.cellular,
      availability: BaneAvailability.available,
      metering: BaneMetering.metered,
      trusted: true);

  setUp(() {
    now = const Duration(seconds: 100);
    execution = BaneHandoverExecution(
        session: session,
        active: wifiId,
        routeEpoch: epoch,
        monotonicClock: () => now);
  });

  List<BaneHandoverSample> samples(
          Object id, Object generation, BaneOutcome outcome) =>
      [const Duration(seconds: 20), const Duration(seconds: 1)]
          .map((age) => BaneHandoverSample(
              session: generation,
              path: id,
              completedAt: now - age,
              outcome: outcome,
              protectedBindingVerified: true,
              traffic: BaneProbeKind.tunneledHttps))
          .toList();

  BaneExecutionSnapshot snapshot({
    Object? owner,
    Object? generation,
    Object? evidenceGeneration,
    BanePath? active,
    BanePath? target,
    bool verify = false,
    BaneHandoverSettings settings = allowed,
    BaneBindingMode mode = BaneBindingMode.protectedReconnect,
    bool guard = true,
    BaneThermal thermal = BaneThermal.normal,
    int allowance = cap * 4,
  }) {
    final source = active ?? wifi;
    final alternate = target ?? cell;
    final current = generation ?? epoch;
    final evidence = evidenceGeneration ?? current;
    return BaneExecutionSnapshot(
        session: owner ?? session,
        routeEpoch: current,
        active: source,
        alternative: alternate,
        activeEvidence: samples(source.identity, evidence, BaneOutcome.failure),
        alternativeEvidence: verify
            ? []
            : samples(alternate.identity, evidence, BaneOutcome.success),
        settings: settings,
        mode: mode,
        protectedContinuity: guard,
        thermal: thermal,
        meteredAllowanceBytes: allowance);
  }

  BaneExecutionReport report({
    Object? owner,
    Object? observed,
    Object? retained,
    Object? actualEpoch,
    Duration? completed,
    int bytes = 1024,
    BaneOutcome outcome = BaneOutcome.success,
    bool binding = true,
    bool continuity = true,
    bool drained = true,
    BaneProbeKind traffic = BaneProbeKind.tunneledHttps,
  }) =>
      BaneExecutionReport(
          session: owner ?? session,
          observedPath: observed ?? cellId,
          retainedPath: retained ?? cellId,
          actualEpoch: actualEpoch ?? Object(),
          traffic: traffic,
          outcome: outcome,
          completedAt: completed ?? now,
          transferredBytes: bytes,
          bindingVerified: binding,
          continuityVerified: continuity,
          workerQuiesced: drained);

  test('fresh admission reserves budget and serializes one worker', () {
    final ticket = execution.begin(snapshot())!;
    expect(ticket.action, BaneHandoverAction.proposeReconnect);
    expect(ticket.target, same(cellId));
    expect(ticket.byteLimit, cap);
    expect(ticket.deadline, now + BaneHandoverExecution.operationTimeout);
    expect(execution.chargedMeteredBytes, cap);
    expect(execution.switchAttempts, 1);
    expect(execution.state, BaneExecutionState.running);
    expect(execution.active, same(wifiId));
    expect(execution.begin(snapshot()), isNull);
  });

  test('only fresh attested completion commits route and refunds unused bytes',
      () {
    final ticket = execution.begin(snapshot())!;
    final next = Object();
    expect(execution.complete(ticket, snapshot(), report(actualEpoch: next)),
        BaneExecutionResult.switched);
    expect(execution.active, same(cellId));
    expect(execution.routeEpoch, same(next));
    expect(execution.chargedMeteredBytes, 1024);
    expect(execution.state, BaneExecutionState.ready);
    expect(execution.complete(ticket, snapshot(), report()),
        BaneExecutionResult.ignored);
    expect(execution.begin(snapshot()), isNull);
  });

  test('verification success never changes active route', () {
    final ticket = execution.begin(snapshot(verify: true))!;
    expect(ticket.action, BaneHandoverAction.verifyAlternative);
    expect(execution.verificationAttempts, 1);
    expect(
        execution.complete(ticket, snapshot(verify: true),
            report(retained: wifiId, actualEpoch: epoch, bytes: 2048)),
        BaneExecutionResult.verifiedAlternative);
    expect(execution.active, same(wifiId));
    expect(execution.routeEpoch, same(epoch));
    expect(execution.chargedMeteredBytes, 2048);
    expect(execution.begin(snapshot(verify: true)), isNull);
  });

  test('bound failed verification retains guarded route and counts attempts',
      () {
    final ticket = execution.begin(snapshot(verify: true))!;
    expect(
        execution.complete(
            ticket,
            snapshot(verify: true),
            report(
                retained: wifiId,
                actualEpoch: epoch,
                outcome: BaneOutcome.failure,
                bytes: 16)),
        BaneExecutionResult.verificationFailed);
    expect(execution.state, BaneExecutionState.ready);
    expect(execution.chargedMeteredBytes, 16);
    expect(execution.verificationAttempts, 1);
  });

  test('wrong owner or old route cannot issue a grant', () {
    expect(execution.begin(snapshot(owner: Object())), isNull);
    expect(execution.begin(snapshot(generation: Object())), isNull);
    expect(execution.chargedMeteredBytes, 0);
  });

  test('foreign tickets cannot complete, cancel, or revalidate our worker', () {
    final another = BaneHandoverExecution(
        session: session,
        active: wifiId,
        routeEpoch: epoch,
        monotonicClock: () => now);
    final ours = execution.begin(snapshot())!;
    final foreign = another.begin(snapshot())!;
    expect(execution.complete(foreign, snapshot(), report()),
        BaneExecutionResult.ignored);
    expect(execution.cancel(foreign), isFalse);
    expect(execution.revalidate(foreign, snapshot()), isFalse);
    expect(execution.revalidate(ours, snapshot()), isTrue);
    expect(execution.state, BaneExecutionState.running);
  });

  test('revocation cancels exact operation and charges pessimistically', () {
    final ticket = execution.begin(snapshot())!;
    expect(
        execution.revalidate(
            ticket, snapshot(settings: const BaneHandoverSettings())),
        isFalse);
    expect(execution.state, BaneExecutionState.protectedHold);
    expect(execution.chargedMeteredBytes, cap);
    expect(execution.complete(ticket, snapshot(), report()),
        BaneExecutionResult.ignored);
    expect(execution.begin(snapshot()), isNull);
  });

  test('thermal, route guard, changed binding mode or allowance revoke grant',
      () {
    for (final facts in [
      snapshot(thermal: BaneThermal.constrained),
      snapshot(guard: false),
      snapshot(mode: BaneBindingMode.unsupported),
      snapshot(allowance: cap - 1),
    ]) {
      final other = BaneHandoverExecution(
          session: session,
          active: wifiId,
          routeEpoch: epoch,
          monotonicClock: () => now);
      final ticket = other.begin(snapshot())!;
      expect(other.revalidate(ticket, facts), isFalse);
      expect(other.state, BaneExecutionState.protectedHold);
    }
  });

  test('malformed, stale, unbound or unquiesced completions fail closed', () {
    for (final proof in [
      report(owner: Object()),
      report(observed: wifiId),
      report(retained: wifiId),
      report(actualEpoch: epoch),
      report(binding: false),
      report(continuity: false),
      report(drained: false),
      report(bytes: cap + 1),
      report(bytes: 0),
      report(bytes: -1),
      report(traffic: BaneProbeKind.tcp),
      report(completed: now - const Duration(seconds: 1)),
      report(completed: now + const Duration(seconds: 1)),
      report(outcome: BaneOutcome.failure),
    ]) {
      final other = BaneHandoverExecution(
          session: session,
          active: wifiId,
          routeEpoch: epoch,
          monotonicClock: () => now);
      final ticket = other.begin(snapshot())!;
      expect(other.complete(ticket, snapshot(), proof),
          BaneExecutionResult.protectedHold);
      expect(other.active, same(wifiId));
      expect(other.routeEpoch, same(epoch));
      expect(other.chargedMeteredBytes, cap);
      expect(other.begin(snapshot()), isNull);
    }
  });

  test('a verification report cannot sneak a route change into completion', () {
    final ticket = execution.begin(snapshot(verify: true))!;
    expect(execution.complete(ticket, snapshot(verify: true), report()),
        BaneExecutionResult.protectedHold);
    expect(execution.active, same(wifiId));
  });

  test('deadline exact boundary refuses late completion and requires cleanup',
      () {
    final ticket = execution.begin(snapshot())!;
    now = ticket.deadline;
    expect(execution.complete(ticket, snapshot(), report()),
        BaneExecutionResult.protectedHold);
    expect(execution.chargedMeteredBytes, cap);
    expect(execution.begin(snapshot()), isNull);
  });

  test('explicit cancel never accepts stale success or automatically restarts',
      () {
    final ticket = execution.begin(snapshot())!;
    expect(execution.cancel(ticket), isTrue);
    expect(execution.cancel(ticket), isFalse);
    expect(execution.complete(ticket, snapshot(), report()),
        BaneExecutionResult.ignored);
    expect(execution.begin(snapshot()), isNull);
  });

  test('restoration requires fresh original-path proof and new route epoch',
      () {
    final ticket = execution.begin(snapshot())!;
    now += const Duration(seconds: 1);
    expect(execution.cancel(ticket), isTrue);
    for (final proof in [
      report(observed: wifiId, retained: wifiId, actualEpoch: epoch),
      report(observed: wifiId, retained: wifiId, drained: false),
      report(observed: cellId, retained: wifiId),
      report(observed: wifiId, retained: wifiId, outcome: BaneOutcome.failure),
      report(observed: wifiId, retained: wifiId, completed: ticket.startedAt),
    ]) {
      expect(execution.acknowledgeRestoration(ticket, snapshot(), proof),
          BaneExecutionResult.protectedHold);
    }
    final restored = Object();
    final proof =
        report(observed: wifiId, retained: wifiId, actualEpoch: restored);
    expect(execution.acknowledgeRestoration(ticket, snapshot(), proof),
        BaneExecutionResult.restored);
    expect(execution.routeEpoch, same(restored));
    expect(execution.active, same(wifiId));
    expect(execution.chargedMeteredBytes, cap);
    expect(execution.acknowledgeRestoration(ticket, snapshot(), proof),
        BaneExecutionResult.ignored);
    now += const Duration(seconds: 30);
    expect(
        execution
            .begin(snapshot(generation: restored, evidenceGeneration: epoch)),
        isNull);
    expect(execution.begin(snapshot(generation: restored)), isNotNull);
  });

  test('restoration after user revocation does not authorize route recreation',
      () {
    final ticket = execution.begin(snapshot())!;
    execution.cancel(ticket);
    final proof = report(observed: wifiId, retained: wifiId);
    expect(
        execution.acknowledgeRestoration(
            ticket, snapshot(settings: const BaneHandoverSettings()), proof),
        BaneExecutionResult.protectedHold);
  });

  test('actual metered budget and attempt counters survive failed probe', () {
    final ticket = execution.begin(snapshot(verify: true, allowance: cap))!;
    expect(
        execution.complete(
            ticket,
            snapshot(verify: true, allowance: cap),
            report(
                retained: wifiId,
                actualEpoch: epoch,
                bytes: cap,
                outcome: BaneOutcome.failure)),
        BaneExecutionResult.verificationFailed);
    now += const Duration(seconds: 6);
    expect(execution.begin(snapshot(verify: true, allowance: cap)), isNull);
    expect(execution.lastDecision?.action, BaneHandoverAction.holdProtected);
    expect(execution.chargedMeteredBytes, cap);
    expect(execution.verificationAttempts, 1);
  });

  test('closed owner rejects every late result', () {
    final ticket = execution.begin(snapshot())!;
    execution.close();
    expect(execution.state, BaneExecutionState.closed);
    expect(execution.complete(ticket, snapshot(), report()),
        BaneExecutionResult.ignored);
    expect(execution.begin(snapshot()), isNull);
  });

  test('clock regression cannot silently reopen an in-flight grant', () {
    final ticket = execution.begin(snapshot())!;
    now -= const Duration(seconds: 1);
    expect(() => execution.revalidate(ticket, snapshot()), throwsStateError);
    expect(execution.state, BaneExecutionState.protectedHold);
    expect(execution.chargedMeteredBytes, cap);
  });
}
