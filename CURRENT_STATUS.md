# Current status - 2027-01-01 (v1.20.0 draft)

The published stable release remains v1.19.4. Work continues in draft
[PR #29](https://github.com/kiacoder/blackout-kit-mobile/pull/29), not a
production release. At development base 2805723, the Kotlin quality workflow
failed with 31 ktlint and 14 Detekt findings. Reproduced locally using the
hash-pinned CLI versions. The targeted formatting, ownership/readiness
refactoring and diagnostic bounds now pass both tools without suppressions.
The existing private Java instrumentation diagnostic method names are retained.

Fresh local Android Gradle debug unit suite: 154/154 tests, 27 XML suites,
zero failures/errors/skips. Debug AndroidTest Java compilation also completed.
Initial offline attempt was blocked by three uncached AndroidX test AARs;
normal resolution obtained them, then mobile_scanner incremental compilation
had a local cache-close failure. The final offline retry succeeded with one
worker, quoted -Pkotlin.incremental=false and
-Pkotlin.compiler.execution.strategy=in-process, no dependency changes.
This is a JVM/compile gate, not a connected-device test or proof of traffic.
Hosted code quality and Android tests subsequently passed on 152ec51. No Android device was attached
and no APK was installed or released.

Maintainer direction: finish existing v1.20.0 acceptance, then develop BANE
(Blackout Adaptive Network Engine) and the provisional Blackout Shift
protocol. See [v1.20.0 plan](docs/V1_20_0_PLAN.md#bane-and-blackout-shift-2027-01-01-design-direction).
Speed, low sustained latency, battery and thermal safety are explicit
acceptance requirements. BANE now has an offline evidence/ranking foundation;
runtime integration remains pending. Shift now has a bounded control and framing
implementation plus authenticated local H2/H3 fixtures, not a shipping engine.

## Dependency/security refresh after exact 61a176b CI

The Kotlin quality repair passed hosted code quality (53172944188). Other
workflows exposed new December 2026 advisories and the newer Gradle version,
not a failure of the local 154 JVM tests. Native host (both push and PR),
offline factory, and Rust Android passed; full test workflow failed at
Android lint on its Gradle version rule, Rust policy failed on three serde_json
advisories and yanked serde releases, and both Go candidate engines failed
fresh OSV checks. Unsigned iOS workflow remained in progress at the check.

- Rust lock updated only serde/serde_core/serde_derive 1.0.229 -> 1.0.230 and
  serde_json 1.0.154 -> 1.0.158. New direct minimums exclude vulnerable
  serde_json and the yanked serde version. [RUSTSEC-2026-0649](https://rustsec.org/advisories/RUSTSEC-2026-0649),
  [0650](https://rustsec.org/advisories/RUSTSEC-2026-0650) and
  [0659](https://rustsec.org/advisories/RUSTSEC-2026-0659) are addressed by
  the upstream patch versions. Cargo locked test 31/31 passed twice;
  locked offline Clippy all-targets passed with warnings denied. Hosted
  cargo-deny must still validate the exact new graph.
- Gradle 8.14.9 binary-only SHA-256 obtained from official
  [Gradle checksums](https://gradle.org/release-checksums/) and distribution
  checksum endpoint; existing wrapper JAR is byte-identical to the official
  8.14.9 wrapper hash. Verified downloaded wrapper version exit 0; no
  Android Gradle Plugin or application dependencies changed.
  After moving only the generated Flutter build cache aside and resolving
  the existing locked Dart dependencies, the same checkout via its C: junction
  passed 154/154 Android JVM tests again on Gradle 8.14.9. D: lint initially
  failed on Windows cross-drive plugin paths; C: lint then failed to obtain
  pinned com.android.tools.lint 31.13.2 jars from Google Maven, offline
  and online. No lint suppression, dependency replacement or false lint pass;
  exact hosted lint remains required.
- The native Go candidate refresh uses Go 1.27.5 (verified published Linux
  archive checksum) for the next independent hosted builds. In isolated
  cached module workspaces, Go 1.27.0 resolved chi v5.5.0 and x/net v0.64.0
  plus necessary transitive changes; both go mod verify commands passed.
  Readonly Android package-graph checks gave matching arm64/arm linked
  expected module inventories: tun2socks 23 and sing-box 81 including main.
  New snapshots and explicit CANDIDATE_LOCK.json records bind exact inputs
  and expected module sums without fabricating a prior binary or audit.
  Historical AUDIT.json records remain unchanged; fresh build-info equality
  and fresh full OSV screening (including stdlib) remain mandatory before
  artifacts can be published by CI. Local Windows download of Go 1.27.5
  was blocked (official archive redirect unavailable; authenticated Go
  toolchain module 403), and OSV querybatch returned 403. No local patched
  Go binary, audit success, production binary change or runtime result
  is claimed. Official fixes: [GO-2026-6824](https://pkg.go.dev/vuln/GO-2026-6824),
  [GO-2026-7051](https://pkg.go.dev/vuln/GO-2026-7051),
  [GO-2026-7052](https://pkg.go.dev/vuln/GO-2026-7052),
  [GO-2026-7037](https://pkg.go.dev/vuln/GO-2026-7037),
  [GO-2026-7038](https://pkg.go.dev/vuln/GO-2026-7038),
  [GO-2026-7039](https://pkg.go.dev/vuln/GO-2026-7039),
  [GO-2026-7049](https://pkg.go.dev/vuln/GO-2026-7049).
- 26 targeted Python tests, pinned Ruff and tracked binary/action inventory
  passed. Candidate lock regression refuses identity or snapshot tampering;
  no scanner suppression or dependency override was added.

The BANE plan now also records Smart Handover, fiber/mobile, Google OTP and
Gemini troubleshooting scenarios. These are prospective acceptance gates,
not network measurements or claims of account/service eligibility.

## Hosted dependency gate and BANE evidence foundation

On exact [152ec51](https://github.com/kiacoder/blackout-kit-mobile/commit/152ec51c3e08abfb105700618693edf15fa4c6de), all nine hosted workflows passed at the 2027-01-01 21:30 Tehran check, including Tests (Android lint), Rust Android, native host and code quality.
The four clean Go candidate builds, independent byte comparison, isolated
candidate APK packaging, fresh native advisory report and downloaded APK
audit passed [workflow 53175307295](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53175307295).
Rust dependency policy, workflow security, dependency review, PR OSV and
binary inventory passed [workflow 53175307808](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53175307808);
the full OSV job was skipped on this PR. The [unsigned iOS build](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53175307324) also passed; this is not signed device acceptance.
This qualifies candidate build/security checks, not new default engines,
physical-device traffic or a release.

The initial BANE ledger (lib/services/bane_evidence_ledger.dart) is
pure Dart and deliberately not wired to the production connection flow.
It uses process-local opaque upstream identities and monotonic time,
invalidates outstanding probe tickets on every network activation, separates
seven evidence stages, and never learns from cancelled/unsupported probes.
Known upstream history is limited to four identities, each with 128
candidate records and eight samples per stage; an additional ephemeral
unknown network bucket is never retained across activations. At most eight
outstanding probe tickets (30-second deadline); 12-hour evidence freshness.
The ledger ranks an already-admitted shortlist by prior tunneled success,
reliability, successful sample count and measured median latency, separately
for HTTPS and UDP. No TCP handshake or engine readiness can imply
tunneled success. No identity collection, persistence, network/radio action,
traffic monitoring or background polling is introduced. Real protected
socket binding, per-engine capability checks, smart handover, thermal/data
policy and device acceptance are still gates. Fifteen focused test cases
passed on Windows, and full Flutter regression passed 761/761 with analyzer clean; these are synthetic and do not demonstrate Iranian ISP
reachability or an end-to-end connection.

## Smart Handover policy checkpoint

On exact [b670b33](https://github.com/kiacoder/blackout-kit-mobile/commit/b670b33defd39c138a71ff09db0987801b9999f5), all eight triggered hosted workflows passed: Tests, Go candidates, native host, Rust Android, quality, supply chain, offline factory and unsigned iOS ([build](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53177313128)). The full OSV scheduled job was skipped on the PR. No signed-device qualification.

The Smart Handover decision policy (lib/services/bane_handover_policy.dart)
is a pure, default-off model. It requires explicit trusted target selection,
cellular and metered consent independently, sufficient remaining metered
budget, normal thermal state and a proven protected binding/reconnect or
migration capability. It requires recent, independently attested tunneled
traffic observations on the correct upstream and generation (HTTPS/UDP
separate). Two matching observations at least two seconds apart are
required; to return to Wi-Fi from healthy cellular the sampled healthy
streak must span at least 15 seconds. Unknown/unbound/foreign/stale
evidence cannot prove a usable alternate. Physical loss is separate from
unknown availability. No decision requests direct traffic. Unknown or
failed candidates get a bounded verification proposal, never a switch.
Policy ceilings: four samples/path, 25-second freshness, 64 KiB verification
limit, five-second verification interval, four verification attempts and
two switch attempts per coordinator-managed recovery episode, 30-second
switch cooldown. Busy/thermal/budget/protection uncertainty blocks optional
work. For failed recovery the policy proposes retaining the protected route or a protected
hold, not direct fallback. Eighteen focused synthetic tests passed; full Flutter 779/779 and analyzer clean.

These are decision constraints and conservative initial lab defaults,
not measured device performance, actual byte enforcement or implemented
handover. The coordinator must own monotonic generations, attempt accounting,
actual metered data, thermal signals, per-engine binding/protection checks,
one-shot execution, fresh post-switch validation, cancellation and rollback.
No production call sites, background radio work, settings or device changes.

## Handover execution ownership checkpoint

Exact [e861fed](https://github.com/kiacoder/blackout-kit-mobile/commit/e861fedad99c4b4efa2e4816146cebd2b20080eb) passed all eight triggered hosted workflows including unsigned iOS and native candidate builds. This is not physical-device acceptance.

The process-local BANE handover execution owner
(lib/services/bane_handover_execution.dart) re-evaluates current policy
before issuing an exclusive one-shot grant. It pessimistically reserves
the full bounded 64 KiB allowance per metered attempt and carries attempt
counts, deadlines and cooldowns through failure. Only correctly attested,
fresh, quiesced, protected traffic on the exact intended upstream can commit
a different route epoch; an alternative-only verification cannot change
the application route. No foreign, duplicate, stale or oversized result can
commit. Revocation, loss of capability/protection, cancellation or timeout
holds further grants until an independently verified original-path
restoration and new route epoch are acknowledged. Unexpected epochs and
previous-generation health observations cannot authorize a new switch: sample generation is the current route epoch, distinct from the VPN owner session.
Unused reservation is refunded only after a valid bounded completion;
failure/uncertainty retains the full charge. A separately authorized and
budgeted restoration is required; this owner cannot perform rollback itself.
Seventeen focused synthetic tests passed; full Flutter 796/796 and analyzer clean.

This is a pure execution ownership contract, not a device VPN executor.
A host must enforce the byte cap on actual protected network traffic, check
permissions and binding immediately before I/O, cancel/drain workers,
keep the real TUN and kill switch in force, and independently attest actual
route/traffic/protection and cleanup. No production caller, socket binding,
network change, or automatic recovery has been enabled.

## Android candidate pre-connect binding boundary

On exact f663087 five of eight hosted workflows have passed at the
22:08 Tehran check (native host, quality, Rust Android, supply chain,
offline factory). Tests, Go candidate builds and unsigned iOS are still
running; the next push is held until that checkpoint resolves.

The Android implementation now contains a private, opt-in fixed-network
socket binding gate and actual Android adapter. It duplicates a borrowed
engine descriptor, protects the duplicate through VpnService, binds that
same socket to the selected Network with Network.bindSocket(FileDescriptor),
closes only the duplicate, and rechecks the local owner lease and network
eligibility throughout, including after cleanup. Unknown, missing, restricted,
VPN or mismatched/ambiguous physical transports are refused. Cellular
always requires separate cellular and metered consent even when reported
unmetered; unknown cost must not be represented as free. No process-wide
binding, default-network fallback, radio request or unprotected retry.
Native OpenVPN's existing pre-connect protection callback can use this
optional gate; cancel and worker teardown close it. Normal callers pass no
gate and retain the original protection behavior. The private bound-profile
admission also requires canonical IPv4 literal remotes, refuses hostname
bootstrap/IPv6 literals/ambiguous numeric forms and endpoint floating,
and preserves exact server certificate identity verification. Bound IPv6
and authenticated DNS bootstrap are separate future acceptance work, not
removed from the normal profile path.

Local Windows Android debug JVM gate passed **173/173 tests**, 29 suites,
zero failures/errors/skips; includes 13 binding lifecycle/failure tests,
4 capability/consent tests, and 2 new bound-profile admission tests.
Debug AndroidTest Java compilation passed; full pinned ktlint and Detekt
passed after splitting test cases rather than suppressing rules. Android
narrow API source-list gate updated to include both new classes.
No physical device test, APK installation, live connection or actual
Network.bindSocket execution was performed. The default service still
constructs the backend without this gate. Do not advertise handover or
claim leak prevention from local callback success; actual socket/DNS
coverage, device proof, TUN continuity and metadata publication remain
release blockers.

## Blackout Shift v1 offline control prototype

All eight hosted workflows on exact f663087 subsequently passed, including
Tests [53180844196](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53180844196),
Go candidate builds [53180844273](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53180844273)
and unsigned iOS [53180844178](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/53180844178).
The previously held Android socket-binding commit d8e226b was then pushed
as a normal fast-forward to the draft release branch; its own CI is separate.

Blackout Shift now has its first independent Rust control protocol
implementation and [wire contract](docs/BLACKOUT_SHIFT_V1.md). Fixed 40-byte
HELLO and 54-byte ACCEPT bodies; standard authenticated TLS/HTTP carriers
are host prerequisites, not implemented by the codec. The request nonce and
relay session identifier use the existing ring secure RNG, required and
optional capability masks negotiate TCP CONNECT, CONNECT-UDP, CONNECT-IP
and optional independently negotiated HTTP/3 Datagrams. Wrong channel,
response nonce, unavailable required features, unrequested flags, excess
payload ceilings, malformed lengths, unknown versions/bits, early data and
non-attested channel admission are rejected. One-shot client completion and
relay request consumption reject re-use within the same connection; no
cross-connection resume or data path exists. No new dependency or lockfile.

14/14 targeted Shift tests and full locked offline Rust **45/45** passed on
Windows; 24,064 single-byte mutation cases and 256 capability-mask pairs
are included in the test cases, alongside exact golden wire bodies and
channel/replay/downgrade failures. Locked offline Clippy all-targets with
warnings denied and explicit rustfmt checks passed; CI formatting input
now includes both Shift source files. No listeners, HTTP/TLS handshake,
Android integration, actual CONNECT traffic or relay deployment in this
commit. Next is a cooperating, authenticated transport adapter in a local
controlled fixture, not promotion of this control codec as a VPN engine.

## Shift authenticated HTTP/2 loopback fixture

At the 22:27 Tehran check on exact d8e226b, eight of nine hosted workflows
passed, including both native host jobs, Tests and patched Go candidates.
Unsigned iOS 53182723757 was still queued; the already committed Shift
control change and this independent fixture remain local until that gate.

Shift now exercises the real standard HTTP/2 control exchange through
mutually authenticated rustls TLS 1.3 over a private ephemeral loopback TCP
connection, and through an in-memory duplex stream. The test-only relay
requires the exact provisioned client certificate in addition to normal
chain verification; the client checks the server CA and DNS SAN, real h2
ALPN and TLS 1.3. Fresh temporary keys; no early data or resumed connection.
Bounded 40/54-byte HTTP bodies, split DATA frames, precise request/response
headers and exact protocol negotiation. Negative tests include wrong server
identity/root/ALPN, TLS 1.2, missing or wrong client identity, malformed
requests, lengths, trailers and required unsupported transport features.
The initial TCP ConnectionAborted and duplex BrokenPipe during driver
teardown were reproduced and resolved by retaining both underlying I/O
owners until the two TLS/H2 drivers complete; failed endpoints are dropped
immediately to avoid a peer wait. Both positive tests now require clean
shutdown and assert no retained owners. No error acceptance/suppression.

Six focused fixture tests passed 10 consecutive runs (60/60), full locked
offline Rust 51/51, Clippy all-targets with warnings denied and explicit
rustfmt passed. The four exact dev-only crates add 35 lock records (including
optional transitive records), no old version changes and none of those new
packages occurs in the normal/build dependency tree. GitHub advisory query
returned no matches for exact new versions; direct OSV returned 403, local
cargo-deny absent. Full hosted Rust dependency policy and PR scan still
mandatory. Documentation: [Shift v1](docs/BLACKOUT_SHIFT_V1.md).
No production HTTP/TLS adapter, CONNECT forwarding, QUIC/H3, deployed
relay, VPN socket protection or site/ISP claim. The fixture is test-only,
authorized loopback and in-memory, with no external traffic.

## Shift first bounded authenticated TCP data path

Android binder exact d8e226b CI eight of nine workflows passed. The ninth
(unsigned iOS 53182723757) was marked failed after 15 minutes queued;
its only job was cancelled before any step. GitHub's annotation states
the hosted runner was not acquired and macOS ARM64 capacity is constrained.
Retried failed jobs of that exact run; it is queued again, no payment,
runner substitution, skipped build or false pass. The Shift commits remain
local pending exact CI.

The private Shift H2 data fixture now performs actual HTTP/2 CONNECT after
mutually authenticated TLS 1.3/control negotiation on the same connection.
A host-owned one-shot grant permits precisely one separately created
ephemeral loopback echo socket and TCP capability; no arbitrary authority,
DNS, bearer session IDs or general-purpose proxy. Concurrent forwarding,
1024-byte chunks, 4096-byte initial H2 windows and explicit flow-control
reservation/release, 64 KiB cap each direction, bounded teardown and
half-close. The positive case transfers 65,536 exact bytes each direction.
Premature CONNECT, wrong authority and missing negotiated capability make
zero dials; 65,537-byte input fails closed with no more than 65,536 bytes
forwarded. Repeated grant refusal/reuse tests included. Four focused TCP
tests 40/40 over ten consecutive runs; full locked offline Rust 55/55,
Clippy all-targets -D warnings and explicit rustfmt passed. No new Cargo
dependency/lock changes. [Shift v1 model and fixture](docs/BLACKOUT_SHIFT_V1.md).

This qualifies the real authenticated local TCP path only. No CONNECT-UDP,
CONNECT-IP, QUIC/H3, Android application/TUN integration, actual protected
route, real service access or device power/throughput qualification.

## Shift bounded CONNECT-UDP capsule path

At the 22:39 Tehran check, Android binder d8e226b remains 8/9 hosted
workflows passed; the exact iOS runner retry 53182723757 attempt 2 is queued
(no code failure, no reroute or bypass). Verified Shift commits remain local.

The authenticated TLS 1.3/H2 fixture now sends actual UDP datagrams through
standard extended CONNECT-UDP and DATAGRAM Capsules, with actual acknowledged
extended CONNECT setting, Capsule-Protocol header, exact host-owned numeric
loopback target and same-channel Shift CONNECT-UDP negotiation. Standard
variable-length integers, incremental bounded capsule decoding, unknown
capsule/context handling and no peer-selected destination. The real echo
verified eight datagrams, including empty payload, totaling 3294 exact
bytes per direction. Separate 1200-byte datagram, 32-datagram, 16 KiB
per-direction payload and 48-capsule limits; one-second lab timeout no
retry. Wrong path/protocol/header, missing setting/capability make zero
socket opens; oversized/truncated bodies, 1 GiB declared body, unknown
capsule flood and independent count/byte overflow cannot forward outside
budget. No response is falsely reported successful from the drop fixture.
An initial local refusal stall was corrected by dropping the refused
HTTP/2 driver rather than waiting for an unissued stream.

Seven focused UDP tests passed ten consecutive runs (70/70); full locked
offline Rust 62/62, Clippy all-targets -D warnings and explicit rustfmt
passed. No additional dependency or lock changes; source formatting CI
includes the UDP fixture. See [Shift protocol and evidence](docs/BLACKOUT_SHIFT_V1.md).
No H3 unreliable datagrams, CONNECT-IP, PMTU/DF qualification, external
traffic, app/device installation or digital censorship/service-eligibility
claim. UDP fixture is test-only, with a strictly local echo responder.

## Shift bounded dual-stack CONNECT-IP fixture

At the 22:45 Tehran check, Android binder d8e226b remains eight of nine
hosted workflows passed. The exact unsigned iOS attempt 2 is still queued,
no code step has begun. No later commit was pushed past that acceptance
boundary.

The private TLS1.3/H2 CONNECT-IP fixture now carries complete IPv4 and
IPv6 UDP/IP packets in RFC 9484 context-0 DATAGRAM Capsules on the same
authenticated channel, with exact extended CONNECT origin/protocol/scope
and out-of-band synthetic static addresses. The relay validates exact
IP/UDP lengths, checksums, source/destination and ports, refuses fragments,
IPv4 options, IPv6 extensions, invalid hop limit, malformed or unapproved
packets, decrements hop count and recomputes IPv4 checksum. A separate
one-slot in-memory virtual peer receives packets, validates routing,
generates a reversed UDP reply and the relay checks/decrements its hop
count before forwarding. This is synthetic packet transport, not OS IP
forwarding. Eight raw packets totaling 5514 bytes each way, covers both
families, empty/small payloads and 1280/1400-byte complete IP packets.
5514 truncated-prefix parser cases; unauthorized route, protocol,
capability, corrupt IPv4/IPv6 checksums, wrong addressing/ports, fragments,
extension headers, trailing bytes, expired hops and oversized packet
cases never reach the virtual peer. Independent 32-packet and 16 KiB
packet-byte bounds, 1400-byte max packet; existing UDP bound remains
1200 bytes after shared decoder refactor.

Five focused IP tests passed 10 runs consecutively (50/50); full locked
offline Rust 67/67, Clippy all-targets -D warnings and explicit rustfmt
passed. No new dependency/lock change. The [Shift v1 contract](docs/BLACKOUT_SHIFT_V1.md)
records scope. CONNECT-IP dynamic assignment and route advertisements,
general protocol forwarding, HTTP/3, actual protected TUN/IPv6/DNS route,
real device power and performance, and production relay acceptance remain
open. No device, kernel route or live connection was modified.

## Shift real HTTP/3 and QUIC DATAGRAM fixture

Android binder d8e226b remains eight of nine hosted workflows passed.
The second exact macOS attempt 53182723757 was again marked failed after
15 minutes queued; job 164696453970 was cancelled before any build step,
with the hosted runner not acquired / ARM64 capacity annotation. No code
failure was observed for iOS, but it is not green; no gate was skipped,
no paid runner used and no third retry started. Shift commits remain local
pending the existing staged-push gate.

The actual private HTTP/3 over QUIC lab now runs mutual TLS1.3 with
temporary CA/leaf certificates, exact enrolled client identity, standard
server CA/SAN verification, actual h3 ALPN, no 0-RTT or session resume.
A real H3 control POST negotiates Shift. Both endpoints require actual
decoded H3_DATAGRAM and extended CONNECT settings AND negotiated QUIC
datagram availability before advertising unreliable HTTP/3 Datagrams.
An authenticated same-connection CONNECT-UDP request binds only the
host-owned ephemeral loopback UDP echo socket; RFC 9297 quarter-stream ID
and RFC 9298 context zero are carried on actual QUIC DATAGRAM frames,
not reliable H2/H3 stream capsules. Five datagrams, 0/1/64/512/1000 bytes,
1577 bytes each direction, exact binary echo. Socket/stream/context/size
bounds enforced. Unresponsive echo is observed once then fails without
retry. Wrong client certificate, server root/name, ALPN, wrong authority,
missing H3 or QUIC DATAGRAM support are rejected; zero unauthorized dials.
Positive exchange requires H3_NO_ERROR and bounded endpoint idleness.
No public relay, external traffic, OS VPN or device setting changes.

Six H3 fixture tests passed ten consecutive runs (60/60); full locked
offline Rust 73/73. Corrected one Clippy owned URI comparison finding then
all-targets -D warnings, full 73/73 and rustfmt passed again. The exact
test-only h3 0.0.9, h3-quinn 0.0.12 and h3-datagram 0.0.3 are official
MIT crates, five added lock records, all previous versions unchanged,
no new normal/build packages. Existing Quinn 0.11.12 unchanged. GitHub
advisory query for all five exact versions no matches; local OSV 403,
hosted policy still mandatory. [Shift v1 evidence](docs/BLACKOUT_SHIFT_V1.md).
This is authenticated local H3 control and UDP datagram proof, not
production proxy runtime, H3 IP/TCP data-plane qualification, real QUIC
loss/migration tests, device security/thermal/performance or external
reachability. All release gates remain intact.

## Shift shared capsule codec and draft CI

Maintainer approved publishing the six locally verified Shift commits to the
existing draft PR #29 despite the previous macOS runner acquisition failure.
The exact pushed tip e0c432b was verified on the remote draft. The new hosted
iOS run 53188035279 acquired a macOS runner (job 164706733474) and began
setup and checkout; the unsigned iOS build is not yet complete. At this
checkpoint supply chain, quality, offline factory, native host PR and Rust
Android checks passed; Tests and native Go candidates were still running.
No release requirement was waived, no merge or release performed.

The transport-neutral Rust capsule codec now lives in normal source rather
than duplicated fixture code. Caller-provided output storage, borrowed
decoded payloads, checked QUIC varints, type-0/context-0 encoding and strict
header/body admission avoid heap allocation in the codec itself. The same
parser is exercised by the real H2 TCP/TLS UDP and IPv4/v6 fixtures and H3
context decoding; existing fixture limits, authorization and transport
deadlines remain intact. Truncated/oversized bodies, invalid sequencing,
and exhausted capsule budgets poison the state. Unknown capsules consume
budget, unknown contexts never become payloads. All four legal QUIC varint
widths accepted. Five new tests cover all 16,384 small varint values and
boundary values, no partial writes, maximum 4096-byte payload and lifecycle
failures. Full Rust 78/78, Shift 47/47 in three consecutive runs (141/141),
Clippy all-targets -D warnings and formatting pass. No dependency changes.
See [Shift v1](docs/BLACKOUT_SHIFT_V1.md). No runtime engine or device routing
is enabled; speed, mobile battery and field reachability remain unmeasured.

## Shift authenticated stream resource admission

The exact published draft e0c432b now has seven of eight visible hosted
workflows successful (supply chain, code quality, factory, native host PR,
Rust Android, Tests and patched Go). iOS 53188035279 passed Dart analyze
and tests and started the Libbox.xcframework step; full build still pending.

The normal-source Rust resources.rs gate binds uniquely generated
process-local stream leases to a negotiated authenticated channel and
host-observed HTTP request stream ID. Fixed 32 lifetime slots, configurable
active/total caps, tombstones until session end, per-stream and per-session
record/byte quotas in each direction and a monotonic deadline. O(1) checked
lease lookup and bounded stream-open scan; no per-record heap allocation.
Negotiated feature/record ceiling enforced; no silent DATAGRAM-to-capsule
fallback. Foreign or stale stream handles fail, empty UDP consumes one
record, overflow/expiry/clock regression or shutdown fail closed.

Both peers now exercise this gate over real H3/QUIC CONNECT-UDP: actual
request stream ID, relay admission before dialing the authorized loopback
target, charge before send or delivery, exact receipts and closed stream
on success. Independent client and relay budget reductions to four
records each block packet five before it reaches the UDP target. Full
locked offline Rust 84/84; seven H3 tests repeated five times (35/35);
five resource unit tests and Clippy all-targets -D warnings passed.
No new dependency, production engine, mobile socket route or external relay.
The host still owns TLS, actual control/data request identity, destination
authorization, deadline and physical socket cancellation. Device and
performance acceptance remains pending.

## Shift control stream isolation and real H2 resource checks

The gate now requires the actual authenticated control request stream ID
at construction, validates its carrier-specific shape, and forbids that
ID from ever becoming a data flow. Both H2 and H3 fixtures record the
real ID from the HTTP library, not a constant or peer-provided string.
H2 CONNECT-UDP uses the same gate as H3: relay authorization and admission
before the exact loopback target dial, directional payload reservation
before send or delivery, normal 32-record/16KiB caps, existing 1200-byte
UDP and capsule parser bounds intact. Actual eight-packet/3294-byte
each-direction receipts match the common gate. Count and byte stress
fixtures still deliberately exercise relay refusal; a new four-record
client limit rejects packet five before it reaches the target (four
packets, 128 bytes). No changes to existing TLS trust, routing or devices.

Full locked offline Rust 85/85 and Clippy all-targets -D warnings passed.
Eight H2 UDP tests five repeats (40/40), seven H3 tests three repeats
(21/21), five resource tests pass. No dependency changes. Exact prior
draft e0c432b iOS native Libbox framework and Swift typecheck passed;
unsigned device build in progress, no iOS success claim or release.

## Shift H2 TCP and IP admission; iOS CI recovered

Exact draft e0c432b completed all eight applicable hosted checks, including
the unsigned iOS build 53188035279. Normal fast-forward advanced draft PR
#29 only to verified shared codec 4ee508e. Its five hosted checks passed
at the latest check (supply, factory, host, quality, Rust Android); Go,
Tests and iOS still running. No merge, release, or signed-device claim.

The shared resource gate now also covers real authenticated H2 TCP CONNECT
and the static dual-stack CONNECT-IP fixture. Both retain actual control
and data stream IDs and independent destination/route validation. The TCP
fixture admits both directions via one owner, without holding a budget
borrow across an I/O await. It preserves the 64KiB per-direction payload,
1024-byte chunks, H2 flow control and half-close. An explicit adversarial
client's 65,537th byte is refused by relay; separate client 4KiB budget
refuses before excess send. Negative paths preserve actual independently
observed target reads even if the echo write resets when cancelled.

A first repeated run reproduced a target connection-reset receipt; a later
repeat exposed an H2 driver-close timeout. The negative receipt now checks
independent target byte count even when the socket resets, rejects unknown
I/O failures, and never classifies cancellation as a successful echo. The
client returns an H2 driver error before awaiting further stream progress.
After correction, 30 TCP repeats (150/150) and 10 IP repeats (60/60) passed.
Full locked offline Rust 87/87 and Clippy all-targets -D warnings passed.

IP retains 32 packets/16KiB per direction, 1400-byte packet cap, checksum,
address, port and hop validation; same eight IPv4/v6 packets/5514 bytes per
direction exact. Peer count/byte refusal and separate four-record client
budget verified (four packets/154 bytes reached virtual endpoint). No
TUN, raw sockets, general routing, external target or runtime promotion.

## Shift reliable HTTP/3 CONNECT TCP

The real QUIC/TLS1.3 mutual-authenticated H3 fixture now also opens a
separate standard authority-form CONNECT TCP request after the control
POST on the same connection, limited to one host-owned numeric loopback
TCP echo socket. Actual H3 settings decoded, exact server validation and
enrolled client identity retained, 0-RTT/resumption disabled. No extended
CONNECT or unreliable datagrams required for this TCP path. Shared session
gate excludes the actual control request ID, validates the data stream
and budgets both directions before forwarding. Client and relay each use
1024-byte application chunks and 4096-byte QUIC per-stream receive window,
with concurrent half-close, finite connection/stream bounds and no
unbounded queue. Exact 65,536 bytes each way and clean H3_NO_ERROR.

CONNECT before control, wrong authority and missing capability refuse with
zero TCP dials. Client 4KiB and adversarial relay 64KiB caps each reject
excess traffic before queueing/delivery; independent target read receipts
verify caps even on explicit cancellation. Three H3 TCP tests passed 20
consecutive runs (60/60), full locked offline Rust 90/90, Clippy all-targets
-D warnings and rustfmt pass. No dependency changes. This is local H3 TCP
proof, not deployed mobile VPN or measured throughput/thermal evidence.
Exact 4ee508e draft CI six of eight succeeded, native Go/iOS still running
when checked. No additional push, merge or release.

## Shift guarded host socket owner

Exact draft 4ee508e completed all eight hosted checks including unsigned
iOS 53190446951. Draft advanced by normal fast-forward to resource
admission commit 5a54d5e; fresh factory, native host, supply, quality and
Rust Android checks passed, Go/Tests pending and iOS queued when checked.
No release or merge.

The normal-source Shift host.rs adapter introduces a trusted platform
socket binder contract and one-way route authority/permit. Numeric
enrolled endpoint, opaque host route generation, finite monotonic expiry;
reject unspecified/multicast/broadcast addresses, invalid port/lifetime,
and invalid connection timeout. Actual Tokio TCP socket is created first,
then the platform must protect and bind the original unconnected socket,
then authorization is rechecked before the exact numeric connect. No DNS
or direct fallback. Kernel peer address is checked. A closed watch channel
revokes all permit clones, dropping the pending connection or scoped
session future; expiry is a monotonic timer, not a periodic probe. Binder
must be trusted, and connection owner must retain all I/O within its scope,
without returning a socket or spawning detached ownership.

Six host tests on actual loopback cover pre-connect bind/source identity,
denial before any target dial, revival refusal, revocation during binding,
active session revocation/expiry with target EOF, and expired/dropped
authority. Ten consecutive runs (60/60); full locked offline Rust 96/96,
Clippy all-targets -D warnings and rustfmt pass. No added dependencies.
The test binder only demonstrates actual local bind/ownership; Android
VpnService.protect plus Network.bindSocket is not implemented in this
Rust adapter yet. No mobile route changed, no live tunnel or release
promotion. Next connection owner is authenticated TLS/H2 transport.

## Shift opt-in authenticated host control

Exact draft 5a54d5e completed all eight applicable hosted checks, including
iOS 53192173706 and Go 53192173513. The new development work stays private
and default-off; no app/JNI/OutboundConfig capability change.

Rust feature shift-private-h2 now supplies a normal-source authenticated
control exchange inside the revocable host socket owner. It checks the
enrolled literal socket endpoint against the route permit, builds TLS1.3
from the host-provisioned CA, DNS SAN, exact relay leaf and client leaf/key,
delegates CA/name and signature checks to standard WebPKI while enforcing
the enrolled leaf during server certificate verification. Client certificate
selection is observed; a server not requesting it is refused before H2.
No system trust fallback, 0-RTT or resumption. Only the TCP control feature
is requested. Actual H2 request ID, exact header and 54-byte response,
same-channel nonce and selected limits verified. All I/O and driver remain
inside the route scope, no detached task. Proof is closed, not a reusable
connection or data-plane claim. Route revocation during blocked control
cancels the connection.

Five real loopback tests, including CA/name/pin/client identity/ALPN refusal,
missing client-cert request, malformed nonce/oversize response, endpoint
mismatch and live revocation. Fifteen final repeats (75/75). Default Rust
96/96; opt-in Rust 101/101; both Clippy all-targets -D warnings and rustfmt
pass. Optional exact existing versions h2 0.4.21, http 1.6.0 and
tokio-rustls 0.26.6 use existing lock; default normal/build package graph
unchanged, feature adds ten previously locked unique packages. GitHub
public advisory lookup returned zero matches for their exact versions;
hosted supply-chain checks remain required. No external relay or Android
binding change. Next: same scoped host connection TCP data operation and
real Android platform binder.

## Shift guarded H2 TCP host data path

The default-off shift-private-h2 feature now transfers actual TCP payload
after authenticated control on that same revocable protected-relay scope.
A trusted host grants one exact numeric CONNECT target, separately from
the enrolled relay; relay must independently authorize it. The host owns
one local duplex endpoint. Actual control/data stream IDs, one-shot gate,
bounded per-direction byte/record budget, 1024-byte chunks, H2 flow
control and half-close. No DNS, default/direct fallback, detached driver,
returned live socket or app configuration. A successful receipt includes
local sent/received bytes, not general remote delivery certification.
Expired/revoked route cancels the same connection and transfer future.

Real mutual-TLS/H2 independent loopback relay and TCP target tests prove
65,536 byte-exact bidirectional transfer from a local duplex source with
distinct stream IDs and actual target receipt. Wrong CONNECT authority
is denied before target dial; a 4KiB client budget blocks excess target
delivery, and active route revocation after one byte closes the scoped
transport. Eight host tests repeated 20 times (160/160), full opt-in Rust
104/104, default 96/96, both Clippy all-targets -D warnings and rustfmt
passed. No extra dependency/lock change or Android app promotion. Exact
draft ff1e47a five of eight hosted green: Tests/Go still running, iOS
queued when checked.

## Shift Android route binder bridge (2027-01-02)

The private opt-in native Android adapter now passes the exact original
unconnected TCP descriptor, route generation, numeric endpoint bytes and
port through a stable JNI callback into the existing BANE socket-binding
gate. That gate duplicates only the descriptor, requires VpnService.protect
AND Network.bindSocket on the selected network, verifies current eligibility
around operations and closes only the duplicate. Callback rejects wrong
generation/address/port and revoked owner. Any JNI exception or false result
fails closed; no default-network fallback. No JNI registration call starts
a connection, and no production VpnService/Flutter caller is enabled.

Native route registry admits at most eight active slots, positive monotonic
opaque handles (not native pointers), one active owner per generation;
expiry prunes stale entries and revoke closes every acquired permit.
Kotlin close invalidates callback admission before native revocation;
unconfirmed native revoke is reported, gate closes even on failure. Actual
platform host must close the binding on network loss or service teardown.

ARM64 Android target cargo check with the opt-in feature and NDK 28 passed.
Kotlin compiled, Java class descriptors verified (registerRoute
(Lcom/blackoutkit/vpn/ShiftRouteBinding;J[BIJ)J, revokeRoute (J)Z,
protectAndBind (IJ[BI)Z), and R8 keep rules included. Final full Android
JVM 180 tests/30 suites, zero failures/errors/skips (7 new), AndroidTest
Java compile, hash-pinned ktlint and strict Detekt clean. Initial Java25
Gradle error resolved with existing JDK17; no dependency upgrades.
Default Rust100/100, opt-in108/108, both Clippy all-targets -D warnings;
four final registry tests pass. No APK/device installation, native shared
library link execution or Android physical socket proof yet. Separate
CI opt-in Android cross-check added for ARM64 and ARM32. Exact ff1e47a
seven hosted checks green; iOS runner still queued at last check.

## Linked Android ARM64 Shift binding probe (2027-01-02)

Draft ff1e47a passed all eight hosted workflows after the infrastructure-only
macOS runner failure retry (iOS 53194126261 attempt 2). The next verified
TCP/IP resource commit 2065e8f was fast-forwarded to open draft PR #29.
Fresh CI pending. No merge/release.

Actual NDK28 Android ARM64 debug link of shift-private-h2 produced
an ELF64 AArch64 shared library, 62,739,176 bytes, SHA256
89754925976db42bf4f179a75e60650e2e84125fc05ff1823b4cc9394ad4bfa6.
Dynamic symbols include exact ShiftRouteNative registerRoute/revokeRoute
plus all six existing BlackoutCoreEngine JNI exports. Separate additional
default-off shift-private-probe feature links a no-connect diagnostic
probeBinding (actual unconnected socket, borrowed FD callback, original
still valid, then close). Probe-only symbol is absent from the ordinary
opt-in binder artifact. No production library overwritten.

The isolated ARM64 debug APK/test runner is built locally using an explicit
enableShiftBindingProbe flag and separately named staged alias. Source ELF,
exact three JNI exports and SHA256 verified; release dry-run with this flag
refused during configuration. Staged and packaged library 63,209,016 bytes
exact SHA256 a787f1bce16130b55432566bcbed7d5b450ae7e3c6db9f4bccce26edf587339c.
App APK package com.blackoutkit.vpn.shiftbindingtest, ARM64 only,
157,589,957 bytes SHA256
262cc0f63b27db77c62a5f5a6b450040a32ef892272139cb513428e768f4f296;
test APK 75,148 bytes SHA256
fd18409760f39034950f01a91e6ab5add0c7e6ad251948f01aac6a165fcd4145,
runner com.blackoutkit.vpn.ShiftBindingAcceptance targets that isolated app.
Both actually packaged, not installed or launched. Test source performs
real JNI/PFD socket duplication and simulated protect/bind decisions with
refusal and revocation checks. No VpnService consent, TUN, connection or
live network test. Actual Android protect/bind on a selected physical
network still needs controlled device acceptance. Two Python staging tests,
Ruff and Kotlin lint/Detekt passed. Probe-feature host Rust 108/108 and
Clippy all-targets -D warnings passed.

Historical checkpoints follow.

# Current status — 2026-12-02

## v1.20.0 development checkpoint

The published release remains v1.19.4. Development PR #29, branch
`release/v1.20.0-blackout-expansion`, includes a private dual-engine Android
candidate with OpenVPN and Mihomo direct TUN, not enabled in the public release.

- Maintainer reported successful use of the ARM64 private APK from source
  `77c9c46` on a Redmi 13 on 2026-12-02. APK SHA-256:
  `eceede9bcf321fec2b59959c32ef1058e4f4363fa1a939106bed5fb57b04eff5`.
  This is a general manual success report, not a recorded per-profile,
  leak, recovery or quantified performance acceptance matrix.
- Latest verified local suites for that checkpoint: Flutter 724/724,
  Android JVM 139/139, Rust host 27/27, focused fixture/packaging 46/46.
  These were separate runs. Both ARM ABI test artifacts passed signature,
  pinned-engine and size-budget checks.
- Hosted Android narrow source compilation initially failed after the push
  because its explicit source list omitted MihomoJsonEncoding. Fixed in
  `c3ad504`; both subsequent native host jobs, factory checks and unsigned iOS build passed. Fresh local checks at `f5f1198`: Flutter 724/724, Android JVM 141/141. `2db536a` expanded stacked-PR triggers to include full tests, quality, supply-chain and Rust/native build gates; these expanded hosted results are not yet all confirmed.
- Authenticated v3 vault remains experimental; production migration, fresh
  hash-bound scans, external audit, complete native device matrix and
  independent reproducibility remain release gates.
- Host library filtering and persistence benchmarks have measured improvements;
  Android full runtime resource, frame timing, throughput, battery and thermal
  acceptance remain open. No v1.20.0 stable release or Rust core promotion.

See [engineering acceptance](docs/ENGINEERING_ACCEPTANCE.md),
[engine acceptance](docs/OPENVPN_MIHOMO_ACCEPTANCE.md) and
[release plan](docs/V1_20_0_PLAN.md) for detailed limitations.

## Published baseline — 2026-11-27

Published [v1.19.4](https://github.com/kiacoder/blackout-kit-mobile/releases/tag/v1.19.4) (2026-11-27, source 43c6d91; app version 1.19.4+2064). Signed Android ARM64, ARMv7 and universal APKs and an unsigned iOS IPA are available. All six tagged workflows passed, including [release build and security evidence](https://github.com/kiacoder/blackout-kit-mobile/actions/runs/45970154024). Nine main workflows passed at the same commit, including code quality, supply chain and unsigned iOS build.

- Shipping Android: Xray and sing-box paths; only earlier Xray hardware traffic evidence is recorded. Native WireGuard/AmneziaWG, Mihomo and independent Rust core remain experimental; OpenVPN is configuration-only.
- Vault: fail-closed migration and key recovery; Hive AES-CBC remains in production. Authenticated v3 storage experiments are not activated. Local checkpoint 0e1208d passed strict analysis and 636 Dart tests.
- Updates: pinned signing identity, APK checksums, package/version checks and user-confirmed PackageInstaller sessions. Physical update, interrupted storage recovery and network handover acceptance for v1.19.4 remain outstanding.
- Attached evidence: pinned release signer, APK inventory, SBOM and checksums; ClamAV zero detections in three APKs; VirusTotal unknown-file for all three hashes; MobSF universal APK 55/100, 2 high, 9 warnings, 1 info. High findings are Android 7 compatibility and CBC. Scanner results are not a malware-free guarantee; independent audit, reproducibility and performance acceptance remain open.
- [Release history](docs/RELEASE_HISTORY.md) | [Engine support](ENGINE_SUPPORT.md) | [Testing](TESTING.md) | [Security](SECURITY.md) | [Engineering acceptance](docs/ENGINEERING_ACCEPTANCE.md).

The following original 2026-11-16 milestones are historical, not the current release status.

# Current status — milestone 2, 2026-11-16

> **Local-only access confirmed — still 26%:** no external build/device environment
> available. Native runtime parser/routing validation hardened; 24 parser,
> 17 standalone JUnit, 13 ownership, 30 host, 33 Python checks pass and the
> Android API compile check passes. **No Flutter/Gradle/APK or Android runtime
> result.** [Current continuation](docs/NATIVE_FD_OWNERSHIP_FIX.md#local-only-continuation-after-access-clarification).

> **Native FD error-path fix — still 26%:** reproduced the old Go finalizer
> closing a recycled FD in both engines; patched constructor/bridge ownership
> together. Each engine passes 20 ownership stress tests; expanded core suites
> AWG 35 pass/2 skip and WG 30 pass/1 skip now include TUN tests. Four native
> artifacts rebuilt/staged; both Linux TUN suites pass. **No APK/device result.**
> [Cause and evidence](docs/NATIVE_FD_OWNERSHIP_FIX.md).

> **Native liveness continuation — still 26%:** secret-free device-closure JNI
> monitoring added to the gated WG/AWG service path. Four native artifacts
> rebuilt with seven exports each. 13 ownership checks, 12 standalone JUnit,
> 30 host, 15 parser and 33 Python checks pass. AWG core 26 pass/2 skip;
> WG 21 pass/1 skip; each passes ten Linux TUN checks. Gradle archive download
> blocked by redirect host; Flutter/Dart still missing. **No APK/Android runtime
> claim.** [Latest evidence](docs/NATIVE_LIVENESS_PROGRESS.md).

> **Native Android source integration — still 26%:** WG/AWG service and Flutter
> channel wiring now exists behind a default-off private debug flag. Both engines
> rebuilt with separate SONAMEs, four artifacts staged; API compile check passes.
> 10 ownership + 15 parser + 30 host + 33 Python + 7 standalone JUnit checks pass.
> AWG core 25 pass/2 skip; WG 20 pass/1 skip; each has ten Linux TUN checks passed.
> Recovered API34/build-tools mirror layout. **No Flutter build, APK or Android
> runtime verification.** [Current evidence and gates](docs/NATIVE_ANDROID_INTEGRATION.md).

> **AWG timeout update — still 26%:** deterministically reproduced stale S4
> across the first blocking TUN read; source fix now applied by native build/test
> scripts. Patched full race suite: 24 top-level passes, two skips; stress: 40/40.
> AWG and WG each pass ten Linux kernel-TUN checks. Hardened JNI compiles for
> both ARM ABIs/API24. Parser: 15 JVM checks. **Not wired into the app; no APK or
> Android device test.** [Cause, evidence and remaining gates](docs/AWG_TIMEOUT_FIX.md).

> **Earlier native-build checkpoint (superseded above) — 26%:** full development JDK/NDK recovered;
> fdlauncher and official AWG/WG JNI libraries compile for ARM64/ARM32 at API24.
> Both cores passed isolated Linux kernel-TUN TCP/DNS/restart/outage checks.
> **AWG has an unresolved intermittent race-enabled packet-test timeout.**
> Seven real JUnit tests also pass. No Flutter/Gradle build, APK or Android device test.
> [Build instructions, exact results and blockers](docs/NATIVE_BUILD_PROGRESS.md).


> **2026-11-16 continuation update (supersedes older evidence below):** overall ~26%.
> Latest preservation/security/build review: [review](docs/CONTINUATION_REVIEW.md).
> Official-release-hash-verified Mihomo Linux core: **11 integration tests passed**.
> **30 JVM host tests / 33 Python tests passed (29 factory + 4 artifact checks); eleven-file Android API check passed, including VpnPlugin against official Flutter Java declarations.**
> Android ARM64 candidate verified but API34-targeted, NOT packaged/device-tested.
> Mihomo remains disabled by default; no APK/full Flutter build or server deployment.
> See [detailed evidence and limitations](docs/MIHOMO_CORE_PROGRESS.md).


**Partial mission (~22%), not a finished multi-engine product.** No new working VPN
engine, signed APK, Android device test or server deployment is claimed.

## New implementation after milestone 1
* Shared native CLI contracts and bounded installed-engine checker; no raw diagnostic
  capture, unbounded readText or common-pool output reader.
* Experimental Mihomo Android adapter: app YAML/JSON profile → normalized document →
  platform channel → VpnService → native checker → subprocess → existing SOCKS/TUN
  bridge. Existing teardown/readiness/exit monitoring paths are reused. It is disabled
  by default and no Mihomo binary is included. This is NOT full native TUN integration.
* Full-document vault persistence and batch export via existing profile flows;
  groups/rules/HTTPS provider settings retained; per-provider cache paths isolated.
* Editor action for native sing-box/Mihomo validation, distinct from connection tests.
* Pin-checked Mihomo Android build recipe, narrow Android source compile script,
  standalone host tests and CI job (not remotely run).
* Mihomo licensing correction: the VPN release is GPL-3.0; prior MIT observation
  belonged to an unrelated default-branch tree. See the corrected audit.

## Evidence
* **25 Python tests passed again.**
* **23 Kotlin/JVM host tests passed**, including real process and loopback sockets.
* **Eight Android service/engine Kotlin files API-compiled** against API 34 and existing
  bundled core bindings. Not the Flutter plugin, Gradle/resources, or complete APK.
* Added Mihomo and export-consent Flutter tests: NOT run. Existing Flutter/JUnit/Rust
  full suites: NOT run. No real engine config, handshake, traffic or DNS test performed.

## Still missing
Working Mihomo artifact/device validation; AWG/native-WG/OpenVPN integration; complete
shared asynchronous session ownership/cancellation; runtime upgrades; full engine UI,
proxy selection, native TUN/fake-IP; all-server deployment and generated collections.

## Environment
Recovered Java JRE 17, Kotlin 1.9.25 and Go. Flutter/Dart, full JDK, SDK/NDK/build tools,
dependencies and device remain unavailable. GitHub release redirects and Go module
fetches fail under network restrictions. No server SSH agent/account/path is present.
No user Downloads mount. No push, public CI dispatch, deployment or release performed.

See TESTING.md, docs/TOOLCHAIN_PROGRESS.md and HANDOFF.md for exact continuation.
