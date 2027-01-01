//! Blackout Shift v1 experimental control exchange.
//!
//! Fixed-size bodies carried inside an already authenticated TLS 1.3 HTTP/2
//! or HTTP/3 exchange. No encryption, tunneling, TLS setup, endpoint discovery,
//! 0-RTT, socket routing, or protocol fallback is implemented by this module.
//! The host must actually verify TLS, both peer identities and the HTTP
//! transport negotiation before issuing a channel lease.

#[cfg(all(target_os = "android", feature = "shift-private-h2"))]
pub mod android_host;
pub mod capsule;
#[cfg(feature = "shift-private-h2")]
pub mod h2_host;
pub mod host;
pub mod resources;
#[cfg(any(test, all(target_os = "android", feature = "shift-private-h2")))]
mod route_registry;

use ring::rand::{SecureRandom, SystemRandom};
use std::num::NonZeroU64;

pub const VERSION: u8 = 1;
pub const HELLO_LEN: usize = 40;
pub const ACCEPT_LEN: usize = 54;
pub const TCP_CONNECT: u16 = 1 << 0;
pub const CONNECT_UDP: u16 = 1 << 1;
pub const CONNECT_IP: u16 = 1 << 2;
pub const HTTP_DATAGRAM: u16 = 1 << 3;
pub const KNOWN_FEATURES: u16 = TCP_CONNECT | CONNECT_UDP | CONNECT_IP | HTTP_DATAGRAM;
pub const MIN_PAYLOAD_LIMIT: u16 = 1280;
pub const MAX_PAYLOAD_LIMIT: u16 = 4096;
const HELLO: u8 = 1;
const ACCEPT: u8 = 2;
const DATA_FEATURES: u16 = TCP_CONNECT | CONNECT_UDP | CONNECT_IP;

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum ShiftError {
    #[error("invalid control body length")]
    Length,
    #[error("unsupported control version")]
    Version,
    #[error("unexpected control message kind")]
    MessageKind,
    #[error("invalid control feature set")]
    Features,
    #[error("invalid control payload ceiling")]
    PayloadLimit,
    #[error("invalid zero control nonce or identifier")]
    Identifier,
    #[error("secure random generation failed")]
    Random,
    #[error("authenticated TLS 1.3 channel is required, without early data")]
    Authentication,
    #[error("control exchange belongs to another channel")]
    Channel,
    #[error("required capability is unavailable")]
    Unsupported,
    #[error("relay response changes requested constraints")]
    Downgrade,
    #[error("control exchange already consumed")]
    Consumed,
}

/// These are facts about the HTTP carrier, not an instruction to enable an
/// unsupported carrier. The H3 datagram variant requires independently
/// negotiated QUIC and HTTP Datagram support (RFC 9297).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Carrier {
    Http2Capsules,
    Http3Capsules,
    Http3Datagrams,
}

impl Carrier {
    fn features(self) -> u16 {
        match self {
            Self::Http3Datagrams => KNOWN_FEATURES,
            Self::Http2Capsules | Self::Http3Capsules => DATA_FEATURES,
        }
    }
}

/// Host-only process-local lease for an authenticated connection. Identity
/// must be unique for the actual connection, never from an HTTP body or
/// supplied by a peer. This type does not itself perform TLS/authentication.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChannelLease {
    id: NonZeroU64,
    carrier: Carrier,
}

impl ChannelLease {
    pub fn from_host(
        id: NonZeroU64,
        carrier: Carrier,
        tls13_verified: bool,
        server_authenticated: bool,
        client_authenticated: bool,
        early_data: bool,
    ) -> Result<Self, ShiftError> {
        if !tls13_verified || !server_authenticated || !client_authenticated || early_data {
            return Err(ShiftError::Authentication);
        }
        Ok(Self { id, carrier })
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Hello {
    nonce: [u8; 32],
    required: u16,
    optional: u16,
    payload_limit: u16,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Accept {
    nonce: [u8; 32],
    session_id: [u8; 16],
    selected: u16,
    payload_limit: u16,
}

/// Selected features and maximum application payload. This ceiling is not a
/// path-MTU assertion, not an allocated packet buffer and not proof of traffic.
/// No re-use across TLS connections is supported in v1.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Negotiated {
    channel: ChannelLease,
    session_id: [u8; 16],
    selected: u16,
    payload_limit: u16,
}

impl Negotiated {
    pub fn selected(&self) -> u16 {
        self.selected
    }

    pub fn payload_limit(&self) -> u16 {
        self.payload_limit
    }

    pub fn session_id(&self) -> &[u8; 16] {
        &self.session_id
    }

    pub fn channel(&self) -> ChannelLease {
        self.channel
    }
}

fn validate_limit(value: u16) -> Result<(), ShiftError> {
    if !(MIN_PAYLOAD_LIMIT..=MAX_PAYLOAD_LIMIT).contains(&value) {
        return Err(ShiftError::PayloadLimit);
    }
    Ok(())
}

fn validate_features(bits: u16) -> Result<(), ShiftError> {
    if bits & !KNOWN_FEATURES != 0 {
        return Err(ShiftError::Features);
    }
    Ok(())
}

fn validate_selected(bits: u16) -> Result<(), ShiftError> {
    validate_features(bits)?;
    if bits & DATA_FEATURES == 0
        || (bits & HTTP_DATAGRAM != 0 && bits & (CONNECT_UDP | CONNECT_IP) == 0)
    {
        return Err(ShiftError::Features);
    }
    Ok(())
}

fn random_id<const N: usize>() -> Result<[u8; N], ShiftError> {
    let mut value = [0; N];
    SystemRandom::new()
        .fill(&mut value)
        .map_err(|_| ShiftError::Random)?;
    if value.iter().all(|&byte| byte == 0) {
        return Err(ShiftError::Random);
    }
    Ok(value)
}

fn check_header(version: u8, kind: u8, expected: u8) -> Result<(), ShiftError> {
    if version != VERSION {
        return Err(ShiftError::Version);
    }
    if kind != expected {
        return Err(ShiftError::MessageKind);
    }
    Ok(())
}

impl Hello {
    fn new(
        nonce: [u8; 32],
        required: u16,
        optional: u16,
        payload_limit: u16,
    ) -> Result<Self, ShiftError> {
        validate_features(required)?;
        validate_features(optional)?;
        validate_selected(required | optional)?;
        if required & DATA_FEATURES == 0
            || required & optional != 0
            || (required & HTTP_DATAGRAM != 0 && required & (CONNECT_UDP | CONNECT_IP) == 0)
        {
            return Err(ShiftError::Features);
        }
        validate_limit(payload_limit)?;
        if nonce == [0; 32] {
            return Err(ShiftError::Identifier);
        }
        Ok(Self {
            nonce,
            required,
            optional,
            payload_limit,
        })
    }

    pub fn encode(&self) -> [u8; HELLO_LEN] {
        let mut body = [0; HELLO_LEN];
        body[0] = VERSION;
        body[1] = HELLO;
        body[2..34].copy_from_slice(&self.nonce);
        body[34..36].copy_from_slice(&self.required.to_be_bytes());
        body[36..38].copy_from_slice(&self.optional.to_be_bytes());
        body[38..40].copy_from_slice(&self.payload_limit.to_be_bytes());
        body
    }

    pub fn decode(body: &[u8]) -> Result<Self, ShiftError> {
        let body: &[u8; HELLO_LEN] = body.try_into().map_err(|_| ShiftError::Length)?;
        check_header(body[0], body[1], HELLO)?;
        let mut nonce = [0; 32];
        nonce.copy_from_slice(&body[2..34]);
        Self::new(
            nonce,
            u16::from_be_bytes([body[34], body[35]]),
            u16::from_be_bytes([body[36], body[37]]),
            u16::from_be_bytes([body[38], body[39]]),
        )
    }
}

impl Accept {
    fn new(
        nonce: [u8; 32],
        session_id: [u8; 16],
        selected: u16,
        payload_limit: u16,
    ) -> Result<Self, ShiftError> {
        validate_selected(selected)?;
        validate_limit(payload_limit)?;
        if nonce == [0; 32] || session_id == [0; 16] {
            return Err(ShiftError::Identifier);
        }
        Ok(Self {
            nonce,
            session_id,
            selected,
            payload_limit,
        })
    }

    pub fn encode(&self) -> [u8; ACCEPT_LEN] {
        let mut body = [0; ACCEPT_LEN];
        body[0] = VERSION;
        body[1] = ACCEPT;
        body[2..34].copy_from_slice(&self.nonce);
        body[34..50].copy_from_slice(&self.session_id);
        body[50..52].copy_from_slice(&self.selected.to_be_bytes());
        body[52..54].copy_from_slice(&self.payload_limit.to_be_bytes());
        body
    }

    pub fn decode(body: &[u8]) -> Result<Self, ShiftError> {
        let body: &[u8; ACCEPT_LEN] = body.try_into().map_err(|_| ShiftError::Length)?;
        check_header(body[0], body[1], ACCEPT)?;
        let mut nonce = [0; 32];
        let mut session_id = [0; 16];
        nonce.copy_from_slice(&body[2..34]);
        session_id.copy_from_slice(&body[34..50]);
        Self::new(
            nonce,
            session_id,
            u16::from_be_bytes([body[50], body[51]]),
            u16::from_be_bytes([body[52], body[53]]),
        )
    }
}

/// One outstanding request. Completing consumes self even on error: no retry
/// against another connection, response or downgraded feature set.
pub struct ClientControl {
    channel: ChannelLease,
    hello: Hello,
}

impl ClientControl {
    pub fn begin(
        channel: ChannelLease,
        required: u16,
        optional: u16,
        payload_limit: u16,
    ) -> Result<Self, ShiftError> {
        let hello = Hello::new(random_id()?, required, optional, payload_limit)?;
        if required & !channel.carrier.features() != 0 {
            return Err(ShiftError::Unsupported);
        }
        Ok(Self { channel, hello })
    }

    pub fn request(&self) -> [u8; HELLO_LEN] {
        self.hello.encode()
    }

    pub fn complete(self, channel: ChannelLease, body: &[u8]) -> Result<Negotiated, ShiftError> {
        if self.channel != channel {
            return Err(ShiftError::Channel);
        }
        let accept = Accept::decode(body)?;
        if accept.nonce != self.hello.nonce
            || accept.selected & self.hello.required != self.hello.required
            || accept.selected & !(self.hello.required | self.hello.optional) != 0
            || accept.selected & !channel.carrier.features() != 0
            || accept.payload_limit > self.hello.payload_limit
        {
            return Err(ShiftError::Downgrade);
        }
        Ok(Negotiated {
            channel,
            session_id: accept.session_id,
            selected: accept.selected,
            payload_limit: accept.payload_limit,
        })
    }
}

/// Exactly one attempt per authenticated channel. The host must retain one
/// instance per connection, discard it on close and never reconstruct it for
/// a retry. No resume or replay of a session on another connection.
pub struct RelayControl {
    channel: ChannelLease,
    consumed: bool,
}

impl RelayControl {
    pub fn new(channel: ChannelLease) -> Self {
        Self {
            channel,
            consumed: false,
        }
    }

    pub fn accept(
        &mut self,
        channel: ChannelLease,
        body: &[u8],
        supported: u16,
        relay_payload_limit: u16,
    ) -> Result<([u8; ACCEPT_LEN], Negotiated), ShiftError> {
        if channel != self.channel {
            return Err(ShiftError::Channel);
        }
        if self.consumed {
            return Err(ShiftError::Consumed);
        }
        self.consumed = true;
        validate_selected(supported)?;
        validate_limit(relay_payload_limit)?;
        let hello = Hello::decode(body)?;
        let mut selected =
            (hello.required | hello.optional) & supported & channel.carrier.features();
        if selected & (CONNECT_UDP | CONNECT_IP) == 0 {
            selected &= !HTTP_DATAGRAM;
        }
        if selected & hello.required != hello.required {
            return Err(ShiftError::Unsupported);
        }
        let accept = Accept::new(
            hello.nonce,
            random_id()?,
            selected,
            hello.payload_limit.min(relay_payload_limit),
        )?;
        Ok((
            accept.encode(),
            Negotiated {
                channel,
                session_id: accept.session_id,
                selected,
                payload_limit: accept.payload_limit,
            },
        ))
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod http2_fixture;

#[cfg(test)]
mod http3_fixture;
