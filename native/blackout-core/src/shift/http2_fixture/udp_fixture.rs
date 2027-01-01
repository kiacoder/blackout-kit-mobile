//! Private CONNECT-UDP fixture. RFC 9297 DATAGRAM Capsules on an RFC 9298
//! extended CONNECT over real authenticated H2, targeting only a single
//! host-owned numeric loopback UDP echo socket. No unreliable H3 Datagrams,
//! arbitrary destination, DNS, external traffic or runtime VPN integration.

use super::super::capsule as codec;
use super::super::resources::{Direction, FlowKind, Policy, ResourceError, SessionGate, Usage};
use super::tcp_fixture::send_chunk;
use super::*;
use std::{cell::Cell, net::SocketAddr, rc::Rc, time::Instant};
use tokio::net::UdpSocket;

const MAX_UDP: usize = 1200;
const MAX_DATAGRAM: usize = 1400;
const MAX_CAPSULE: usize = MAX_DATAGRAM + 8;
const MAX_DATAGRAMS: usize = 32;
const MAX_BYTES: usize = 16 * 1024;
const MAX_CAPSULES: usize = 48;
pub(super) const CAPSULE_HEADER: &str = "capsule-protocol";
const UDP_WAIT: Duration = Duration::from_secs(1);

#[derive(Clone, Copy)]
enum UdpMode {
    Valid,
    WrongTarget,
    WrongProtocol,
    NoCapsuleHeader,
    NoExtendedSetting,
    UnsupportedFeature,
    Oversized,
    Truncated,
    HugeLength,
    UnknownFlood,
    CountLimit,
    ByteLimit,
    DropEcho,
    ClientBudget,
}

fn flow_policy(mode: UdpMode, client: bool) -> Policy {
    // The two explicit adversarial fixture modes intentionally send exactly
    // one over-budget record to prove relay refusal, never to an external
    // target. Normal client and relay use the same 32/16KiB ceiling.
    let records = if client && matches!(mode, UdpMode::ClientBudget) {
        4
    } else if client && matches!(mode, UdpMode::CountLimit) {
        MAX_DATAGRAMS + 1
    } else {
        MAX_DATAGRAMS
    };
    let bytes = if client && matches!(mode, UdpMode::ByteLimit) {
        MAX_BYTES + MAX_UDP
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
struct DatagramBudget {
    count: usize,
    bytes: usize,
}

impl DatagramBudget {
    fn admit(&mut self, bytes: usize) -> Result<()> {
        let next = self.bytes.checked_add(bytes).ok_or(FixtureError::Body)?;
        if bytes > MAX_UDP || self.count >= MAX_DATAGRAMS || next > MAX_BYTES {
            return Err(FixtureError::Body);
        }
        self.count += 1;
        self.bytes = next;
        Ok(())
    }
}

// QUIC variable-length integers (RFC 9000), shortest form for local encoding;
// all four legal widths accepted by the decoder, even non-minimal forms.
fn encode_varint(value: u64, out: &mut Vec<u8>) -> Result<()> {
    let mut encoded = [0; 8];
    let len = codec::encode_varint(value, &mut encoded).map_err(|_| FixtureError::Body)?;
    out.extend_from_slice(&encoded[..len]);
    Ok(())
}

fn decode_varint(bytes: &[u8]) -> Result<(u64, usize)> {
    codec::decode_varint(bytes).map_err(|_| FixtureError::Body)
}

fn capsule(kind: u64, body: &[u8]) -> Result<Vec<u8>> {
    if body.len() > MAX_CAPSULE {
        return Err(FixtureError::Body);
    }
    let mut encoded = Vec::with_capacity(16 + body.len());
    encode_varint(kind, &mut encoded)?;
    encode_varint(body.len() as u64, &mut encoded)?;
    encoded.extend_from_slice(body);
    Ok(encoded)
}

fn udp_payload(value: &[u8]) -> Result<Vec<u8>> {
    datagram_payload(value, MAX_UDP)
}

pub(super) fn datagram_payload(value: &[u8], limit: usize) -> Result<Vec<u8>> {
    if limit > MAX_DATAGRAM || value.len() > limit {
        return Err(FixtureError::Body);
    }
    let mut encoded = [0; MAX_CAPSULE + codec::MAX_HEADER];
    let len = codec::encode_datagram(value, limit, &mut encoded).map_err(|_| FixtureError::Body)?;
    Ok(encoded[..len].to_vec())
}

pub(super) async fn send_capsule(
    stream: &mut h2::SendStream<Bytes>,
    encoded: Vec<u8>,
) -> Result<()> {
    // Deliberately split the header across HTTP/2 DATA calls. Never assume
    // underlying frame boundaries coincide with the Capsule Protocol.
    let mut bytes = Bytes::from(encoded);
    if !bytes.is_empty() {
        send_chunk(stream, bytes.split_to(1)).await?;
        send_chunk(stream, bytes).await?;
    }
    Ok(())
}

pub(super) struct CapsuleReader {
    stream: h2::RecvStream,
    remaining: Bytes,
    decoder: codec::CapsuleDecoder,
    ended: bool,
}

impl CapsuleReader {
    fn new(stream: h2::RecvStream) -> Self {
        Self::with_limit(stream, MAX_UDP).expect("fixed UDP fixture ceiling")
    }

    pub(super) fn with_limit(stream: h2::RecvStream, payload_limit: usize) -> Result<Self> {
        if payload_limit == 0 || payload_limit > MAX_DATAGRAM {
            return Err(FixtureError::Body);
        }
        Ok(Self {
            stream,
            remaining: Bytes::new(),
            decoder: codec::CapsuleDecoder::new(payload_limit, MAX_CAPSULES)
                .map_err(|_| FixtureError::Body)?,
            ended: false,
        })
    }

    async fn read_exact_or_end(&mut self, buf: &mut [u8]) -> Result<bool> {
        let mut used = 0;
        while used < buf.len() {
            if self.remaining.is_empty() {
                if self.ended {
                    return if used == 0 {
                        Ok(false)
                    } else {
                        Err(FixtureError::Body)
                    };
                }
                match self.stream.data().await {
                    Some(chunk) => self.remaining = chunk?,
                    None => {
                        if self.stream.trailers().await?.is_some() {
                            return Err(FixtureError::Request);
                        }
                        self.ended = true;
                        continue;
                    }
                }
            }
            let count = (buf.len() - used).min(self.remaining.len());
            if count == 0 {
                continue;
            }
            let chunk = self.remaining.split_to(count);
            buf[used..used + count].copy_from_slice(&chunk);
            used += count;
            self.stream.flow_control().release_capacity(count)?;
        }
        Ok(true)
    }

    async fn varint(&mut self) -> Result<Option<u64>> {
        let mut bytes = [0; 8];
        if !self.read_exact_or_end(&mut bytes[..1]).await? {
            return Ok(None);
        }
        let width = 1 << (bytes[0] >> 6);
        if width > 1 && !self.read_exact_or_end(&mut bytes[1..width]).await? {
            return Err(FixtureError::Body);
        }
        Ok(Some(decode_varint(&bytes[..width])?.0))
    }

    pub(super) async fn next_datagram(&mut self) -> Result<Option<Vec<u8>>> {
        let result = self.read_datagram().await;
        if result.is_err() {
            self.decoder.abort();
        }
        result
    }

    async fn read_datagram(&mut self) -> Result<Option<Vec<u8>>> {
        loop {
            let Some(kind) = self.varint().await? else {
                self.decoder.finish().map_err(|_| FixtureError::Body)?;
                return Ok(None);
            };
            let length = self.varint().await?.ok_or(FixtureError::Body)?;
            let len = self
                .decoder
                .begin(kind, length)
                .map_err(|_| FixtureError::Body)?;
            let mut storage = [0; MAX_CAPSULE];
            let body = &mut storage[..len];
            if !self.read_exact_or_end(body).await? {
                return Err(FixtureError::Body);
            }
            if let Some(payload) = self
                .decoder
                .complete(body)
                .map_err(|_| FixtureError::Body)?
            {
                return Ok(Some(payload.to_vec()));
            }
        }
    }
}

pub(super) fn has_capsules(headers: &http::HeaderMap) -> bool {
    let mut values = headers.get_all(CAPSULE_HEADER).iter();
    values.next().is_some_and(|v| v.as_bytes() == b"?1") && values.next().is_none()
}

fn target_path(target: SocketAddr) -> String {
    format!("/.well-known/masque/udp/{}/{}/", target.ip(), target.port())
}

fn admit_udp(selected: u16, request: &Request<()>, target: SocketAddr) -> Result<()> {
    if selected & CONNECT_UDP == 0
        || !target.is_ipv4()
        || !target.ip().is_loopback()
        || target.port() == 0
        || request.method() != Method::CONNECT
        || request.uri().scheme_str() != Some("https")
        || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
        || request
            .uri()
            .path_and_query()
            .map(http::uri::PathAndQuery::as_str)
            != Some(target_path(target).as_str())
        || request
            .extensions()
            .get::<h2::ext::Protocol>()
            .map(h2::ext::Protocol::as_str)
            != Some("connect-udp")
        || !has_capsules(request.headers())
        || request.headers().contains_key(header::CONTENT_LENGTH)
        || request.headers().contains_key(header::TRANSFER_ENCODING)
    {
        return Err(FixtureError::Request);
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct UdpRelayReceipt {
    received: DatagramBudget,
    sent: DatagramBudget,
    session_id: [u8; 16],
}

async fn relay_datagrams(
    session: Negotiated,
    control_stream_id: u64,
    request: Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    target: SocketAddr,
    dials: Rc<Cell<usize>>,
) -> Result<UdpRelayReceipt> {
    let (parts, body) = request.into_parts();
    admit_udp(session.selected(), &Request::from_parts(parts, ()), target)?;
    let start = Instant::now();
    let channel = session.channel();
    let stream_id = u64::from(body.stream_id().as_u32());
    let mut gate = SessionGate::new(
        session,
        control_stream_id,
        flow_policy(UdpMode::Valid, false),
        0,
    )?;
    let flow = gate.open(channel, stream_id, FlowKind::UdpCapsule, elapsed_ms(start))?;
    // The only socket destination is the independently provided fixture
    // target, not obtained by parsing the peer's URI or resolving a name.
    dials.set(dials.get() + 1);
    let socket = UdpSocket::bind(("127.0.0.1", 0)).await?;
    socket.connect(target).await?;
    let response = Response::builder()
        .status(StatusCode::OK)
        .header(CAPSULE_HEADER, "?1")
        .body(())?;
    let mut stream = respond.send_response(response, false)?;
    let mut reader = CapsuleReader::new(body);
    let mut received = DatagramBudget::default();
    let mut sent = DatagramBudget::default();
    let mut echo = [0; MAX_UDP + 1];
    // Sequential echo fixture only: no implied unordered QUIC behavior,
    // retransmissions or general UDP proxy lifetime policy.
    while let Some(packet) = reader.next_datagram().await? {
        gate.charge(
            channel,
            flow,
            stream_id,
            Direction::Receive,
            packet.len(),
            elapsed_ms(start),
        )?;
        received.admit(packet.len())?;
        if socket.send(&packet).await? != packet.len() {
            return Err(FixtureError::Body);
        }
        let length = timeout(UDP_WAIT, socket.recv(&mut echo))
            .await
            .map_err(|_| FixtureError::Closed)??;
        gate.charge(
            channel,
            flow,
            stream_id,
            Direction::Send,
            length,
            elapsed_ms(start),
        )?;
        sent.admit(length)?;
        send_capsule(&mut stream, udp_payload(&echo[..length])?).await?;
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
    Ok(UdpRelayReceipt {
        received,
        sent,
        session_id: *session.session_id(),
    })
}

async fn relay_udp(
    io: RetainedIo<TcpStream>,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    target: SocketAddr,
    mode: UdpMode,
    dials: Rc<Cell<usize>>,
    confirmed: tokio::sync::oneshot::Receiver<()>,
) -> Result<UdpRelayReceipt> {
    let tls = TlsAcceptor::from(config).accept(io).await?;
    let conn = tls.get_ref().1;
    check_tls(conn.protocol_version(), conn.alpn_protocol())?;
    if conn.peer_certificates().and_then(|certs| certs.first()) != Some(&allowed) {
        return Err(FixtureError::ClientIdentity);
    }
    let mut builder = h2::server::Builder::new();
    builder
        .max_concurrent_streams(1)
        .max_header_list_size(4096)
        .initial_window_size(4096);
    if !matches!(mode, UdpMode::NoExtendedSetting) {
        builder.enable_connect_protocol();
    }
    let mut h2 = builder.handshake(tls).await?;
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    let control_stream_id = u64::from(request.body().stream_id().as_u32());
    let control = relay_request(request, respond, CONNECT_UDP);
    tokio::pin!(control);
    let session = tokio::select! {
        biased;
        result = &mut control => result?,
        _ = h2.accept() => return Err(FixtureError::Request),
    };
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    h2.graceful_shutdown();
    let transfer = relay_datagrams(session, control_stream_id, request, respond, target, dials);
    tokio::pin!(transfer);
    let receipt = tokio::select! {
        biased;
        result = &mut transfer => result?,
        _ = h2.accept() => return Err(FixtureError::Request),
    };
    let (confirmed, closed) = tokio::join!(confirmed, poll_fn(|cx| h2.poll_closed(cx)));
    confirmed.map_err(|_| FixtureError::Closed)?;
    closed?;
    Ok(receipt)
}

fn udp_request(target: SocketAddr, mode: UdpMode) -> Result<Request<()>> {
    let port = if matches!(mode, UdpMode::WrongTarget) {
        1
    } else {
        target.port()
    };
    let uri = format!(
        "https://{HOST}{}",
        target_path(SocketAddr::new(target.ip(), port))
    );
    let builder = Request::builder()
        .method(Method::CONNECT)
        .uri(uri)
        .extension(h2::ext::Protocol::from_static(
            if matches!(mode, UdpMode::WrongProtocol) {
                "websocket"
            } else {
                "connect-udp"
            },
        ));
    let builder = if matches!(mode, UdpMode::NoCapsuleHeader) {
        builder
    } else {
        builder.header(CAPSULE_HEADER, "?1")
    };
    Ok(builder.body(())?)
}

fn packets(mode: UdpMode) -> Vec<Vec<u8>> {
    let sizes = match mode {
        UdpMode::CountLimit => vec![0; MAX_DATAGRAMS + 1],
        UdpMode::ByteLimit => vec![MAX_UDP; MAX_BYTES / MAX_UDP + 1],
        _ => vec![0, 1, 63, 64, 255, 512, 1199, 1200],
    };
    sizes
        .iter()
        .enumerate()
        .map(|(index, size)| {
            (0..*size)
                .map(|byte| ((index * 17 + byte * 31 + byte / 7) % 256) as u8)
                .collect()
        })
        .collect()
}

struct UdpClientReceipt {
    received: DatagramBudget,
    sent: DatagramBudget,
    session_id: [u8; 16],
}

async fn client_udp(
    io: RetainedIo<TcpStream>,
    config: Arc<ClientConfig>,
    name: ServerName<'static>,
    target: SocketAddr,
    mode: UdpMode,
    confirmed: tokio::sync::oneshot::Sender<()>,
) -> Result<UdpClientReceipt> {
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
        let required = if matches!(mode, UdpMode::UnsupportedFeature) {
            CONNECT_IP
        } else {
            CONNECT_UDP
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
        let (response, mut stream) = sender.send_request(udp_request(target, mode)?, false)?;
        let response = response.await?;
        if response.status() != StatusCode::OK
            || !has_capsules(response.headers())
            || response.headers().contains_key(header::CONTENT_LENGTH)
        {
            return Err(FixtureError::Request);
        }
        let start = Instant::now();
        let stream_id = u64::from(stream.stream_id().as_u32());
        let mut gate = SessionGate::new(session, control_stream_id, flow_policy(mode, true), 0)?;
        let flow = gate.open(channel, stream_id, FlowKind::UdpCapsule, elapsed_ms(start))?;
        let mut reader = CapsuleReader::new(response.into_body());
        // One bounded unknown capsule and one unknown context MUST NOT cause
        // a UDP send. No application data is carried in these fixtures.
        send_capsule(&mut stream, capsule(77, b"unknown")?).await?;
        send_capsule(&mut stream, capsule(0, &[7, 1, 2])?).await?;
        if matches!(mode, UdpMode::Oversized | UdpMode::Truncated) {
            let data = if matches!(mode, UdpMode::Oversized) {
                // A complete capsule carrying a 1201-byte UDP payload.
                capsule(0, &vec![0; MAX_UDP + 2])?
            } else {
                vec![0, 5, 0, 1] // incomplete body, ends stream
            };
            send_capsule(&mut stream, data).await?;
            stream.send_data(Bytes::new(), true)?;
            // Overflow/truncation must not be forwarded or succeed.
            reader.next_datagram().await?;
            return Err(FixtureError::Body);
        }
        if matches!(mode, UdpMode::HugeLength | UdpMode::UnknownFlood) {
            if matches!(mode, UdpMode::HugeLength) {
                let mut header = vec![0];
                encode_varint(1 << 30, &mut header)?;
                send_capsule(&mut stream, header).await?;
            } else {
                for _ in 0..=MAX_CAPSULES {
                    send_capsule(&mut stream, capsule(77, &[])?).await?;
                }
            }
            stream.send_data(Bytes::new(), true)?;
            reader.next_datagram().await?;
            return Err(FixtureError::Body);
        }
        let mut sent = DatagramBudget::default();
        let mut received = DatagramBudget::default();
        for packet in packets(mode) {
            // Deliberately allow a fixture-only over-budget input to test
            // relay rejection; no uncontrolled network destination.
            gate.charge(
                channel,
                flow,
                stream_id,
                Direction::Send,
                packet.len(),
                elapsed_ms(start),
            )?;
            send_capsule(&mut stream, udp_payload(&packet)?).await?;
            let echoed = reader.next_datagram().await?.ok_or(FixtureError::Closed)?;
            gate.charge(
                channel,
                flow,
                stream_id,
                Direction::Receive,
                echoed.len(),
                elapsed_ms(start),
            )?;
            if packet != echoed {
                return Err(FixtureError::Body);
            }
            sent.admit(packet.len())?;
            received.admit(echoed.len())?;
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
        Ok(UdpClientReceipt {
            received,
            sent,
            session_id: *session.session_id(),
        })
    };
    // A locally refused request must immediately drop its H2 driver and
    // transport owner, rather than wait for a server expecting another
    // stream (for example when SETTINGS_ENABLE_CONNECT_PROTOCOL is absent).
    let mut work = Box::pin(work);
    let mut driver = Box::pin(driver);
    tokio::select! {
        biased;
        receipt = &mut work => {
            let receipt = receipt?;
            drop(work);
            driver.await?;
            Ok(receipt)
        }
        close = &mut driver => {
            let receipt = work.await?;
            close?;
            Ok(receipt)
        }
    }
}

async fn echo_udp(
    socket: UdpSocket,
    count: Rc<Cell<DatagramBudget>>,
    drop_echo: bool,
) -> Result<()> {
    let mut buffer = [0; MAX_UDP + 1];
    loop {
        let (size, source) = socket.recv_from(&mut buffer).await?;
        if !source.ip().is_loopback() {
            return Err(FixtureError::Request);
        }
        let mut budget = count.get();
        budget.admit(size)?;
        count.set(budget);
        if !drop_echo && socket.send_to(&buffer[..size], source).await? != size {
            return Err(FixtureError::Body);
        }
    }
}

struct UdpOutcome {
    client: Result<UdpClientReceipt>,
    relay: Result<UdpRelayReceipt>,
    dials: usize,
    echo: DatagramBudget,
}

async fn exercise(mode: UdpMode) -> UdpOutcome {
    let fixture = fixture(ClientMode::Allowed);
    let target_socket = UdpSocket::bind(("127.0.0.1", 0)).await.unwrap();
    let target = target_socket.local_addr().unwrap();
    let relay_listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let relay_addr = relay_listener.local_addr().unwrap();
    let (client, accepted) = timeout(LIMIT, async {
        tokio::join!(TcpStream::connect(relay_addr), relay_listener.accept())
    })
    .await
    .unwrap();
    let client_owner = Rc::new(std::cell::RefCell::new(client.unwrap()));
    let (relay, peer) = accepted.unwrap();
    assert!(peer.ip().is_loopback());
    let relay_owner = Rc::new(std::cell::RefCell::new(relay));
    drop(relay_listener);
    let dials = Rc::new(Cell::new(0));
    let count = Rc::new(Cell::new(DatagramBudget::default()));
    let (tx, rx) = tokio::sync::oneshot::channel();
    let linked = async {
        let mut client = Box::pin(client_udp(
            RetainedIo(client_owner.clone()),
            fixture.client,
            fixture.server_name,
            target,
            mode,
            tx,
        ));
        let mut relay = Box::pin(relay_udp(
            RetainedIo(relay_owner.clone()),
            fixture.server,
            fixture.allowed_leaf,
            target,
            mode,
            dials.clone(),
            rx,
        ));
        tokio::select! {
            result = &mut client => {
                drop(client);
                assert_eq!(Rc::strong_count(&client_owner), 1);
                let held = if result.is_ok() { Some(client_owner) } else { drop(client_owner); None };
                let relay = relay.await;
                assert_eq!(Rc::strong_count(&relay_owner), 1);
                drop(held);
                (result, relay)
            }
            result = &mut relay => {
                drop(relay);
                assert_eq!(Rc::strong_count(&relay_owner), 1);
                let held = if result.is_ok() { Some(relay_owner) } else { drop(relay_owner); None };
                let client = client.await;
                assert_eq!(Rc::strong_count(&client_owner), 1);
                drop(held);
                (client, result)
            }
        }
    };
    timeout(LIMIT, async {
        let echo = echo_udp(
            target_socket,
            count.clone(),
            matches!(mode, UdpMode::DropEcho),
        );
        tokio::pin!(echo);
        tokio::pin!(linked);
        tokio::select! {
            result = &mut linked => UdpOutcome { client: result.0, relay: result.1,
                dials: dials.get(), echo: count.get() },
            error = &mut echo => panic!("private UDP echo stopped unexpectedly: {error:?}"),
        }
    })
    .await
    .expect("bounded UDP fixture did not settle")
}

#[test]
fn quic_varints_and_datagram_capsules_have_exact_standard_encoding() {
    for value in [
        0,
        63,
        64,
        16383,
        16384,
        (1 << 30) - 1,
        1 << 30,
        (1 << 62) - 1,
    ] {
        let mut bytes = Vec::new();
        encode_varint(value, &mut bytes).unwrap();
        assert_eq!(decode_varint(&bytes).unwrap(), (value, bytes.len()));
        assert!(decode_varint(&bytes[..bytes.len() - 1]).is_err());
    }
    assert!(encode_varint(1 << 62, &mut Vec::new()).is_err());
    // RFC 9000 permits wider encodings, not only the shortest form.
    assert_eq!(decode_varint(&[0x40, 0]).unwrap(), (0, 2));
    assert_eq!(udp_payload(&[0xab, 0xcd]).unwrap(), [0, 3, 0, 0xab, 0xcd]);
    assert_eq!(udp_payload(&[]).unwrap(), [0, 1, 0]);
    assert!(udp_payload(&[0; MAX_UDP + 1]).is_err());
}

#[tokio::test]
async fn extended_connect_udp_preserves_exact_datagram_boundaries_including_empty() {
    let outcome = exercise(UdpMode::Valid).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    let expected = packets(UdpMode::Valid);
    let budget = DatagramBudget {
        count: expected.len(),
        bytes: expected.iter().map(Vec::len).sum(),
    };
    assert_eq!(client.sent, budget);
    assert_eq!(client.received, budget);
    assert_eq!(relay.sent, budget);
    assert_eq!(relay.received, budget);
    assert_eq!(outcome.echo, budget);
    assert_eq!(outcome.dials, 1);
    assert_eq!(client.session_id, relay.session_id);
}

#[tokio::test]
async fn wrong_target_protocol_capsule_header_setting_or_capability_never_dials() {
    for mode in [
        UdpMode::WrongTarget,
        UdpMode::WrongProtocol,
        UdpMode::NoCapsuleHeader,
        UdpMode::NoExtendedSetting,
        UdpMode::UnsupportedFeature,
    ] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.dials, 0);
        assert_eq!(outcome.echo, DatagramBudget::default());
    }
}

#[tokio::test]
async fn oversized_or_truncated_capsules_never_forward_datagrams() {
    for mode in [UdpMode::Oversized, UdpMode::Truncated] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(matches!(outcome.relay, Err(FixtureError::Body)));
        assert_eq!(outcome.dials, 1);
        assert_eq!(outcome.echo, DatagramBudget::default());
    }
}

#[tokio::test]
async fn huge_declared_lengths_and_unknown_capsule_floods_are_bounded() {
    for mode in [UdpMode::HugeLength, UdpMode::UnknownFlood] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(matches!(outcome.relay, Err(FixtureError::Body)));
        assert_eq!(outcome.dials, 1);
        assert_eq!(outcome.echo, DatagramBudget::default());
    }
}

#[tokio::test]
async fn datagram_count_and_byte_budgets_are_independent_and_bounded() {
    for mode in [UdpMode::CountLimit, UdpMode::ByteLimit] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(matches!(
            outcome.relay,
            Err(FixtureError::Resource(ResourceError::Budget))
        ));
        assert_eq!(outcome.dials, 1);
        assert!(outcome.echo.count <= MAX_DATAGRAMS);
        assert!(outcome.echo.bytes <= MAX_BYTES);
        if matches!(mode, UdpMode::CountLimit) {
            assert_eq!(outcome.echo.count, MAX_DATAGRAMS);
            assert_eq!(outcome.echo.bytes, 0);
        } else {
            assert_eq!(outcome.echo.bytes, (MAX_BYTES / MAX_UDP) * MAX_UDP);
        }
    }
}

#[tokio::test]
async fn client_resource_limit_prevents_fifth_capsule_send() {
    let outcome = exercise(UdpMode::ClientBudget).await;
    assert!(matches!(
        outcome.client,
        Err(FixtureError::Resource(ResourceError::Budget))
    ));
    assert!(outcome.relay.is_err());
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.echo.count, 4);
    assert_eq!(outcome.echo.bytes, 128);
}

#[tokio::test]
async fn unresponsive_udp_endpoint_is_not_reported_as_success_or_retried() {
    let outcome = exercise(UdpMode::DropEcho).await;
    assert!(outcome.client.is_err());
    assert!(matches!(outcome.relay, Err(FixtureError::Closed)));
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.echo.count, 1);
}
