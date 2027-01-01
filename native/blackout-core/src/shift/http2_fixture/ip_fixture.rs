//! Private CONNECT-IP packet-path fixture. Complete synthetic IPv4 and IPv6
//! UDP packets traverse authenticated HTTP/2 DATAGRAM capsules into a bounded
//! in-memory virtual endpoint. There is no TUN, raw socket, kernel route,
//! DNS lookup, external forwarding or production IP capability.

use super::super::resources::{Direction, FlowKind, Policy, ResourceError, SessionGate, Usage};
use super::udp_fixture::{
    datagram_payload, has_capsules, send_capsule, CapsuleReader, CAPSULE_HEADER,
};
use super::*;
use smoltcp::{
    phy::ChecksumCapabilities,
    wire::{
        IpAddress, IpProtocol, Ipv4Address, Ipv4Packet, Ipv4Repr, Ipv6Address, Ipv6Packet,
        Ipv6Repr, UdpPacket, UdpRepr,
    },
};
use std::{cell::Cell, rc::Rc, time::Instant};
use tokio::sync::{mpsc, oneshot};

const PATH: &str = "/.well-known/masque/ip/*/17/";
const IP_URI: &str = "https://shift.test/.well-known/masque/ip/*/17/";
const MAX_PACKET: usize = 1400;
const MAX_PACKETS: usize = 32;
const MAX_BYTES: usize = 16 * 1024;
const SRC_PORT: u16 = 49152;
const DST_PORT: u16 = 4433;

#[derive(Clone, Copy)]
enum IpMode {
    Valid,
    WrongPath,
    WrongProtocol,
    MissingFeature,
    WrongSource,
    WrongV6Source,
    WrongDestination,
    WrongPort,
    BadIpChecksum,
    BadUdpChecksum,
    BadV6Checksum,
    Fragment,
    Extension,
    Trailing,
    HopExpired,
    V6HopExpired,
    Oversized,
    CountLimit,
    ByteLimit,
    ClientBudget,
}

fn flow_policy(mode: IpMode, client: bool) -> Policy {
    // The explicit adversarial fixture modes intentionally allow one extra
    // packet or maximum packet worth of bytes on the client only, to test
    // independent relay refusal before virtual delivery.
    let records = if client && matches!(mode, IpMode::ClientBudget) {
        4
    } else if client && matches!(mode, IpMode::CountLimit) {
        MAX_PACKETS + 1
    } else {
        MAX_PACKETS
    };
    let bytes = if client && matches!(mode, IpMode::ByteLimit) {
        MAX_BYTES + MAX_PACKET
    } else {
        MAX_BYTES
    };
    let usage = Usage {
        records: records as u64,
        bytes: bytes as u64,
    };
    Policy {
        active_streams: 1,
        lifetime_streams: 1,
        per_stream: usage,
        per_session: usage,
        lifetime_ms: LIMIT.as_millis() as u64,
    }
}

fn elapsed_ms(start: Instant) -> u64 {
    start.elapsed().as_millis().min(u128::from(u64::MAX)) as u64
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct PacketBudget {
    count: usize,
    bytes: usize,
}

impl PacketBudget {
    fn admit(&mut self, packet: &[u8], ceiling: usize) -> Result<()> {
        let next = self
            .bytes
            .checked_add(packet.len())
            .ok_or(FixtureError::Body)?;
        if packet.len() > ceiling || self.count >= MAX_PACKETS || next > MAX_BYTES {
            return Err(FixtureError::Body);
        }
        self.count += 1;
        self.bytes = next;
        Ok(())
    }
}

// Out-of-band, static fixture addresses, from documentation-only prefixes.
// The endpoint authorizes exactly these source / destination and UDP ports.
fn addresses(v6: bool, inbound_reply: bool) -> (IpAddress, IpAddress) {
    let (source, destination) = if v6 {
        (
            IpAddress::Ipv6(Ipv6Address::new(0x2001, 0xdb8, 1, 0, 0, 0, 0, 10)),
            IpAddress::Ipv6(Ipv6Address::new(0x2001, 0xdb8, 2, 0, 0, 0, 0, 20)),
        )
    } else {
        (
            IpAddress::Ipv4(Ipv4Address::new(192, 0, 2, 10)),
            IpAddress::Ipv4(Ipv4Address::new(198, 51, 100, 20)),
        )
    };
    if inbound_reply {
        (destination, source)
    } else {
        (source, destination)
    }
}

struct Parsed<'a> {
    source: IpAddress,
    destination: IpAddress,
    src_port: u16,
    dst_port: u16,
    hop: u8,
    data: &'a [u8],
}

/// Strict narrow fixture parser. No IPv4 options/fragments, IPv6 extension
/// headers or jumbograms; exact total and UDP lengths and verified checksums.
/// Unimplemented packet shapes fail closed rather than falling through to
/// another engine or the host network.
fn parse(bytes: &[u8]) -> Result<Parsed<'_>> {
    let first = *bytes.first().ok_or(FixtureError::Body)?;
    let (source, destination, hop, udp_bytes) = match first >> 4 {
        4 => {
            let packet = Ipv4Packet::new_checked(bytes).map_err(|_| FixtureError::Body)?;
            if packet.header_len() != 20
                || usize::from(packet.total_len()) != bytes.len()
                || packet.more_frags()
                || packet.frag_offset() != 0
                || bytes[6] & 0x80 != 0
                || packet.next_header() != IpProtocol::Udp
                || !packet.verify_checksum()
            {
                return Err(FixtureError::Body);
            }
            (
                IpAddress::Ipv4(packet.src_addr()),
                IpAddress::Ipv4(packet.dst_addr()),
                packet.hop_limit(),
                packet.payload(),
            )
        }
        6 => {
            let packet = Ipv6Packet::new_checked(bytes).map_err(|_| FixtureError::Body)?;
            if packet.total_len() != bytes.len() || packet.next_header() != IpProtocol::Udp {
                return Err(FixtureError::Body);
            }
            (
                IpAddress::Ipv6(packet.src_addr()),
                IpAddress::Ipv6(packet.dst_addr()),
                packet.hop_limit(),
                packet.payload(),
            )
        }
        _ => return Err(FixtureError::Body),
    };
    let udp = UdpPacket::new_checked(udp_bytes).map_err(|_| FixtureError::Body)?;
    if usize::from(udp.len()) != udp_bytes.len()
        || udp.checksum() == 0
        || !udp.verify_checksum(&source, &destination)
        || hop == 0
    {
        return Err(FixtureError::Body);
    }
    Ok(Parsed {
        source,
        destination,
        src_port: udp.src_port(),
        dst_port: udp.dst_port(),
        hop,
        data: udp.payload(),
    })
}

fn validate_route(packet: &Parsed<'_>, reply: bool) -> Result<()> {
    let v6 = matches!(packet.source, IpAddress::Ipv6(_));
    let (source, destination) = addresses(v6, reply);
    let (src_port, dst_port) = if reply {
        (DST_PORT, SRC_PORT)
    } else {
        (SRC_PORT, DST_PORT)
    };
    if packet.source != source
        || packet.destination != destination
        || packet.src_port != src_port
        || packet.dst_port != dst_port
    {
        return Err(FixtureError::Request);
    }
    Ok(())
}

fn routed(mut bytes: Vec<u8>, reply: bool) -> Result<Vec<u8>> {
    let parsed = parse(&bytes)?;
    validate_route(&parsed, reply)?;
    if parsed.hop <= 1 {
        return Err(FixtureError::Body);
    }
    let next_hop = parsed.hop - 1;
    if bytes[0] >> 4 == 4 {
        let mut packet = Ipv4Packet::new_unchecked(&mut bytes);
        packet.set_hop_limit(next_hop);
        packet.fill_checksum();
    } else {
        Ipv6Packet::new_unchecked(&mut bytes).set_hop_limit(next_hop);
    }
    Ok(bytes)
}

fn packet(
    source: IpAddress,
    destination: IpAddress,
    ports: (u16, u16),
    data: &[u8],
    hop: u8,
) -> Vec<u8> {
    let checksums = ChecksumCapabilities::default();
    let udp_len = 8 + data.len();
    let (mut bytes, header): (Vec<u8>, usize) = match (source, destination) {
        (IpAddress::Ipv4(src), IpAddress::Ipv4(dst)) => {
            let repr = Ipv4Repr {
                src_addr: src,
                dst_addr: dst,
                next_header: IpProtocol::Udp,
                payload_len: udp_len,
                hop_limit: hop,
            };
            let header = repr.buffer_len();
            let mut bytes = vec![0; header + udp_len];
            repr.emit(&mut Ipv4Packet::new_unchecked(&mut bytes), &checksums);
            (bytes, header)
        }
        (IpAddress::Ipv6(src), IpAddress::Ipv6(dst)) => {
            let repr = Ipv6Repr {
                src_addr: src,
                dst_addr: dst,
                next_header: IpProtocol::Udp,
                payload_len: udp_len,
                hop_limit: hop,
            };
            let header = repr.buffer_len();
            let mut bytes = vec![0; header + udp_len];
            repr.emit(&mut Ipv6Packet::new_unchecked(&mut bytes));
            (bytes, header)
        }
        _ => panic!("fixture address family mismatch"),
    };
    let repr = UdpRepr {
        src_port: ports.0,
        dst_port: ports.1,
    };
    repr.emit(
        &mut UdpPacket::new_unchecked(&mut bytes[header..]),
        &source,
        &destination,
        data.len(),
        |buf| buf.copy_from_slice(data),
        &checksums,
    );
    bytes
}

struct PacketJob {
    bytes: Vec<u8>,
    reply: oneshot::Sender<Result<Vec<u8>>>,
}

async fn virtual_endpoint(
    mut jobs: mpsc::Receiver<PacketJob>,
    delivered: Rc<Cell<PacketBudget>>,
) -> Result<()> {
    while let Some(job) = jobs.recv().await {
        let parsed = parse(&job.bytes)?;
        validate_route(&parsed, false)?;
        if parsed.hop != 63 {
            return Err(FixtureError::Body);
        }
        let mut budget = delivered.get();
        budget.admit(&job.bytes, MAX_PACKET)?;
        delivered.set(budget);
        // An independent userspace UDP/IP echo peer. The raw packet reaches
        // this virtual queue; neither the relay nor the peer opens an OS
        // network socket for the synthetic destination addresses.
        let response = packet(
            parsed.destination,
            parsed.source,
            (parsed.dst_port, parsed.src_port),
            parsed.data,
            64,
        );
        job.reply
            .send(Ok(response))
            .map_err(|_| FixtureError::Closed)?;
    }
    Ok(())
}

fn check_request(selected: u16, request: &Request<()>) -> Result<()> {
    if selected & CONNECT_IP == 0
        || request.method() != Method::CONNECT
        || request.uri().scheme_str() != Some("https")
        || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
        || request
            .uri()
            .path_and_query()
            .map(http::uri::PathAndQuery::as_str)
            != Some(PATH)
        || request
            .extensions()
            .get::<h2::ext::Protocol>()
            .map(h2::ext::Protocol::as_str)
            != Some("connect-ip")
        || !has_capsules(request.headers())
        || request.headers().contains_key(header::CONTENT_LENGTH)
        || request.headers().contains_key(header::TRANSFER_ENCODING)
    {
        return Err(FixtureError::Request);
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct IpReceipt {
    sent: PacketBudget,
    received: PacketBudget,
    session_id: [u8; 16],
}

async fn relay_packets(
    session: Negotiated,
    control_stream_id: u64,
    request: Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    jobs: mpsc::Sender<PacketJob>,
) -> Result<IpReceipt> {
    let (parts, body) = request.into_parts();
    check_request(session.selected(), &Request::from_parts(parts, ()))?;
    let start = Instant::now();
    let channel = session.channel();
    let stream_id = u64::from(body.stream_id().as_u32());
    let mut gate = SessionGate::new(
        session,
        control_stream_id,
        flow_policy(IpMode::Valid, false),
        0,
    )?;
    let flow = gate.open(channel, stream_id, FlowKind::IpCapsule, elapsed_ms(start))?;
    let response = Response::builder()
        .status(StatusCode::OK)
        .header(CAPSULE_HEADER, "?1")
        .body(())?;
    let mut stream = respond.send_response(response, false)?;
    let limit = usize::from(session.payload_limit()).min(MAX_PACKET);
    let mut reader = CapsuleReader::with_limit(body, limit)?;
    let mut received = PacketBudget::default();
    let mut sent = PacketBudget::default();
    while let Some(bytes) = reader.next_datagram().await? {
        gate.charge(
            channel,
            flow,
            stream_id,
            Direction::Receive,
            bytes.len(),
            elapsed_ms(start),
        )?;
        received.admit(&bytes, limit)?;
        let bytes = routed(bytes, false)?;
        let (tx, rx) = oneshot::channel();
        jobs.send(PacketJob { bytes, reply: tx })
            .await
            .map_err(|_| FixtureError::Closed)?;
        let reply = routed(rx.await.map_err(|_| FixtureError::Closed)??, true)?;
        gate.charge(
            channel,
            flow,
            stream_id,
            Direction::Send,
            reply.len(),
            elapsed_ms(start),
        )?;
        sent.admit(&reply, limit)?;
        send_capsule(&mut stream, datagram_payload(&reply, limit)?).await?;
    }
    stream.send_data(Bytes::new(), true)?;
    gate.close(channel, flow, stream_id, elapsed_ms(start))?;
    assert_eq!(
        gate.usage(Direction::Receive),
        Usage {
            records: received.count as u64,
            bytes: received.bytes as u64
        }
    );
    assert_eq!(
        gate.usage(Direction::Send),
        Usage {
            records: sent.count as u64,
            bytes: sent.bytes as u64
        }
    );
    gate.shutdown(channel)?;
    Ok(IpReceipt {
        received,
        sent,
        session_id: *session.session_id(),
    })
}

async fn relay_ip(
    io: RetainedIo<TcpStream>,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    jobs: mpsc::Sender<PacketJob>,
    confirmed: oneshot::Receiver<()>,
) -> Result<IpReceipt> {
    let tls = TlsAcceptor::from(config).accept(io).await?;
    let conn = tls.get_ref().1;
    check_tls(conn.protocol_version(), conn.alpn_protocol())?;
    if conn.peer_certificates().and_then(|certs| certs.first()) != Some(&allowed) {
        return Err(FixtureError::ClientIdentity);
    }
    let mut h2 = h2::server::Builder::new()
        .max_concurrent_streams(1)
        .max_header_list_size(4096)
        .initial_window_size(4096)
        .enable_connect_protocol()
        .handshake(tls)
        .await?;
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    let control_stream_id = u64::from(request.body().stream_id().as_u32());
    let control = relay_request(request, respond, CONNECT_IP);
    tokio::pin!(control);
    let session = tokio::select! { biased; result = &mut control => result?, _ = h2.accept() => return Err(FixtureError::Request) };
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    h2.graceful_shutdown();
    let transfer = relay_packets(session, control_stream_id, request, respond, jobs);
    tokio::pin!(transfer);
    let receipt = tokio::select! { biased; result = &mut transfer => result?, _ = h2.accept() => return Err(FixtureError::Request) };
    let (confirmed, closed) = tokio::join!(confirmed, poll_fn(|cx| h2.poll_closed(cx)));
    confirmed.map_err(|_| FixtureError::Closed)?;
    closed?;
    Ok(receipt)
}

fn packets(mode: IpMode) -> Vec<Vec<u8>> {
    let cases = match mode {
        IpMode::CountLimit => vec![(false, 0); MAX_PACKETS + 1],
        IpMode::ByteLimit => vec![(true, 1352); MAX_BYTES / MAX_PACKET + 1],
        IpMode::Valid | IpMode::ClientBudget => vec![
            (false, 0),
            (true, 0),
            (false, 1),
            (true, 1),
            (false, 1252),
            (true, 1232),
            (false, 1372),
            (true, 1352),
        ],
        _ => vec![(
            matches!(
                mode,
                IpMode::Extension
                    | IpMode::WrongV6Source
                    | IpMode::BadV6Checksum
                    | IpMode::V6HopExpired
            ),
            32,
        )],
    };
    cases
        .into_iter()
        .enumerate()
        .map(|(index, (v6, size))| {
            let (mut source, mut destination) = addresses(v6, false);
            let mut ports = (SRC_PORT, DST_PORT);
            if matches!(mode, IpMode::WrongSource) {
                source = IpAddress::Ipv4(Ipv4Address::new(192, 0, 2, 99));
            }
            if matches!(mode, IpMode::WrongV6Source) {
                source = IpAddress::Ipv6(Ipv6Address::new(0x2001, 0xdb8, 1, 0, 0, 0, 0, 99));
            }
            if matches!(mode, IpMode::WrongDestination) {
                destination = IpAddress::Ipv4(Ipv4Address::new(198, 51, 100, 99));
            }
            if matches!(mode, IpMode::WrongPort) {
                ports.1 = 1;
            }
            let size = if matches!(mode, IpMode::Oversized) {
                1373
            } else {
                size
            };
            let data: Vec<u8> = (0..size)
                .map(|i| ((index * 17 + i * 29) % 256) as u8)
                .collect();
            let mut bytes = packet(
                source,
                destination,
                ports,
                &data,
                if matches!(mode, IpMode::HopExpired | IpMode::V6HopExpired) {
                    1
                } else {
                    64
                },
            );
            match mode {
                IpMode::BadIpChecksum => bytes[10] ^= 1,
                IpMode::BadUdpChecksum => bytes[26] ^= 1,
                IpMode::BadV6Checksum => bytes[46] ^= 1,
                IpMode::Fragment => {
                    let mut ipv4 = Ipv4Packet::new_unchecked(&mut bytes);
                    ipv4.set_more_frags(true);
                    ipv4.fill_checksum();
                }
                IpMode::Extension => bytes[6] = 44,
                IpMode::Trailing => bytes.push(0),
                _ => {}
            }
            bytes
        })
        .collect()
}

async fn client_ip(
    io: RetainedIo<TcpStream>,
    config: Arc<ClientConfig>,
    name: ServerName<'static>,
    mode: IpMode,
    confirmed: oneshot::Sender<()>,
) -> Result<IpReceipt> {
    let tls = TlsConnector::from(config).connect(name, io).await?;
    let conn = tls.get_ref().1;
    check_tls(conn.protocol_version(), conn.alpn_protocol())?;
    if conn.peer_certificates().is_none() {
        return Err(FixtureError::Authentication);
    }
    let (mut h2, driver) = h2::client::Builder::new()
        .initial_window_size(4096)
        .max_header_list_size(4096)
        .handshake(tls)
        .await?;
    let work = async {
        let channel = ChannelLease::from_host(
            NonZeroU64::new(1).unwrap(),
            Carrier::Http2Capsules,
            true,
            true,
            true,
            false,
        )?;
        let required = if matches!(mode, IpMode::MissingFeature) {
            CONNECT_UDP
        } else {
            CONNECT_IP
        };
        let control = ClientControl::begin(channel, required, 0, 1500)?;
        let headers = Request::builder()
            .method(Method::POST)
            .uri(CONTROL_URI)
            .header(header::CONTENT_TYPE, BODY_TYPE)
            .header(header::CONTENT_LENGTH, HELLO_LEN)
            .body(())?;
        let (response, mut stream) = h2.send_request(headers, false)?;
        let control_stream_id = u64::from(stream.stream_id().as_u32());
        stream.send_data(Bytes::copy_from_slice(&control.request()), true)?;
        let response = response.await?;
        if response.status() != StatusCode::OK || !exact_headers(response.headers(), ACCEPT_LEN) {
            return Err(FixtureError::Request);
        }
        let session = control.complete(
            channel,
            &fixed_body::<ACCEPT_LEN>(response.into_body()).await?,
        )?;
        let mut sender = h2.clone().ready().await?;
        if !sender.is_extended_connect_protocol_enabled() {
            return Err(FixtureError::Request);
        }
        let headers = Request::builder()
            .method(Method::CONNECT)
            .uri(if matches!(mode, IpMode::WrongPath) {
                "https://shift.test/.well-known/masque/ip/*/*/"
            } else {
                IP_URI
            })
            .extension(h2::ext::Protocol::from_static(
                if matches!(mode, IpMode::WrongProtocol) {
                    "connect-udp"
                } else {
                    "connect-ip"
                },
            ))
            .header(CAPSULE_HEADER, "?1")
            .body(())?;
        let (response, mut stream) = sender.send_request(headers, false)?;
        let response = response.await?;
        if response.status() != StatusCode::OK || !has_capsules(response.headers()) {
            return Err(FixtureError::Request);
        }
        let start = Instant::now();
        let stream_id = u64::from(stream.stream_id().as_u32());
        let mut gate = SessionGate::new(session, control_stream_id, flow_policy(mode, true), 0)?;
        let flow = gate.open(channel, stream_id, FlowKind::IpCapsule, elapsed_ms(start))?;
        let mut reader = CapsuleReader::with_limit(response.into_body(), MAX_PACKET)?;
        let mut received = PacketBudget::default();
        let mut sent = PacketBudget::default();
        for bytes in packets(mode) {
            // The malformed fixture must get as far as relay admission. The
            // oversized one uses a valid Capsule with a 1401-byte IP body,
            // constructed from exact standard header, never network input.
            let encoded = if matches!(mode, IpMode::Oversized) {
                let mut encoded = vec![0, 0x45, 0x7a, 0]; // len=1402, context 0
                encoded.extend_from_slice(&bytes);
                encoded
            } else {
                gate.charge(
                    channel,
                    flow,
                    stream_id,
                    Direction::Send,
                    bytes.len(),
                    elapsed_ms(start),
                )?;
                datagram_payload(&bytes, MAX_PACKET)?
            };
            send_capsule(&mut stream, encoded).await?;
            let reply = reader.next_datagram().await?.ok_or(FixtureError::Closed)?;
            gate.charge(
                channel,
                flow,
                stream_id,
                Direction::Receive,
                reply.len(),
                elapsed_ms(start),
            )?;
            let original = parse(&bytes)?;
            let response = parse(&reply)?;
            validate_route(&response, true)?;
            if response.hop != 63
                || original.data != response.data
                || original.source != response.destination
                || original.destination != response.source
            {
                return Err(FixtureError::Body);
            }
            sent.admit(&bytes, MAX_PACKET)?;
            received.admit(&reply, MAX_PACKET)?;
        }
        stream.send_data(Bytes::new(), true)?;
        if reader.next_datagram().await?.is_some() {
            return Err(FixtureError::Body);
        }
        gate.close(channel, flow, stream_id, elapsed_ms(start))?;
        assert_eq!(
            gate.usage(Direction::Receive),
            Usage {
                records: received.count as u64,
                bytes: received.bytes as u64
            }
        );
        assert_eq!(
            gate.usage(Direction::Send),
            Usage {
                records: sent.count as u64,
                bytes: sent.bytes as u64
            }
        );
        gate.shutdown(channel)?;
        confirmed.send(()).map_err(|_| FixtureError::Closed)?;
        Ok(IpReceipt {
            received,
            sent,
            session_id: *session.session_id(),
        })
    };
    let mut work = Box::pin(work);
    let mut driver = Box::pin(driver);
    tokio::select! {
        biased;
        result = &mut work => {let result = result?; drop(work); driver.await?; Ok(result)}
        closed = &mut driver => {let result = work.await?; closed?; Ok(result)}
    }
}

struct Outcome {
    client: Result<IpReceipt>,
    relay: Result<IpReceipt>,
    delivered: PacketBudget,
}

async fn exercise(mode: IpMode) -> Outcome {
    let fixture = fixture(ClientMode::Allowed);
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let addr = listener.local_addr().unwrap();
    let (client, relay) = timeout(LIMIT, async {
        tokio::join!(TcpStream::connect(addr), listener.accept())
    })
    .await
    .unwrap();
    let client_owner = Rc::new(std::cell::RefCell::new(client.unwrap()));
    let (relay, peer) = relay.unwrap();
    assert!(peer.ip().is_loopback());
    let relay_owner = Rc::new(std::cell::RefCell::new(relay));
    drop(listener);
    let delivered = Rc::new(Cell::new(PacketBudget::default()));
    let (jobs, receiver) = mpsc::channel(1);
    let (tx, rx) = oneshot::channel();
    let linked = async {
        let mut client = Box::pin(client_ip(
            RetainedIo(client_owner.clone()),
            fixture.client,
            fixture.server_name,
            mode,
            tx,
        ));
        let mut relay = Box::pin(relay_ip(
            RetainedIo(relay_owner.clone()),
            fixture.server,
            fixture.allowed_leaf,
            jobs,
            rx,
        ));
        tokio::select! {
            result = &mut client => {
                drop(client);
                assert_eq!(Rc::strong_count(&client_owner),1);
                let held = if result.is_ok(){Some(client_owner)}else{drop(client_owner);None};
                let relay = relay.await;
                assert_eq!(Rc::strong_count(&relay_owner),1);
                drop(held); (result,relay)
            }
            result = &mut relay => {
                drop(relay);
                assert_eq!(Rc::strong_count(&relay_owner),1);
                let held = if result.is_ok(){Some(relay_owner)}else{drop(relay_owner);None};
                let client = client.await;
                assert_eq!(Rc::strong_count(&client_owner),1);
                drop(held); (client,result)
            }
        }
    };
    let ((client, relay), endpoint) = timeout(LIMIT, async {
        tokio::join!(linked, virtual_endpoint(receiver, delivered.clone()))
    })
    .await
    .expect("bounded IP fixture did not settle");
    endpoint.expect("invalid packet delivered to virtual endpoint");
    Outcome {
        client,
        relay,
        delivered: delivered.get(),
    }
}

#[tokio::test]
async fn complete_ipv4_and_ipv6_packets_cross_authenticated_capsules_to_virtual_peer() {
    let outcome = exercise(IpMode::Valid).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    let expected = packets(IpMode::Valid);
    let budget = PacketBudget {
        count: expected.len(),
        bytes: expected.iter().map(Vec::len).sum(),
    };
    assert_eq!(client.sent, budget);
    assert_eq!(client.received, budget);
    assert_eq!(relay.sent, budget);
    assert_eq!(relay.received, budget);
    assert_eq!(outcome.delivered, budget);
    assert_eq!(relay.session_id, client.session_id);
}

#[tokio::test]
async fn wrong_route_protocol_or_missing_capability_never_delivers_a_packet() {
    for mode in [
        IpMode::WrongPath,
        IpMode::WrongProtocol,
        IpMode::MissingFeature,
        IpMode::WrongSource,
        IpMode::WrongV6Source,
        IpMode::WrongDestination,
        IpMode::WrongPort,
    ] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.delivered, PacketBudget::default());
    }
}

#[tokio::test]
async fn malformed_or_unsupported_ip_packet_shapes_never_reach_virtual_endpoint() {
    for mode in [
        IpMode::BadIpChecksum,
        IpMode::BadUdpChecksum,
        IpMode::BadV6Checksum,
        IpMode::Fragment,
        IpMode::Extension,
        IpMode::Trailing,
        IpMode::HopExpired,
        IpMode::V6HopExpired,
        IpMode::Oversized,
    ] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(matches!(outcome.relay, Err(FixtureError::Body)));
        assert_eq!(outcome.delivered, PacketBudget::default());
    }
}

#[tokio::test]
async fn ip_packet_count_and_byte_ceilings_are_enforced_before_virtual_delivery() {
    for mode in [IpMode::CountLimit, IpMode::ByteLimit] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(matches!(
            outcome.relay,
            Err(FixtureError::Resource(ResourceError::Budget))
        ));
        assert!(outcome.delivered.count <= MAX_PACKETS);
        assert!(outcome.delivered.bytes <= MAX_BYTES);
        if matches!(mode, IpMode::CountLimit) {
            assert_eq!(outcome.delivered.count, MAX_PACKETS);
        } else {
            assert_eq!(outcome.delivered.bytes, MAX_BYTES / MAX_PACKET * MAX_PACKET);
        }
    }
}

#[tokio::test]
async fn client_ip_budget_blocks_fifth_packet_before_virtual_delivery() {
    let outcome = exercise(IpMode::ClientBudget).await;
    assert!(matches!(
        outcome.client,
        Err(FixtureError::Resource(ResourceError::Budget))
    ));
    assert!(outcome.relay.is_err());
    assert_eq!(
        outcome.delivered,
        PacketBudget {
            count: 4,
            bytes: 154
        }
    );
}

#[test]
fn strict_packet_parser_refuses_every_truncated_prefix_and_preserves_hop_checksum() {
    for original in packets(IpMode::Valid) {
        for size in 0..original.len() {
            assert!(parse(&original[..size]).is_err());
        }
        let forward = routed(original, false).unwrap();
        let parsed = parse(&forward).unwrap();
        assert_eq!(parsed.hop, 63);
        validate_route(&parsed, false).unwrap();
    }
}
