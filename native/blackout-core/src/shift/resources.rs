//! Connection-local stream ownership and bounded resource admission for Shift.
//! Hosts create one owner after authenticated negotiation, use actual HTTP
//! request-stream identities, and close it when the transport closes. This
//! is a synchronous policy, not socket protection, destination authorization,
//! cancellation of actual I/O, or production transport integration.
use super::*;

pub const MAX_SESSION_STREAMS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FlowKind {
    Tcp,
    UdpCapsule,
    IpCapsule,
    UdpDatagram,
    IpDatagram,
}

impl FlowKind {
    fn required(self) -> u16 {
        match self {
            Self::Tcp => TCP_CONNECT,
            Self::UdpCapsule => CONNECT_UDP,
            Self::IpCapsule => CONNECT_IP,
            Self::UdpDatagram => CONNECT_UDP | HTTP_DATAGRAM,
            Self::IpDatagram => CONNECT_IP | HTTP_DATAGRAM,
        }
    }

    fn supported(self, session: Negotiated) -> bool {
        // Once DATAGRAM is selected, do not silently use reliable capsules
        // for UDP or IP. A new authenticated negotiation is required.
        session.selected() & self.required() == self.required()
            && !(matches!(self, Self::UdpCapsule | Self::IpCapsule)
                && session.selected() & HTTP_DATAGRAM != 0)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    Send,
    Receive,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Usage {
    pub records: u64,
    pub bytes: u64,
}

impl Usage {
    fn add(self, bytes: usize, budget: Self) -> Result<Self, ResourceError> {
        let bytes = self
            .bytes
            .checked_add(bytes as u64)
            .ok_or(ResourceError::Budget)?;
        let records = self.records.checked_add(1).ok_or(ResourceError::Budget)?;
        if bytes > budget.bytes || records > budget.records {
            return Err(ResourceError::Budget);
        }
        Ok(Self { records, bytes })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Policy {
    pub active_streams: usize,
    pub lifetime_streams: usize,
    /// Per-direction caps, not a throughput measurement.
    pub per_stream: Usage,
    pub per_session: Usage,
    /// Monotonic milliseconds in the host clock domain.
    pub lifetime_ms: u64,
}

impl Policy {
    fn valid(self) -> bool {
        (1..=MAX_SESSION_STREAMS).contains(&self.lifetime_streams)
            && (1..=self.lifetime_streams).contains(&self.active_streams)
            && self.per_stream.records > 0
            && self.per_stream.bytes > 0
            && self.per_stream.records <= self.per_session.records
            && self.per_stream.bytes <= self.per_session.bytes
            && self.lifetime_ms > 0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum ResourceError {
    #[error("invalid resource policy")]
    Policy,
    #[error("owner identity generation failed")]
    Identity,
    #[error("wrong authenticated connection or stream owner")]
    Owner,
    #[error("stream identity invalid or already used")]
    Stream,
    #[error("negotiated capability does not allow this flow")]
    Capability,
    #[error("session is closed, expired or has a regressed host clock")]
    Closed,
    #[error("session or stream resource budget exhausted")]
    Budget,
    #[error("record is outside negotiated payload limits")]
    Payload,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StreamLease {
    owner: [u8; 16],
    index: usize,
    stream_id: u64,
}

#[derive(Clone, Copy)]
struct Entry {
    id: u64,
    active: bool,
    kind: FlowKind,
    sent: Usage,
    received: Usage,
}

/// Fixed-capacity ledger. Closed stream IDs remain tombstoned for the
/// entire bounded connection lifetime, preventing stale/reused identities.
/// Opening scans at most 32 IDs; charging uses the lease's checked index.
pub struct SessionGate {
    session: Negotiated,
    control_stream_id: u64,
    owner: [u8; 16],
    policy: Policy,
    last_ms: u64,
    expires_ms: u64,
    closed: bool,
    used: usize,
    active: usize,
    entries: [Option<Entry>; MAX_SESSION_STREAMS],
    sent: Usage,
    received: Usage,
}

impl SessionGate {
    pub fn new(
        session: Negotiated,
        control_stream_id: u64,
        policy: Policy,
        now_ms: u64,
    ) -> Result<Self, ResourceError> {
        if !Self::valid_stream_id(session.channel().carrier, control_stream_id) {
            return Err(ResourceError::Stream);
        }
        if !policy.valid() {
            return Err(ResourceError::Policy);
        }
        let expires_ms = now_ms
            .checked_add(policy.lifetime_ms)
            .ok_or(ResourceError::Policy)?;
        Ok(Self {
            session,
            control_stream_id,
            owner: random_id().map_err(|_| ResourceError::Identity)?,
            policy,
            last_ms: now_ms,
            expires_ms,
            closed: false,
            used: 0,
            active: 0,
            entries: [None; MAX_SESSION_STREAMS],
            sent: Usage::default(),
            received: Usage::default(),
        })
    }

    fn live(&mut self, channel: ChannelLease, now_ms: u64) -> Result<(), ResourceError> {
        if channel != self.session.channel() {
            return Err(ResourceError::Owner);
        }
        if self.closed || now_ms < self.last_ms || now_ms >= self.expires_ms {
            self.invalidate();
            return Err(ResourceError::Closed);
        }
        self.last_ms = now_ms;
        Ok(())
    }

    fn invalidate(&mut self) {
        self.closed = true;
        self.active = 0;
        for entry in self.entries.iter_mut().flatten() {
            entry.active = false;
        }
    }

    fn valid_stream_id(carrier: Carrier, id: u64) -> bool {
        match carrier {
            Carrier::Http2Capsules => id != 0 && id <= 0x7fff_ffff && id & 1 == 1,
            Carrier::Http3Capsules | Carrier::Http3Datagrams => id < (1 << 62) && id & 3 == 0,
        }
    }

    /// Call only after the host authorizes the request's method, destination
    /// and actual stream ID on the authenticated connection. This gate
    /// supplements that authorization; it does not authenticate a target.
    pub fn open(
        &mut self,
        channel: ChannelLease,
        stream_id: u64,
        kind: FlowKind,
        now_ms: u64,
    ) -> Result<StreamLease, ResourceError> {
        self.live(channel, now_ms)?;
        if !kind.supported(self.session) {
            return Err(ResourceError::Capability);
        }
        if stream_id == self.control_stream_id
            || !Self::valid_stream_id(self.session.channel().carrier, stream_id)
            || self.entries[..self.used]
                .iter()
                .flatten()
                .any(|x| x.id == stream_id)
        {
            return Err(ResourceError::Stream);
        }
        if self.active >= self.policy.active_streams || self.used >= self.policy.lifetime_streams {
            return Err(ResourceError::Budget);
        }
        let index = self.used;
        self.entries[index] = Some(Entry {
            id: stream_id,
            active: true,
            kind,
            sent: Usage::default(),
            received: Usage::default(),
        });
        self.used += 1;
        self.active += 1;
        Ok(StreamLease {
            owner: self.owner,
            index,
            stream_id,
        })
    }

    fn lookup(&self, lease: StreamLease, stream_id: u64) -> Result<Entry, ResourceError> {
        if lease.owner != self.owner || lease.stream_id != stream_id {
            return Err(ResourceError::Owner);
        }
        self.entries
            .get(lease.index)
            .copied()
            .flatten()
            .filter(|entry| entry.active && entry.id == stream_id)
            .ok_or(ResourceError::Stream)
    }

    /// Reserve exactly one bounded payload operation before send or before
    /// delivering a received record. No refund on failure/cancellation.
    /// A zero-byte UDP record still costs one record; TCP must be nonempty.
    pub fn charge(
        &mut self,
        channel: ChannelLease,
        lease: StreamLease,
        stream_id: u64,
        direction: Direction,
        bytes: usize,
        now_ms: u64,
    ) -> Result<(), ResourceError> {
        self.live(channel, now_ms)?;
        let mut entry = self.lookup(lease, stream_id)?;
        if bytes > usize::from(self.session.payload_limit())
            || (bytes == 0
                && matches!(
                    entry.kind,
                    FlowKind::Tcp | FlowKind::IpCapsule | FlowKind::IpDatagram
                ))
        {
            return Err(ResourceError::Payload);
        }
        // Compute both budgets before mutating either. Rejected records
        // cannot partially debit or reset a resource bucket.
        match direction {
            Direction::Send => {
                let stream = entry.sent.add(bytes, self.policy.per_stream)?;
                let total = self.sent.add(bytes, self.policy.per_session)?;
                entry.sent = stream;
                self.sent = total;
            }
            Direction::Receive => {
                let stream = entry.received.add(bytes, self.policy.per_stream)?;
                let total = self.received.add(bytes, self.policy.per_session)?;
                entry.received = stream;
                self.received = total;
            }
        }
        self.entries[lease.index] = Some(entry);
        Ok(())
    }

    pub fn close(
        &mut self,
        channel: ChannelLease,
        lease: StreamLease,
        stream_id: u64,
        now_ms: u64,
    ) -> Result<(), ResourceError> {
        self.live(channel, now_ms)?;
        let mut entry = self.lookup(lease, stream_id)?;
        entry.active = false;
        self.entries[lease.index] = Some(entry);
        self.active -= 1;
        Ok(())
    }

    pub fn shutdown(&mut self, channel: ChannelLease) -> Result<(), ResourceError> {
        if channel != self.session.channel() {
            return Err(ResourceError::Owner);
        }
        self.invalidate();
        Ok(())
    }

    pub fn usage(&self, direction: Direction) -> Usage {
        match direction {
            Direction::Send => self.sent,
            Direction::Receive => self.received,
        }
    }

    pub fn active_streams(&self) -> usize {
        self.active
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(carrier: Carrier, flags: u16, id: u64) -> Negotiated {
        let channel = ChannelLease::from_host(
            NonZeroU64::new(id).unwrap(),
            carrier,
            true,
            true,
            true,
            false,
        )
        .unwrap();
        let client = ClientControl::begin(channel, flags, 0, 1500).unwrap();
        let mut relay = RelayControl::new(channel);
        let (body, _) = relay
            .accept(channel, &client.request(), flags, 1280)
            .unwrap();
        client.complete(channel, &body).unwrap()
    }

    fn policy() -> Policy {
        Policy {
            active_streams: 2,
            lifetime_streams: 3,
            per_stream: Usage {
                records: 3,
                bytes: 1280,
            },
            per_session: Usage {
                records: 5,
                bytes: 1600,
            },
            lifetime_ms: 100,
        }
    }

    #[test]
    fn capability_and_transport_stream_id_are_checked() {
        let s = session(
            Carrier::Http3Datagrams,
            CONNECT_UDP | HTTP_DATAGRAM | TCP_CONNECT,
            1,
        );
        let ch = s.channel();
        let mut gate = SessionGate::new(s, 0, policy(), 0).unwrap();
        assert_eq!(
            gate.open(ch, 4, FlowKind::UdpCapsule, 0),
            Err(ResourceError::Capability)
        );
        assert_eq!(
            gate.open(ch, 4, FlowKind::IpDatagram, 0),
            Err(ResourceError::Capability)
        );
        assert!(SessionGate::new(s, 1, policy(), 0).is_err());
        for invalid in [0, 1, 2, 3, 1 << 62, u64::MAX] {
            assert_eq!(
                gate.open(ch, invalid, FlowKind::UdpDatagram, 0),
                Err(ResourceError::Stream)
            );
        }
        assert!(gate.open(ch, 8, FlowKind::UdpDatagram, 0).is_ok());
        // H3 request arrival can be out of order.
        assert!(gate.open(ch, 4, FlowKind::Tcp, 0).is_ok());
        let s = session(Carrier::Http2Capsules, CONNECT_UDP, 2);
        let ch = s.channel();
        let mut gate = SessionGate::new(s, 1, policy(), 0).unwrap();
        assert_eq!(
            gate.open(ch, 3, FlowKind::UdpDatagram, 0),
            Err(ResourceError::Capability)
        );
        assert!(SessionGate::new(s, 0, policy(), 0).is_err());
        for invalid in [0, 1, 2, 1 << 31, u64::MAX] {
            assert_eq!(
                gate.open(ch, invalid, FlowKind::UdpCapsule, 0),
                Err(ResourceError::Stream)
            );
        }
        assert!(gate.open(ch, 3, FlowKind::UdpCapsule, 0).is_ok());
    }

    #[test]
    fn closed_ids_and_foreign_leases_never_reopen() {
        let s = session(Carrier::Http2Capsules, TCP_CONNECT, 1);
        let ch = s.channel();
        let wrong = session(Carrier::Http2Capsules, TCP_CONNECT, 2).channel();
        let mut gate = SessionGate::new(s, 1, policy(), 0).unwrap();
        let mut other = SessionGate::new(s, 1, policy(), 0).unwrap();
        let a = gate.open(ch, 3, FlowKind::Tcp, 1).unwrap();
        let b = other.open(ch, 3, FlowKind::Tcp, 1).unwrap();
        assert_eq!(
            gate.charge(ch, b, 3, Direction::Send, 1, 1),
            Err(ResourceError::Owner)
        );
        assert_eq!(
            gate.charge(wrong, a, 3, Direction::Send, 1, 1),
            Err(ResourceError::Owner)
        );
        assert_eq!(
            gate.charge(ch, a, 5, Direction::Send, 1, 1),
            Err(ResourceError::Owner)
        );
        assert_eq!(gate.shutdown(wrong), Err(ResourceError::Owner));
        assert!(gate.charge(ch, a, 3, Direction::Send, 1, 1).is_ok());
        assert_eq!(
            gate.open(ch, 3, FlowKind::Tcp, 1),
            Err(ResourceError::Stream)
        );
        gate.close(ch, a, 3, 1).unwrap();
        assert_eq!(
            gate.open(ch, 3, FlowKind::Tcp, 1),
            Err(ResourceError::Stream)
        );
        assert_eq!(gate.close(ch, a, 3, 1), Err(ResourceError::Stream));
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 1, 1),
            Err(ResourceError::Stream)
        );
        assert_eq!(gate.active_streams(), 0);
    }

    #[test]
    fn count_caps_and_tombstones_are_bounded() {
        let s = session(Carrier::Http2Capsules, TCP_CONNECT, 1);
        let ch = s.channel();
        let mut gate = SessionGate::new(s, 1, policy(), 0).unwrap();
        let a = gate.open(ch, 3, FlowKind::Tcp, 0).unwrap();
        let b = gate.open(ch, 5, FlowKind::Tcp, 0).unwrap();
        assert_eq!(
            gate.open(ch, 7, FlowKind::Tcp, 0),
            Err(ResourceError::Budget)
        );
        gate.close(ch, a, 3, 0).unwrap();
        let c = gate.open(ch, 7, FlowKind::Tcp, 0).unwrap();
        gate.close(ch, b, 5, 0).unwrap();
        gate.close(ch, c, 7, 0).unwrap();
        assert_eq!(
            gate.open(ch, 9, FlowKind::Tcp, 0),
            Err(ResourceError::Budget)
        );
        assert_eq!(gate.active_streams(), 0);
    }

    #[test]
    fn byte_record_direction_and_negotiated_payload_bounds_are_atomic() {
        let s = session(Carrier::Http2Capsules, CONNECT_UDP, 1);
        let ch = s.channel();
        let mut gate = SessionGate::new(s, 1, policy(), 0).unwrap();
        let a = gate.open(ch, 3, FlowKind::UdpCapsule, 0).unwrap();
        let b = gate.open(ch, 5, FlowKind::UdpCapsule, 0).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 1281, 0),
            Err(ResourceError::Payload)
        );
        gate.charge(ch, a, 3, Direction::Send, 1280, 0).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 1, 0),
            Err(ResourceError::Budget)
        );
        gate.charge(ch, a, 3, Direction::Send, 0, 0).unwrap();
        gate.charge(ch, a, 3, Direction::Send, 0, 0).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 0, 0),
            Err(ResourceError::Budget)
        );
        assert_eq!(
            gate.charge(ch, b, 5, Direction::Send, 321, 0),
            Err(ResourceError::Budget)
        );
        gate.charge(ch, b, 5, Direction::Send, 320, 0).unwrap();
        gate.charge(ch, b, 5, Direction::Send, 0, 0).unwrap();
        assert_eq!(
            gate.charge(ch, b, 5, Direction::Send, 0, 0),
            Err(ResourceError::Budget)
        );
        assert_eq!(
            gate.usage(Direction::Send),
            Usage {
                records: 5,
                bytes: 1600
            }
        );
        assert_eq!(gate.usage(Direction::Receive), Usage::default());
        gate.charge(ch, a, 3, Direction::Receive, 1280, 0).unwrap();
        assert_eq!(
            gate.usage(Direction::Receive),
            Usage {
                records: 1,
                bytes: 1280
            }
        );
    }

    #[test]
    fn clock_expiry_shutdown_and_invalid_policy_fail_closed() {
        let s = session(Carrier::Http2Capsules, TCP_CONNECT, 1);
        let ch = s.channel();
        assert!(SessionGate::new(
            s,
            1,
            Policy {
                active_streams: 0,
                ..policy()
            },
            0
        )
        .is_err());
        assert!(SessionGate::new(
            s,
            1,
            Policy {
                lifetime_streams: 33,
                ..policy()
            },
            0
        )
        .is_err());
        assert!(SessionGate::new(s, 1, policy(), u64::MAX).is_err());
        let mut gate = SessionGate::new(s, 1, policy(), 10).unwrap();
        let a = gate.open(ch, 3, FlowKind::Tcp, 10).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 0, 10),
            Err(ResourceError::Payload)
        );
        gate.charge(ch, a, 3, Direction::Send, 1, 109).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 1, 110),
            Err(ResourceError::Closed)
        );
        assert_eq!(gate.active_streams(), 0);
        assert_eq!(
            gate.open(ch, 5, FlowKind::Tcp, 110),
            Err(ResourceError::Closed)
        );
        let mut gate = SessionGate::new(s, 1, policy(), 10).unwrap();
        let a = gate.open(ch, 3, FlowKind::Tcp, 11).unwrap();
        assert_eq!(
            gate.charge(ch, a, 3, Direction::Send, 1, 10),
            Err(ResourceError::Closed)
        );
        assert_eq!(
            gate.open(ch, 5, FlowKind::Tcp, 12),
            Err(ResourceError::Closed)
        );
        let mut gate = SessionGate::new(s, 1, policy(), 0).unwrap();
        gate.open(ch, 3, FlowKind::Tcp, 0).unwrap();
        gate.shutdown(ch).unwrap();
        gate.shutdown(ch).unwrap();
        assert_eq!(gate.active_streams(), 0);
        assert_eq!(
            gate.open(ch, 5, FlowKind::Tcp, 0),
            Err(ResourceError::Closed)
        );
    }
}
