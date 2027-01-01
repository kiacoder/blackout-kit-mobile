# Blackout Shift v1 — experimental control contract

Status: source prototype, not a shipping VPN engine or deployed relay.
This is an original, narrow orchestration layer around existing standardized
authenticated transports. It does not replace TLS, QUIC, HTTP, MASQUE,
or the current Xray/sing-box/OpenVPN engines.

## Design and security boundary

A cooperating authenticated relay offers a private versioned control request
on an HTTPS origin it owns. The planned transport is TLS 1.3 over HTTP/2 or
HTTP/3 with standard HTTP CONNECT (TCP),
[CONNECT-UDP (RFC 9298)](https://www.rfc-editor.org/rfc/rfc9298.html),
[CONNECT-IP (RFC 9484)](https://www.rfc-editor.org/rfc/rfc9484.html) and
[HTTP Datagrams/Capsules (RFC 9297)](https://www.rfc-editor.org/rfc/rfc9297.html).
HTTP/3 may advertise unreliable datagrams only if both the HTTP and QUIC
datagram extensions have actually been negotiated. Otherwise use the reliable
capsule carrier only where the requested capabilities permit it.

The host must finish TLS 1.3 (including certificate/hostname checking), verify
client authorization for the cooperating relay, check the actual carrier, and
refuse [TLS early data (RFC 8446)](https://www.rfc-editor.org/rfc/rfc8446.html)
for this exchange. The control codec accepts an opaque, unique process-local
lease from that host. It does not verify credentials or TLS itself. Never
derive a lease from peer data; never use credential, session ID, network
metadata or nonce in logs. Session permissions must be enforced by the relay,
not by the client's requested flags.

The design deliberately does not spoof IP addresses, impersonate unrelated
domains, disable certificates, bypass account eligibility or use arbitrary
third-party relays. ECH, when available in a cooperating TLS deployment, is a
separate transport feature and not a control bit. No reachable cooperating
relay means no connection; BANE may recommend an alternative authorized
transport or trusted network, while application traffic remains fail closed.

## Wire format, version 1

A future HTTP adapter will use a fixed private control endpoint
(e.g. POST /shift/v1/session) and enforce the body length before reading
or allocating. No production endpoint/HTTP adapter is shipped by this prototype. A private test-only HTTP/2 loopback fixture now exercises this exact endpoint.
All integers are unsigned network-order (big-endian). The entire body
has fixed length, with no padding, strings, variable-length fields, reserved
bits or trailing bytes. Reject unknown version/kind/bits or malformed fields.
Reject extra or truncated bodies; do not accept a prefix as a valid message.

Client HELLO (40 bytes):

| Offset | Bytes | Meaning |
| --- | ---: | --- |
| 0 | 1 | Version = 1 |
| 1 | 1 | Kind = 1 (HELLO) |
| 2 | 32 | Random nonzero request nonce |
| 34 | 2 | Required capabilities |
| 36 | 2 | Optional capabilities |
| 38 | 2 | Maximum application payload ceiling (1280–4096) |

Relay ACCEPT (54 bytes):

| Offset | Bytes | Meaning |
| --- | ---: | --- |
| 0 | 1 | Version = 1 |
| 1 | 1 | Kind = 2 (ACCEPT) |
| 2 | 32 | Exact echo of request nonce |
| 34 | 16 | Random nonzero relay session identifier |
| 50 | 2 | Selected capabilities |
| 52 | 2 | Agreed application payload ceiling |

Both random identifiers use the already pinned ring OS-backed secure RNG.
They are correlation/ownership identifiers, not credentials or standalone
proof of authentication. The session identifier is not a bearer access token.

Capability bits:

| Bit | Meaning |
| --- | --- |
| 0 | HTTP CONNECT stream |
| 1 | CONNECT-UDP |
| 2 | CONNECT-IP |
| 3 | HTTP/3 unreliable HTTP Datagram carrier |

At least one data feature must be required; required/optional masks cannot
overlap. The datagram bit requires a UDP/IP data feature and can only be
selected on an authenticated carrier which actually negotiated HTTP/3
Datagrams. A required datagram bit cannot be replaced by capsules. The relay
intersects requested capabilities with authorized, implemented and
carrier-supported ones. Every required feature must survive. Selected
capabilities must be a subset of the request and relay support; the client
rejects missing required capabilities, unrequested features, wrong nonce,
incorrect connection lease or an increased payload ceiling. The smaller
ceiling is selected. That ceiling is not a path MTU, throughput claim, or
permission to allocate that amount per flow without separate flow limits.
Actual fragment/capsule/datagram sizes are governed by the negotiated
transport and PMTU; IPv6 requires its own packet-size acceptance.

## State machine and replay boundary

One ClientControl owns one nonce and one authenticated channel lease.
Completion consumes the object even on failure. RelayControl takes exactly
one exchange per same lease, including a malformed/failed request; the host
must retain the same instance for that connection, not reconstruct after a
failure. No early-data requests, resumable session tokens, re-use or migration
between channels in v1. A new authenticated connection has a unique local
lease and a freshly generated nonce/session ID. This rejects duplicate
exchanges and incorrectly correlated responses within the implemented
control boundary. It is not a complete cross-relay replay database, session
resumption scheme, authorization mechanism or authenticated data protocol.
A relay must impose independent identity-specific rate limits and lifetime
limits, release state on disconnect, and not advertise unimplemented features.

No application traffic flows merely because ACCEPT parsed or negotiated.
The next stages are an independent local TLS/HTTP client and cooperating
relay with real certificate and identity verification; actual bounded
CONNECT TCP, UDP and IP data paths; protected socket and DNS qualification;
signed/expiring endpoint inventory; failure/cancellation/packet tests.
Only after independent route/traffic and data-plane acceptance can BANE
promote a route. QUIC-native connection migration is a distinct feature;
cross-transport session resumption and persistent identifiers require
a separate reviewed design.

## Authenticated HTTP/2 fixture checkpoint (2027-01-01)

The test-only native/blackout-core/src/shift/http2_fixture.rs runs independent
client and relay logic over a real ephemeral 127.0.0.1 TCP connection and also
an in-memory duplex transport. The existing rustls provider is restricted to
TLS 1.3, with ALPN h2, temporary generated CA and leaf certificates, actual
mutual certificate authentication, exact provisioned client leaf authorization,
standard server chain/hostname verification, no resumption or early data.
The h2 implementation carries the control exchange as real HTTP/2
POST request and response, split DATA frames, bounded fixed-size bodies,
single stream, exact HTTPS authority/path/method/content headers, no trailers.
The test relay negotiates synthetic capability masks solely to exercise the
control exchange; no CONNECT data plane or forwarding is present.

Negative fixtures reject a wrong CA/hostname/ALPN, TLS 1.2-only client,
missing or unauthorized client certificate (including another leaf signed by
the trusted client CA), malformed/oversize/truncated control bodies, wrong
HTTP request attributes and unsupported required features. No public endpoint,
actual user network settings, app VPN or deployed certificate is involved.
Initial real TCP teardown reproduced ConnectionAborted after control success,
and the in-memory counterpart reproduced BrokenPipe. The fixture now keeps
underlying I/O ownership alive until both protocol drivers settle, performing
actual TLS/H2 shutdown while retaining the underlying read/write owner;
on refusal it drops the refused endpoint immediately so the peer cannot hang.
Both positive tests require clean driver results and zero lingering I/O
owners; repeated negative cases must settle within the deadline. No teardown
error suppression or fixed-delay workaround. Six fixture tests passed ten consecutive runs; full Rust 51/51, Clippy and format checks passed.

The exact four additional dependencies (h2 0.4.21, http 1.6.0,
tokio-rustls 0.26.6 with ring, rcgen 0.14.12 with ring) are test-only;
no new normal/build dependency graph members. They come from their
official crates.io entries, with 35 new lock package entries including
optional transitive packages, no pre-existing package version changed.
GitHub's public advisory lookup returned no matches for all 35 exact new
versions; local OSV returned HTTP 403, so the mandatory hosted supply-chain
checks still have to validate the exact graph before acceptance. This is
not an independent complete security audit.

## Bounded TCP CONNECT data-plane fixture checkpoint (2027-01-01)

After the actual mTLS TLS 1.3/H2 control exchange, a second real standard
HTTP/2 CONNECT stream on the same authenticated connection carries actual
TCP traffic to an independently created ephemeral 127.0.0.1 echo server.
The relay advertises TCP CONNECT only for this data fixture. A host-owned,
one-shot CONNECT grant accepts only the exact literal loopback authority
provided by the fixture, not any peer-chosen destination or DNS name.
Wrong method, scheme/path, authority, ambiguous framing, missing control
or capability and reuse of a refused/consumed grant cannot open a socket.
No session identifier is treated as a bearer access token.

The relay concurrently forwards both TCP directions, with 1024-byte chunks,
4096-byte initial HTTP/2 windows, explicit send reservation, receive
capacity release after TCP write, and a 64 KiB cap in each direction.
It propagates EOF/half-close, uses bounded timeouts and retains the two
protocol I/O owners until both drivers settle. The positive fixture verifies
65,536 exact binary bytes sent and 65,536 echoed back, on the actual loopback
socket, with clean H2/TLS teardown. Negative attempts before control,
wrong authority and missing capability perform zero dials; the 65,537-byte
input fails without forwarding more than 65,536 bytes to the echo.
No public/general-purpose proxy or arbitrary destination, external traffic,
Android integration, user credentials, or device settings are introduced.
Four focused TCP fixture tests passed ten consecutive runs (40/40);
the full Rust suite passed 55/55, Clippy and formatting checks passed.
No additional dependency or lock change beyond the preceding H2 fixture.

This is an actual bounded TCP data-path proof in a test-only authenticated
loopback lab, not a VPN engine release, not a speed benchmark, and not evidence
that any Iranian ISP or outside service is reachable. CONNECT-UDP/IP, H3,
VPN/TUN/socket binding and DNS, relay authorization/lifetime, device
power/thermal and resilience tests are still separate gates.

## Bounded CONNECT-UDP capsule data path checkpoint (2027-01-01)

The test-only relay/client now also exercise authenticated HTTP/2
extended CONNECT (RFC 8441) with
[CONNECT-UDP (RFC 9298)](https://www.rfc-editor.org/rfc/rfc9298.html)
and [DATAGRAM Capsules (RFC 9297)](https://www.rfc-editor.org/rfc/rfc9297.html).
Both peers require the actual acknowledged ENABLE_CONNECT_PROTOCOL setting
and Capsule-Protocol: ?1, the exact cooperating HTTPS origin, protocol token,
and URI-template path for the single host-owned numeric IPv4 loopback UDP
echo socket. The original Shift control handshake negotiates CONNECT-UDP
for that same authenticated connection. No arbitrary destination, DNS,
session-as-bearer-token, new listener outside loopback or general proxy.
No unreliable QUIC/H3 Datagram negotiation is asserted on H2.

The bounded parser uses standard QUIC variable-length integers, accepts all
four legal widths and emits shortest-form integers. DATAGRAM capsule type
0 encloses CONNECT-UDP context ID 0 followed by the datagram payload; unknown
capsule types and unknown contexts are ignored within the fixture's bounded
resource policy. It reads incrementally across HTTP/2 DATA chunks, returns
flow-control credit as bounded bytes are consumed, refuses partial headers/
bodies, oversized declared lengths before allocation, or a capsule-count
flood. Per-direction limits: 1200-byte UDP payload, 32 datagrams, 16 KiB
payload bytes; maximum capsule body 1208 bytes, 48 capsules per stream.
Sequential echo mode uses a one-second per-datagram timeout with no retry;
this is a lab deadline, not a production UDP idle timeout. The connected
loopback socket sends one payload per UDP datagram. No fragmentation test
or real path-MTU/DF, UDP loss/ordering performance claim; reliable H2
capsules are distinct from H3 unreliable datagrams.

Positive real UDP echo: eight exact datagrams (0, 1, 63, 64, 255, 512, 1199,
1200 bytes), totaling 3294 bytes in each direction, including empty datagram;
two intentionally unknown capsule/context frames produce no datagrams.
Wrong target/protocol/header, missing extended CONNECT setting and missing
feature cause zero UDP socket opens. Oversized or truncated capsule,
1 GiB declared body, unknown-capsule flood, and independent count/byte caps
fail closed without overflowing the bounds. An intentionally unresponsive
echo endpoint is observed once, then times out without retry. A locally
refused extended CONNECT initially stalled waiting for a peer; the fix
immediately drops its own driver on refusal rather than waiting for a
stream which will never be opened.

Seven focused tests passed ten consecutive runs (70/70); full Rust 62/62, Clippy and formatting checks passed. No additional dependencies.

This is real standard UDP proxying in a controlled test fixture, not
Android VPN route or production relay acceptance. H3 datagrams,
CONNECT-IP, fragmentation/PMTU, client/server authorization and rate
limits in a deployed relay, full protected socket/DNS/TUN/IPv6 behavior,
and physical mobile measurements remain separate acceptance gates.

## Bounded CONNECT-IP packet fixture checkpoint (2027-01-01)

The private authenticated H2 fixture now negotiates CONNECT-IP, then opens
the RFC 9484 extended CONNECT stream with exact cooperating HTTPS authority,
protocol connect-ip, and an IP protocol 17 scope
(/.well-known/masque/ip/*/17/). Complete IPv4 and IPv6 packets are carried
as DATAGRAM Capsule context 0, over the same mutually authenticated TLS1.3
and HTTP/2 channel. Static test addresses and permitted UDP ports are
configured out of band, not assigned on an OS interface. RFC 9484
ADDRESS_ASSIGN/ADDRESS_REQUEST and ROUTE_ADVERTISEMENT negotiation, arbitrary
IP protocols and general relay routing are not implemented.

The relay admits exact IP/UDP packet lengths and checksums via the
already pinned smoltcp wire parser, verifies authorized static source and
destination addresses/ports for both address families, refuses fragmentation,
IPv4 options, IPv6 extension headers, jumbograms, truncated/trailing bytes,
expired hop limit, wrong protocol and over-ceiling packets rather than
falling through. A bounded one-packet queue hands each complete accepted IP
packet to an independent in-memory virtual endpoint. It verifies the
route and expected decremented hop count, creates a UDP echo response with
correct reversed addresses/ports and checksums, and returns the complete
packet. The relay separately validates and decrements the response hop
count before returning it in a capsule; the client verifies exact payload,
returned addressing and hop count. This exercises packet transport and a
virtual IP route/echo contract; no TUN or raw socket, OS interface,
kernel forwarding, actual destination connection, DNS lookup or external
route. The existing native netstack is unchanged.

Positive: eight complete raw IP packets (four of each family) totaling
5514 bytes per direction with empty/small payloads, 1280-byte and
1400-byte IP packets; 5514 truncated-prefix parser cases across those
packets. Maximum 1400-byte negotiated lab packet, 32 packets and 16 KiB
packet bytes per direction, bounded one-slot virtual peer; unknown
capsules remain subject to the shared capsule resource ceiling.
Negative route, source address (both families), destination, port,
IPv4/IPv6 checksum, fragment/extension, wrong path/protocol/capability,
hop limit, trailing bytes and over-budget cases refuse before virtual
delivery. Count/byte budgets are independently exhausted and tested.
Five focused IP fixture tests passed ten consecutive runs (50/50); full Rust 67/67, Clippy and formatting checks passed. The shared capsule reader's payload ceiling is parameterized and retains
the UDP fixture's original 1200-byte bound. No new dependency or lock
change.

This is a static, UDP-only CONNECT-IP test fixture, not general full-tunnel
IP routing. It is not a production configuration, does not test routing on
an actual device, and cannot establish a throughput, mobility, DPI,
fragmentation/PMTU or service-availability guarantee. H3, dynamic assignment,
actual TUN/protected sockets, general protocol forwarding, DNS/IPv6 leak
tests, relay authorization and device power/performance gates remain open.

## Real HTTP/3 and QUIC datagram fixture checkpoint (2027-01-01)

A separate test-only client and cooperating relay now negotiate the Shift
control request over actual HTTP/3 on QUIC, using the existing locked Quinn
and rustls versions. The private connection is ephemeral loopback UDP;
mutual certificate authentication, fresh test CA/leafs, server SAN and root
validation, exact provisioned client leaf approval, actual ALPN h3,
completed QUIC TLS 1.3 handshake, no early data/ticket resumption.
HTTP/3 SETTINGS must actually have been decoded (the pinned H3 API's
received settings, not its optimistic defaults). Before selecting the
unreliable DATAGRAM capability, the fixture checks negotiated H3_DATAGRAM,
extended CONNECT and the actual Quinn DATAGRAM payload availability.
Missing either transport or HTTP setting fails rather than silently
claiming an H3 datagram or falling back to H2.

The authenticated fixed-size Shift control body crosses real H3 DATA
frames and is validated on both peers. A second standard CONNECT-UDP
stream uses the same authenticated QUIC connection, exact authorized
HTTPS authority/path, Capsule-Protocol: ?1 and connect-udp protocol.
The relay's only possible UDP destination is the independently created
host-owned loopback echo socket. RFC 9297 quarter-stream-ID encoding
and parsing use the h3-datagram crate; context ID 0 carries the RFC 9298
UDP payload on real unreliable QUIC DATAGRAM frames. Wrong stream or
unregistered context, malformed or oversized datagram, and unavailable
path size are refused within the fixed fixture policy. This is not a
reliable capsule or stream pretending to be a datagram. Exactly five
UDP datagrams (0, 1, 64, 512, 1000 bytes) return with matching binary
payloads, 1577 bytes each direction. Before each send the fixture checks
the actual Quinn maximum datagram size, and the fixture sets finite
datagram buffers/stream limits and a bounded deadline. A deliberately
unresponsive local UDP echo causes one sent datagram and no retry or
successful traffic classification. This does not simulate QUIC packet
loss, fragmentation/PMTU behavior, reordering, migration or congestion
performance.

Negative fixtures refuse an unapproved/missing client certificate, wrong
server CA or name, wrong ALPN, absent HTTP/QUIC DATAGRAM support, wrong
CONNECT authority, and wrong stream/context/oversize datagrams. No
application data reaches an unauthorized UDP endpoint. The successful
exchange must settle with H3_NO_ERROR; both QUIC endpoints wait idle
within the fixture deadline. No public listener, external traffic or OS VPN.

The three exact new dev dependencies h3 0.0.9, h3-quinn 0.0.12 (datagram)
and h3-datagram 0.0.3 are MIT-licensed official crates.io releases. Five
new exact lock records total (including fastrand and futures-io), no
previous package version changed and none of these five is in the
normal/build dependency tree. The existing Quinn dependency remains
0.11.12. GitHub's public advisory lookup returned no matches for the five
new exact versions; local OSV query still returned HTTP 403, so hosted
full dependency policy remains mandatory. No new runtime transport or
outbound engine is advertised by the private test-only module.

## Shared bounded capsule framing (2027-01-01)

The normal-source shift/capsule.rs module replaces duplicated fixture
varint/context parsing and H2 DATAGRAM capsule encoding/admission. This is
transport-neutral and does not enable an engine, listener or route. It
encodes into caller storage and borrows the decoded payload, so the codec
itself makes no heap allocations. The H2 fixture still owns its transport
buffers and delivery allocation; H3 context decode advances its existing
Bytes view. No measured throughput or battery claim.

All four RFC 9000 varint widths, including legal wider forms, are accepted;
the local encoder chooses the shortest. A complete DATAGRAM capsule encodes
type 0, checked length and context 0 with no partial output writes on error.
The reader admits a length before reading its body, caps body length at
the configured payload limit plus up to eight context bytes, and consumes a
finite capsule budget for every type including unknown ones. The caller
must enforce channel identity, deadlines and aggregate byte limits. Invalid
sequencing, malformed bodies or explicit carrier abort permanently poison
the reader. Unknown context is distinct from an empty datagram. The H2
fixture discards unknown contexts within budget, and the strict H3 fixture
rejects them. Limits remain 1200/1400 bytes for the H2 lab and 1000 bytes
for H3 (no path-MTU or new transport capability assertion).

Five new codec tests include all 16,384 small varints, wider boundaries,
truncations, output guards, payload limits including 4096, unknown/empty
contexts and failed/finished lifecycle. Full locked offline Rust 78/78;
all 47 Shift tests passed three consecutive runs (141/141), preserving the
real H2 UDP/IP and H3 tests. Clippy all targets -D warnings and formatting
pass, no dependency or lock change. The production host must still supply
authentication, protected sockets, actual transport and device integration.

## Bounded authenticated stream ownership (2027-01-01)

The normal-source resources.rs policy now accepts an already negotiated
session and a host-observed request stream ID. The host creates exactly one
owner after authentication and control negotiation, excluding the control
stream and authorizing the data request/destination independently. It
cannot be constructed from untrusted wire values alone. Each owner has a
fresh random process-local identity; a stream lease binds this owner and
actual stream ID, not a peer-supplied session label alone. H2 positive
odd client request IDs and H3 client bidirectional request IDs are checked;
H3 out-of-order request IDs work. Closed IDs remain tombstoned for the
entire bounded session; a fixed 32-slot array caps lifetime admission and
the configured active limit caps concurrently open streams. Lease lookup
is O(1); opening scans at most 32 entries. This finite private policy is
not a production concurrency recommendation.

The gate checks negotiated TCP/UDP/IP and DATAGRAM capability; when
DATAGRAM is selected, UDP/IP capsules are refused rather than silently
changing transport. Each payload operation reserves one record and bytes
before sending or delivering. Empty UDP still consumes a record; empty
TCP/IP is refused. Independent directional per-stream and per-session caps,
checked addition, atomic admission, no refunds and a monotonic lifetime
deadline. Expiry, clock regression and explicit shutdown invalidate all
leases; wrong owner, wrong stream ID, stale lease, unsupported mode and over
budget operations are denied. Transport authentication, exact destination
authorization, actual I/O cancellation and path-MTU remain the host's
responsibility. The ledger performs no per-record heap allocation, but
this is not a measured mobile power or throughput improvement.

Both sides of the real authenticated H3/QUIC UDP fixture now create and
charge a session gate against actual request stream IDs. Relay opens only
after existing exact-authority/path checks and before target dial. The
client reserves before sending each datagram; relay reserves incoming
before UDP delivery and outgoing before reply. Five exact datagrams/1577
bytes each direction match the ledger and the prior echo receipt; active
stream count returns to zero and shutdown seals the owner. Two additional
negative paths set the client or relay budget to four records; both return
an explicit budget refusal on packet five, only four datagrams reach the
host-owned loopback UDP echo, and endpoints settle without retry. No
external forwarding or production runtime is enabled.

Five resource unit tests cover feature and request IDs, foreign owner,
wrong channel, stale lease, tombstones/active/lifetime caps, independent
directional budget, atomic rejected charges, empty UDP, negotiated payload,
expiry/regression and shutdown. Full locked offline Rust 84/84; seven H3
fixture tests passed five consecutive runs (35/35), resource tests 5/5,
Clippy all-targets -D warnings and formatting checks pass. No dependency
or lockfile changes.

## Control stream isolation and common H2/H3 data admission

SessionGate now captures the actual control request stream ID and verifies
its HTTP carrier ID shape; open() permanently rejects that control ID as a
data flow. Real H2 and H3 adapters obtain the identity from their HTTP
library for both peers, not a hardcoded value. Constructor and admission
tests cover invalid/forbidden H2 and H3 control IDs. Authentication and
exact destination authorization remain separate host obligations.

The real authenticated H2 CONNECT-UDP capsule fixture now also owns a single
gate per negotiated session, opens only the separately authorized data stream
before the relay dials the host-owned UDP socket, reserves payload records
and bytes independently in each direction before send or delivery, matches
the existing exact echo receipts, closes then seals the owner. Normal
32-record/16KiB and 1200-byte UDP bounds remain; unknown capsule/context
limits remain in the capsule reader. The count/byte adversarial test clients
explicitly permit one additional record or one additional maximum payload
only in the two test modes to prove relay refusal; the relay's gate returns
ResourceError::Budget and no excess payload reaches the target. A separate
four-record client-limit test returns the same error before sending the
fifth capsule, exactly four packets/128 bytes reach the loopback echo.
The positive eight datagrams/3294 bytes each direction and all previous
malformed capsule tests remain passing; the H3 gate proof is retained.

Full locked offline Rust 85/85; eight H2 UDP tests repeated five times
(40/40), seven H3 tests three times (21/21) and five resource tests passed;
Clippy all-targets -D warnings and formatting checks clean. No dependency
changes or runtime engine promotion. H2 TCP and CONNECT-IP resource
integration, real host protected routing/device qualification remain
separate work.

## H2 TCP and CONNECT-IP shared resource admission

Both real private H2 TCP CONNECT and virtual dual-stack CONNECT-IP now
capture the actual control request ID, exclude it, and admit the subsequent
authorized data request through SessionGate. The TCP meter is shared by
concurrently polled send and receive tasks; a checked synchronous borrow
is released before any I/O await. It charges each nonempty payload (empty
DATA/FIN is not a TCP payload), preserves the 64KiB directional byte cap,
1024-byte application chunks, H2 window flow control and half-close, and
checks exact counts before sealing on success. This is no claim about
actual mobile socket cancellation, CPU cost or general full-tunnel traffic.
The explicit adversarial client may send 65,537 bytes to test relay
budget refusal, never to any external target. A client 4KiB local budget
refuses before queueing an excess payload.

Repeated testing initially exposed an echo write reset on deliberate
negative-path abort and then an H2 driver-close timeout. We retained the
independent count of actual target reads before echo write; only a TCP
reset/abort/broken pipe is permissible as a labelled cancellation receipt
after explicit budget refusal, with the target-delivery byte cap independently
enforced. The ordinary positive test still requires exact echo bytes and
clean close. No arbitrary I/O failure or timeout is converted to success.
The client now returns a failed H2 driver immediately instead of awaiting
a stream that can no longer make progress. After correction, all five TCP
fixture tests passed 30 consecutive runs (150/150).

CONNECT-IP charges raw complete packets before delivery or reply and
preserves the 32-packet/16KiB directional caps and 1400 byte lab packet cap,
checksum, exact route and hop validation, and one-slot virtual endpoint.
An explicitly adversarial client can exceed its normal packet or byte cap
by one packet only in the two negative cases, where the relay refuses
before delivery. In the four-record client cap case exactly four packets
(154 bytes) reach the virtual endpoint, fifth denied before transmission.
Eight dual-stack packets (5514 bytes in each direction) remain exact.
The six IP tests passed ten subsequent runs (60/60).

Full locked offline Rust 87/87 and all-targets Clippy -D warnings passed,
formatting checked. No dependencies or lock change. The H2 fixture paths
are now covered by the shared gate; H3 TCP/IP, actual protected routing and
device/thermal/throughput qualification remain open.

## Authenticated reliable H3 TCP CONNECT (2027-01-01)

The private http3_fixture/tcp_fixture.rs uses real Quinn and H3 with the
existing temporary CA/server/client certificates, validated server name
and exact enrolled client leaf, actual h3 ALPN and decoded peer settings,
no 0-RTT or resumed sessions. After the fixed authenticated control POST,
a separate standard authority-form CONNECT request on that same QUIC
connection authorizes only the test-created numeric loopback TCP echo
socket. No capsule header, extended CONNECT, arbitrary destination, DNS
or unreliable datagram for TCP. Only the independently supplied socket is
dialed, never a peer-provided address.

Both sides register actual H3 request IDs in one shared session gate
(excluding the control ID), charge before TCP write, application delivery
or H3 DATA send and close the ledger on success. Receive boundaries may
split/coalesce; application reservations split at 1024 bytes. Client and
relay process both directions concurrently with no gate borrow across
await, use two QUIC bidirectional stream slots, 4096 byte per-stream receive
window, 32KiB connection receive window, finite deadline and explicit FIN.
Exactly 65,536 deterministic payload bytes each direction and clean
H3_NO_ERROR/endpoint idle. No direct fallback or public listener.

Negative request prior to control, wrong authority and missing capability
fail before any TCP dial. Independent client 4KiB and relay 64KiB budget
refusals are explicit; the deliberate relay test client offers 65,537
bytes only to test that the relay rejects excess. Independent target read
count is checked before echo write, including cancelled connections.
No arbitrary I/O error, timeout or refused request is classified as
successful. Three focused H3 TCP tests repeated 20 times (60/60);
full locked offline Rust 90/90, Clippy all-targets -D warnings and
formatting checks passed. No dependency/lock change, OS tunnel, mobile
routing or release capability. Remaining real H3 IP and default-off
host transport adapter, protected socket enforcement and physical device
tests are separate gates.

## Guarded host route preflight and scoped TCP ownership

The normal-source host.rs adapter is the first actual socket entry seam,
not a test-only simulation. A host issues a numeric relay endpoint,
nonzero route-generation identity and finite monotonic lifetime (private
five-minute ceiling, not a shipping reconnect recommendation).
The authority's watch sender is closed on revoke/drop; clones of the permit
cannot be revived or retargeted. A real TCP socket must be constructed
before the trusted platform binder protects AND binds the exact original
unconnected socket. The binder must not connect, own, or retain that socket
or its duplicate. Refusal closes it and prevents dialing. The permit is
rechecked after binder and connect; numeric address only, no default
route fallback/DNS, kernel peer checked, bounded connect wait.

A scoped owner future retains the connection and is cancelled by route
revocation or the permit's monotonic deadline. No retry, polling loop or
detached ownership is provided. A trusted host must not return a socket or
spawn a detached I/O task from the scoped owner. Android needs a real
VpnService.protect and Network.bindSocket adapter with current physical
network/service owner validation (existing Kotlin BANE gate), not a
no-op callback. This is a platform contract and actual local socket
lifecycle proof, not an assertion of real Android route protection.

Six host tests use a real local TCP bind/echo to match the binder's local
socket address against the target's observed peer. Denied or revoked
routes and invalid endpoint/lifetime/timeout never dial; binder-triggered
revocation after bind prevents connect; revocation and expiry during
a blocked read cancel the scope and the target observes TCP EOF. Dropped
authority and expired permits cannot be reused. Test binder binds only to
loopback, does not claim Android protection. Six focused tests passed ten
runs (60/60); full locked offline Rust 96/96 and Clippy all-targets
-D warnings/formatting passed. No dependency change, app configuration
or JNI promotion. Next: bind actual verified TLS/H2 control/data owner to
this scope; Android socket binder and device evidence remain separate.

## Default-off authenticated H2 host control adapter

The explicit Cargo feature shift-private-h2 compiles a normal-source
h2_host.rs adapter; absent from default Android/app configuration. It
first verifies that the host enrollment's literal relay endpoint equals
the revocable route permit, validates the requested payload limit and
credential bounds, and builds TLS before attempting the pre-connect
protected host socket operation. TLS1.3 only, pinned H2 ALPN, host-provisioned
CA and DNS SAN, exact enrolled server certificate (additional check during
the standard WebPKI verification, before client authentication),
client leaf/key and no system-root fallback. All WebPKI certificate/name
and handshake signature methods are delegated to the unchanged verifier.
Client resolver selection is observed and lack of client certificate request
fails before H2. Selection alone is not remote enrollment proof; the
authenticated cooperating relay must also accept the control exchange.
No early data, TLS resumption, certificate-validation override, DNS
lookup, or arbitrary endpoint fallback.

The H2 control owner uses the same scoped run_tcp route guard, an actual
host-unique channel identifier and actual H2 request stream ID, exact POST
headers, bounded response header list and fixed 54-byte body; validates
same-channel nonce, selected TCP-only capability and limits. The connection
and H2 driver are scoped together and dropped on completion, error,
timeout, route revocation or expiry. No spawned/detached driver or live
socket/negotiated token leaves verify_control. Receipt only demonstrates
authenticated control negotiation, not a reusable tunnel, clean peer
GOAWAY, traffic or production reliability.

Five independent actual localhost TLS/H2 tests cover exact control, six
identity/ALPN failure modes (wrong pin, root, SAN, no client cert request,
unapproved client and wrong ALPN), malformed control nonce/length, route
revocation during a blocked exchange and pre-connect mismatched
enrollment/invalid limit refusal. No client cert request explicitly
returns authentication refusal. Fifteen final repeats (75/75); default
full 96/96 and opt-in full 101/101, both Clippy all targets -D warnings,
rustfmt and staged diff checks pass.

Exact optional h2 0.4.21, http 1.6.0 and tokio-rustls 0.26.6 reuse the
existing dev dependency pins; Cargo.lock unchanged and default normal/build
package graph unchanged (compared sorted unique cargo tree). The feature
adds 10 unique previously locked packages including those three, atomic-waker,
equivalent, fnv, futures-sink, hashbrown, indexmap and tokio-util. GitHub
public advisory query for all 10 exact versions returned no matches; that
is not a security audit and hosted supply-chain checks remain mandatory.
CI explicitly runs both default and opt-in tests/Clippy. Test-only
credentials and local binder do not attest Android protection/binding.
No feature flag in app UI, FFI, JNI or runtime outbound yet. Next build
the TCP data owner within the authenticated guarded scope, then actual
platform adapter and device tests.

## Scoped authenticated H2 TCP host data operation

The opt-in h2_host/tcp.rs runtime-source adapter now uses the exact same
authenticated H2 control owner (no duplicate TLS configuration or second
connection). A typed host-granted numeric target with finite private byte
and deadline limits is separate from the enrolled physical relay endpoint.
An authority-form CONNECT on a distinct actual H2 request stream must
receive a successful response before sending any application data.
The relay separately authorizes the destination; no DNS, direct fallback
or peer-supplied target lookup. Unspecified/multicast/broadcast/port-zero
and ambiguous scoped IPv6 destinations are refused.

The host transfers ownership of a local AsyncRead/AsyncWrite duplex
endpoint to the guard. One shared SessionGate excludes the actual control
stream, charges before each nonempty payload delivery, uses 1024-byte
chunks bounded by the negotiated limit, waits H2 send-window capacity and
returns receive capacity only after local writes. Synchronous meter locks
are not held across awaits. Concurrent directional pumps support FIN and
half-close; errors cancel the other pump. All work and driver run directly
within the same RoutePermit future, so expiry/revoke cancels active data
and no live network socket, bearer token, detached task or sender escapes.
Only a closed receipt with local sent/received bytes and stream IDs is
returned. Not general remote-delivery or clean GOAWAY certification.

Actual mutual-TLS guarded client plus independent H2 relay and local TCP
echo prove 65,536 exact bytes in both directions (client local duplex
bytes and independent target counter), distinct stream IDs and normal
half-close. Wrong CONNECT authority causes zero target dials. Client
4KiB budget explicitly refuses excess before delivery; measured target
reads cannot exceed the cap. A live route revocation after one actual
target byte closes the transport during blocked receive, returning a
revocation error, not a successful proof. No external traffic. Eight
host adapter tests repeated 20 times (160/160); full locked offline
opt-in 104/104 and default 96/96, both Clippy all-targets -D warnings
and formatting checks passed. No dependency or lock change.

This is a default-off source adapter for controlled TCP operations.
Production mobile packet-to-flow integration, actual Android protected
network binder and cancellation owner, real relay deployment authorization,
UDP/IP and H3 runtime adapters, field performance/thermal and DNS/leak
testing remain separate gates.

## Private Android BANE/JNI socket-binding bridge (2027-01-02)

The Android-only native module in feature shift-private-h2 implements
SocketBinder with a JavaVM/global callback reference and borrowed TCP
socket file descriptor. It verifies generation and literal endpoint against
the enrolled scope, attaches a native worker safely, uses a bounded JNI
local frame, invokes protectAndBind(int,long,byte[],int), and fails closed
on Java exception or false. The Kotlin ShiftRouteBinding callback verifies
its exact generation/address/port and current closure state and invokes
the existing BaneAndroidSocketBinding/BaneSocketBindingGate on the chosen
physical network. VpnService.protect AND Network.bindSocket must both
succeed; only the duplicated descriptor is closed. No process-wide bind,
fallback, DNS or connected-socket migration. The native original remains
owned by Rust until refusal or protected connection scope.

Registration creates only a scoped route authority and stable JNI callback;
it performs no connection. At most eight active native slots, monotonic
positive non-pointer handles (no wrap/reuse), active generation uniqueness,
expired entries unavailable and pruned on registration. Acquire returns
a clone of permit and exact binder; old handles no longer acquire after
revoke, which closes the authority for all existing permit clones. No JNI
callback is invoked while a registry lock is held. Kotlin marks closed
before native revoke, requires idempotent native acknowledgement, closes
the BANE gate even on failure, reports unconfirmed revoke, and protects
against mutation of the enrolled address array. Missing opt-in JNI
symbols return refusal. No service or Flutter user-facing route
registration/dial is enabled in this checkpoint; host owner must close
on physical network loss/service teardown. Actual host-to-device connection
cancellation integration and physical socket evidence remain required.

ARM64 opt-in source cross-check passed using installed Android NDK 28;
it is not a linked shared library or device execution. Added opt-in
cross-check in hosted Android CI for both ARM target ABIs. Android JVM
seven new tests cover generation/endpoint/FD mismatch, exact duplicate
operation, protection/bind/current refusal, close-during-bind, native
registration refusal, revocation acknowledgement failure and invalid
policy. Full Android JVM 180/180 across 30 XML suites, zero skips/errors/
failures, AndroidTest Java compile and all hash-pinned Kotlin lint and
strict Detekt pass. Existing JDK17 resolved initial Gradle Java25
incompatibility, no library version changes. Classfile inspection verified
the three exact JNI descriptors and R8 keep rules. Native registry four
tests cover bound, duplicate generation, stale/foreign handles,
revocation of acquired permits, expiry and counter exhaustion. Default
Rust 100/100, opt-in 108/108, both Clippy all-targets -D warnings passed;
registry expiry timing hardened and four final tests rerun. No device
installation, external traffic, or production promotion.

## Linked Android libraries and isolated no-connect probe

Actual Android ARM64 NDK28 debug link of shift-private-h2 produced an
ELF64 AArch64 shared object (62,739,176 bytes,
SHA256 89754925976db42bf4f179a75e60650e2e84125fc05ff1823b4cc9394ad4bfa6).
Dynamic symbol inspection confirmed registerRoute/revokeRoute and all
six existing BlackoutCoreEngine JNI symbols. No production library
was overwritten. A separate opt-in shift-private-probe feature exports
only one additional test API (probeBinding): obtain a registered route,
create an actual unconnected TCP socket, invoke the same borrowed-fd
binder, confirm original socket remains open, drop it. No connect,
DNS, TUN or traffic. Revoked, refused and socket-failure states distinct.

tool/stage_shift_binding_probe.py admits only an ELF64 AArch64 shared
object with exactly the three Shift probe JNI exports; stages a separate
libblackout_shift_probe.so alias in ignored .cache with byte/hash provenance.
Two Python tests verify ELF and missing/extra symbol refusal. Build
enableShiftBindingProbe requires explicit isolated ARM64 debug tasks,
refuses release/other experimental flags, validates staged hash, keeps
debug bytes intact, excludes ARM32 and uses applicationIdSuffix
.shiftbindingtest (not the production application ID). Release dry-run
with the probe flag correctly failed during configuration. Both isolated
ARM64 app and instrumentation APK compiled/packaged using local JDK17.

Probe library 63,209,016 bytes, SHA256
a787f1bce16130b55432566bcbed7d5b450ae7e3c6db9f4bccce26edf587339c;
APK zip inspection verified identical alias bytes and ARM64-only native
contents. App com.blackoutkit.vpn.shiftbindingtest (157,589,957 bytes,
SHA256 262cc0f63b27db77c62a5f5a6b450040a32ef892272139cb513428e768f4f296);
test com.blackoutkit.vpn.shiftbindingtest.test (75,148 bytes,
SHA256 fd18409760f39034950f01a91e6ab5add0c7e6ad251948f01aac6a165fcd4145).
Manifest confirms runner com.blackoutkit.vpn.ShiftBindingAcceptance and
target package exactly the private app. Neither installed nor launched.

Only an explicit shift-binding-abi instrumentation mode on that isolated
64-bit app will call the native probe; it uses actual Android
ParcelFileDescriptor.fromFd/fstat/close, with simulated protect/bind
decisions, failure, duplicate cleanup and reentrant route revocation.
No service consent changes or actual VpnService/Network calls are made
in this ABI fixture; it is not physical Android binding acceptance.
Real platform protection/route, device traffic and release validation
remain separate. Ruff, Python staging unit tests and Kotlin strict checks
passed. Host Rust with shift-private-probe 108/108 and Clippy all-targets
-D warnings passed. No dependency/lock changes, no production package change.

## Route registration and teardown concurrency

Before wiring the private binder into an active service session, close now
invalidates callback admission immediately, retains unacknowledged native
handles for retry, and never holds its binding monitor while waiting on the
borrowed-descriptor gate. A native registration returning after reentrant
close is revoked rather than published. The concurrent JVM regression
forces a gate callback to close reentrantly while another thread is
revoking the same route, verifies both threads complete and exactly one
successful native revoke; a separate regression closes during
registration. Failed revoke is retried without making the handle usable.
All 182 Android JVM tests (30 suites, including nine route binding tests)
passed; pinned Kotlin formatting and strict Detekt passed. No native ABI
changes, device traffic or app activation. Active service ticket/network
loss ownership is still a separate integration gate.

## Service-owned private route lifecycle

BlackoutVpnService now owns one private Shift route slot. Its future
engine setup adapter refuses calls outside its serialized worker or with
a foreign/stale session ticket, no process engine ownership, missing VPN
consent, unapproved policy/budget, ineligible physical network, or no
passive membership evidence. No existing Intent, Flutter channel,
protocol/profile selector or transport starts this adapter. The BANE
borrowed-socket callback checks the same lease before and during binding.
Exact network-loss and incompatible capability events invalidate the
lease immediately and queue cleanup on the matching session worker.
Capability events use the supplied Android snapshot rather than asking
the OS for an event-time snapshot again. Late callbacks cannot close a
replacement lease. Revocation failure retains the closed-to-admission
slot for retry, and unconfirmed cleanup stops the owning session.
Normal service teardown includes route revoke before descriptor release.
The native permit still bounds the route lifetime; a service-side expiry
cleanup timer and live native transport invocation are additional gates.

Five new JVM owner tests cover exact loss, unrelated network, loss
during registration, capability withdrawal, stale callback, one-slot
admission, failed cleanup retry and release order. A separate executor
regression rejects foreign tickets and confirms worker ownership.
188 Android JVM tests in 31 suites pass, no failures/errors/skips.
This is source integration and simulated lifecycle evidence, not
physical-device transport, handover, or an active VPN implementation.

## Evidence and next gates

The Rust control module is native/blackout-core/src/shift.rs and its tests
are in native/blackout-core/src/shift/tests.rs. It has no production
OutboundConfig variant, FFI, Android runtime entry, listeners, DNS traffic,
or configuration/UI promotion. The private test-only H2 fixture is not linked into the normal application. Fixed-array codec, checked flags/lengths,
one-shot request ownership and control negotiation can be tested offline.
The hosted source checks do not demonstrate tunnel throughput, thermal
behavior, regional reachability or resistance to censorship. Require
real authenticated loopback integration and paired physical-device tests
of carrier fallback, protection, DNS, UDP, loss, throughput, resource use
and thermal/data constraints before considering production status.
