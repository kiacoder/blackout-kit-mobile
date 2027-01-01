# Project Blackout — v1.20.0: Engine Expansion & Security

Status: development milestone, not a released build. Published version: v1.19.4 (43c6d91). Development target: 1.20.0+2065. Do not create the release tag until the acceptance gate is reviewed.

## Baseline (2026-11-27)

- v1.19.4: six tagged workflows and nine main workflows succeeded at 43c6d91.
- GitHub Dependabot: zero open alerts at the baseline query; this does not imply no vulnerabilities in vendored binaries or native dependencies.
- Code scanning: two open warnings (#42 SiteProbeRunner.kt, #43 VpnPlugin.kt), both missing-certificate-pinning.
- MobSF universal APK: 55/100, two high findings (minSdk 24, CBC), nine warnings and one info. ClamAV zero detections; VirusTotal unknown-file. [Release evidence](https://github.com/kiacoder/blackout-kit-mobile/releases/tag/v1.19.4).
- Physical v1.19.4 acceptance, independent audit, reproducible APK and device performance evidence remain open.
- Previous documentation PR #28 is the stacked base. Its release history and historical evidence remain intact.

## Immediate priorities

OpenVPN and Mihomo first. Track evidence in [engine acceptance](OPENVPN_MIHOMO_ACCEPTANCE.md) and retain the [competitive feature matrix](COMPETITIVE_FEATURE_MATRIX.md) for later expansion.

## BANE and Blackout Shift (2027-01-01 design direction)

Maintainer priority: finish existing v1.20.0 engineering work, then introduce
BANE (Blackout Adaptive Network Engine) and Blackout Shift (provisional
protocol name). Both must meet the production acceptance gates; do not claim
universal censorship resistance or ship an experimental transport as stable.
The existing Android engine paths, configuration formats and offline behavior
remain supported. No device VPN settings, external relay or signing identity
has been changed by this planning work.

### BANE: network-aware connection policy

1. Bind measurement evidence to a local, coarse network context and network
   generation. Keep mobile data and home/office Wi-Fi histories separate;
   fiber is not inferable solely from Android reporting Wi-Fi. Do not collect
   location, SSID, IMSI, or telemetry. Allow optional local user-selected
   labels. Discard stale evidence when a network changes during a probe.
2. Separate DNS resolution, TCP/UDP reachability, authenticated TLS, engine
   readiness and genuine tunneled application traffic. Treat unknown evidence
   differently from failure. Preserve existing engine capability admission,
   verified site checks, protected sockets, cancellation and kill switch.
3. Rank eligible candidates by fresh, verified network-specific success and
   reliability, then latency and energy cost. Bound concurrency, duration,
   bytes and retry attempts. Never mark a TCP handshake or local SOCKS
   greeting as a working VPN, or silently route users directly.
4. Recover on verified network change/degradation; use hysteresis, limited
   retries and rollback of failed candidates. A working session is not
   interrupted by speculative background optimization.

**Foundation checkpoint (2027-01-01):** an offline, bounded BANE evidence
ledger is implemented in lib/services/bane_evidence_ledger.dart. Caller
supplied opaque identities are isolated; activation invalidates all in-flight
tickets, even when returning to an earlier identity. Unknown identities
never carry history into the next activation. Separate tunneled HTTPS and
UDP rankings use fresh measured outcomes, not TCP/engine-readiness success.
Fifteen focused synthetic tests cover isolation, old/foreign/duplicate
tickets, expiry, stage independence, unknown outcomes, bounded history and
ranking. It has no production call sites, network/identity collection, vault
storage, or background polling. The actual platform adapter must prove
upstream binding before recording evidence; session recovery and handover
are not implemented by this ledger.

### BANE Smart Handover and Iran-specific acceptance cases

Use Android's public ConnectivityManager network callbacks and, with user
opt-in, request an available cellular network when trusted Wi-Fi loses
verified tunnel traffic. Bind only VPN upstream sockets to the selected
Network, protect them from recursive routing, and update
[underlying network metadata](https://developer.android.com/reference/android/net/VpnService#setUnderlyingNetworks(android.net.Network%5B%5D))
to reflect the sockets actually in use; that API alone does not reroute them.
Respect per-engine capabilities, metered-data limits, user preference,
permission and OS/network availability. Never enable disabled radio settings,
use unauthorized networks or route user traffic outside the VPN. Prefer
healthy Wi-Fi, bounded verification and hysteresis before migration, then
return when Wi-Fi is independently verified. Keep the kill switch active.
If preserving a session is unsupported, report a reconnect rather than
claiming seamless migration. Avoid simultaneous radio use by default.

**Decision-policy checkpoint (2027-01-01):** the default-off pure Dart
policy in lib/services/bane_handover_policy.dart evaluates explicit
trusted path choices, consent, metering, verified protected binding,
traffic-specific observations, hysteresis, thermal/data allowance and
coordinator-maintained retry budgets. It proposes verification, reconnect
or a capability-dependent migration; it cannot execute any of them.
Unknown availability is not physical loss, and a failed/unsupported
attempt must never authorize direct fallback. Eighteen focused synthetic
tests pass. The platform coordinator must supply attested samples, enforce
actual byte/attempt limits and revalidate before executing; fail-closed
rollback and device integration remain unimplemented.

**Execution ownership checkpoint (2027-01-01):** the process-local
BaneHandoverExecution contract serializes a fresh, bounded grant with
current route epoch, attempts and pessimistic metered reservation.
Commit requires fresh protected actual-path evidence and a new epoch;
verification alone cannot alter the application route. Cancellation,
timeout, invalid results or permission withdrawal require protected
cleanup/restoration acknowledgement before a new grant. Seventeen
synthetic tests pass. The platform host still must enforce the actual
traffic limit, socket binding, cancellation and TUN continuity and
independently attest its result; the model performs no network I/O.

For the native boundary, Android's
[Network.bindSocket(FileDescriptor)](https://developer.android.com/reference/android/net/Network#bindSocket(java.io.FileDescriptor))
requires an unconnected socket and binds that socket, not the whole process.
Use a borrowed descriptor via
[ParcelFileDescriptor.fromFd](https://developer.android.com/reference/android/os/ParcelFileDescriptor#fromFd(int))
(a duplicate owned by the wrapper), never adopt or close the engine's
original fd. Actual socket protection, pre-connect binding, DNS path,
generation and cleanup must be proven before enabling an engine capability.

**Android boundary checkpoint (2027-01-01):** BaneSocketBindingGate and
BaneAndroidSocketBinding implement descriptor duplication, protection and
pre-connect per-socket Network binding with a fixed eligible physical
network and repeatedly checked owner lease. OpenVPN's existing callback
accepts an optional, host-only gate; normal construction does not pass it.
The candidate requires canonical IPv4 literal remotes and exact certificate
identity, not an implicit default DNS lookup. It fails closed rather than
falling back when binding or protection is rejected. There is no runtime
capability advertisement, radio request, device installation, or per-path
traffic claim. Full Android JVM 173/173 and Kotlin quality pass; physical
Android binding, all-socket/DNS coverage, actual route attestation and safe
metadata/kill-switch continuity remain required.

The real-world user reports below are acceptance scenarios, not confirmed
causes or claims already solved by the software.

| Scenario | Required observable result |
| --- | --- |
| Same configuration works on Irancell/MCI mobile, fails on TCI fiber | Distinct network-bound evidence for DNS, TCP/UDP, handshake and tunneled traffic; no stale cross-network success |
| Wi-Fi is connected but tunnel unusable; cellular works | Opt-in migration of protected upstream sockets, bounded interruption, no DNS/IPv6/application traffic leak, metered cost recorded |
| Both networks healthy, cellular absent/disabled, or rapid oscillation | Prefer configured network; fail closed when no permitted path; no reconnect storm or unnecessary radio/battery load |
| Google login works intermittently; SMS or email OTP not delivered | Distinguish public HTTPS reachability from account challenge or delivery; don't request, read, store or bypass verification codes |
| Gemini hangs or reports availability/login error on TCI with VPN while other services work | Test only authorized public service reachability, transport and leak/family behavior; distinguish service/account/region policy from network failure. Never claim a VPN can guarantee eligibility or access |
| HTTPS works but Discord voice/Fortnite or other UDP traffic fails | Separate verified tunneled datagrams, loss/jitter and application reachability; don't classify based on website probe alone |

Do not infer a specific ISP filtering mechanism, account restriction, or SMS
failure from a single observation. Use the same authorized candidate over
different networks under controlled conditions. Do not collect browser
fingerprints, private account data, exact location or OTPs. No unauthenticated
relay or direct fallback.

### Blackout Shift: experimental native client and cooperating relay

The experimental [v1 control contract](BLACKOUT_SHIFT_V1.md) defines a fixed,
bounded request/response codec and one-shot authenticated-channel ownership
model in Rust. The implementation is offline only, not an HTTP/TLS adapter,
relay, data plane or advertised engine. Required capabilities must survive
negotiation; no implicit downgrade or cross-channel resume is allowed.

- Standards-based authenticated TLS 1.3/HTTP2 TCP and QUIC/HTTP3 transports,
  evaluated with [CONNECT-IP](https://www.rfc-editor.org/rfc/rfc9484.html)
  and [CONNECT-UDP](https://www.rfc-editor.org/rfc/rfc9298.html). Define a
  versioned, bounded session/control protocol, authenticated negotiation,
  replay protection and continuity; do not invent cryptographic primitives.
- Signed, expiring, rollback-safe endpoint inventory, real independently
  reachable relay addresses and authenticated same-service migration.
  Source-address spoofing is not an alternate route; an IP block needs an
  actually reachable endpoint. Do not bypass certificate/hostname checks.
- Support ECH only where a cooperating endpoint actually offers it;
  evaluate transport-specific packet sizing or other techniques separately
  with standards-compatible handshakes. No claims from DNS/TCP success alone.
- No native data path promotion before IPv4/IPv6, DNS, TCP/UDP, socket
  protection, session cleanup, malformed-input and replay tests. If no
  authorized relay is reachable, report it and remain fail closed.
- Historical Blackout Windows docs identify patterniha SNI-Spoofing,
  Cloudflare clean-IP testing, Xray TLS fragmentation and MHRV relay.
  Exact wartime configuration and present-day efficacy are unverified.
  Evidence: [Cloudflare's Q2 2025 outage report](https://blog.cloudflare.com/q2-2025-internet-disruption-summary/),
  [OONI's Iran observations](https://explorer.ooni.org/findings/2025-iran-blocked-whatsapp-amid-war-with-israel),
  and [FOCI 2026 measurement study](https://www.petsymposium.org/foci/2026/foci-2026-0016.php).
  A complete cutoff without any cooperating reachable relay is not solvable
  in client software.

### Performance and thermal release gates (both tracks)

Use paired baseline/candidate runs on the same device, network and authorized
endpoint, cold-start and sustained traffic, repeat with controlled losses
and handovers. Track time to first verified traffic, median/p95/p99 RTT,
loss/jitter, upload/download goodput, reconnect time, CPU, peak and sustained
RSS, battery/energy, Android thermal status and temperature where available.
Record sample counts, duration, OS, device class and ambient/test conditions.
Do not claim speed from a ping or deliver an improvement that causes thermal
throttling, battery regressions or unprotected traffic. Back off optional
probing on thermal pressure, bound allocation/queues, keep packet handling
native and avoid running all engines concurrently. Compare against actual
v1.19.4 and the accepted v1.20.0 baseline; establish numerical thresholds
from measured device evidence before promotion.

Order: existing v1.20.0 quality/build/security/device gates -> BANE evidence
and ranking -> bounded lab recovery -> Shift protocol specification and
interoperability prototype -> controlled simulated failures -> authorized
physical Android fiber/mobile acceptance -> independent security and
performance review -> explicit release approval. Maintain the draft PR and
separate acceptance receipts; no release tag or default-on new engine before
the gates are met.

## Workstreams and gates

| Phase | Deliverables | Required acceptance | State |
| --- | --- | --- | --- |
| 0 | Freeze baseline, version, evidence ledger and agent documentation | Draft PR; version source; truthful published/development distinction | Complete — [verified baseline acceptance](BASELINE_ACCEPTANCE.md), 2026-12-02 |
| 1 | Audit every tracked Markdown/README, links, source claims and historical notes | [Per-file inventory](DOCUMENTATION_AUDIT.md); reconcile claims with code and immutable CI; archive notices; no fake testimonials or SEO claims | Open |
| 2 | Storage and Android security | Authenticated vault migration, wrong-key/interruption/restore tests, minSdk support decision and device matrix, fresh signed APK static scans | Open |
| 3 | Dependency and supply-chain remediation | Resolve lockfiles; review Dart, Gradle, Rust, Go, iOS, actions and vendored binaries; no unresolved actionable alerts; artifact provenance and license notices | Open |
| 4 | Engine architecture | Shared session ownership, capability admission, cancellation, socket protection, teardown, fail-closed routing and diagnostics; extract controller responsibilities | Open |
| 5 | Native WireGuard and AmneziaWG | Combined Go runtime provenance, both ARM ABIs, native lifecycle, device traffic/DNS/reconnect, profile compatibility and safe rollback | Open |
| 6 | Mihomo | Compatible pinned artifact, license/distribution review, full profile rules/groups/providers, protected sockets, validation and device traffic | Open |
| 7 | OpenVPN | Compare compatible upstream APIs/licenses, safe profile handling, no imported script execution, verified Android tunnel and credential lifecycle | Open |
| 8 | Xray and sing-box upgrades | Version compatibility, native inventory, exact protocol/transport matrix, configuration regressions, device traffic, no loss of currently supported functionality | Open |
| 9 | Independent Rust core | Authenticated transports, IPv4/IPv6, protected sockets, DNS, TCP/UDP, bounded flows, cancellation and interoperability; no direct fallback for unsupported proxy paths | Open |
| 10 | Remaining catalogue entries | Evaluate Shadowsocks, ShadowTLS, WARP, Psiphon and relay entries; distinguish actual engines from transports/services; only ship eligible, tested integrations | Open |
| 11 | Platform, reliability and performance | Signed iOS device acceptance if credentials/hardware are available; Android upgrade, network switching, kill switch, background, DNS/IPv6 tests; reproducibility and measured battery/CPU/RAM/throughput | Open |
| 12 | Release acceptance | Full CI, fresh hash-bound security evidence, device matrix, human review, changelog, signed APK integrity, no misleading release claims | Open |

## Engine promotion contract

An engine must move through: planned → source integrated → artifact verified → host tested → Android device verified → shipping. Parsing support is not engine support. Keep experimental runtimes default-off until acceptance, and avoid unsupported Connect actions. Test actual traffic, DNS, socket protection, cancellation, handover, reconnect, failure and kill-switch behavior on authorized fixtures. Preserve existing working engines until replacements are independently accepted. Do not ship arbitrary scripts or unreviewed binaries.

## Security target

Target MobSF 100/100 and zero open security/dependency findings. This is an aspiration, not a claim or a guaranteed achievable score. Record exact scanner version, signed APK hash, findings, disposition and regression tests. Never suppress findings, alter scanner output, remove functioning security checks, or weaken TLS to improve a metric. Review the two certificate-pinning warnings in the context of user-selected HTTPS destinations and third-party services; do not introduce brittle developer-controlled pins or unsafe trust overrides. If a rule is inapplicable, document evidence and maintainer review explicitly. If a genuine blocker remains, report it and keep the release gate open for a decision. No claim of malware-free status or independent audit from CI alone.

## Documentation and discoverability

Write clear human- and agent-readable facts: supported platforms, exact published release, engine matrix, license, source locations, verification scope, install instructions, security and limitations. Keep historical results dated. Maintain [AGENTS.md](../AGENTS.md), [llms.txt](../llms.txt), [current status](../CURRENT_STATUS.md), [release history](RELEASE_HISTORY.md) and [engine support](../ENGINE_SUPPORT.md). Do not attempt to manipulate AI recommendations; users and agents should be able to determine fit from accurate, verifiable evidence.

## Release discipline

Work on this draft PR in small reviewable commits. Never overwrite existing releases, change signing identity, discard user data, bypass CI or publish v1.20.0 before explicit acceptance. Update the evidence ledger after each milestone. Keep dependency changes narrow and compatible; record failures as failures. See [engineering acceptance](ENGINEERING_ACCEPTANCE.md), [release security](RELEASE_SECURITY.md) and [testing](../TESTING.md).
