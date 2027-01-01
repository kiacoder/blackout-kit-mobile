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
or allocating. No endpoint/HTTP adapter is shipped by this prototype.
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

## Evidence and next gates

The Rust control module is native/blackout-core/src/shift.rs and its tests
are in native/blackout-core/src/shift/tests.rs. It has no production
OutboundConfig variant, FFI, Android runtime entry, listeners, DNS traffic,
or configuration/UI promotion. Fixed-array codec, checked flags/lengths,
one-shot request ownership and control negotiation can be tested offline.
The hosted source checks do not demonstrate tunnel throughput, thermal
behavior, regional reachability or resistance to censorship. Require
real authenticated loopback integration and paired physical-device tests
of carrier fallback, protection, DNS, UDP, loss, throughput, resource use
and thermal/data constraints before considering production status.
