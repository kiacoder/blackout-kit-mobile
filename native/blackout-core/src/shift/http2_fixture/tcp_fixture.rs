//! Private real H2 CONNECT data-path fixture. The only destination is the
//! exact loopback echo socket created by this test, never a user/peer URL.
//! No application integration or public/general-purpose proxy.

use super::super::resources::{
    Direction, FlowKind, Policy, ResourceError, SessionGate, StreamLease, Usage,
};
use super::*;
use std::{
    cell::{Cell, RefCell},
    net::SocketAddr,
    rc::Rc,
    time::Instant,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const MAX_BYTES: usize = 64 * 1024;
const CHUNK: usize = 1024;

#[derive(Clone, Copy)]
enum TunnelMode {
    Valid,
    BeforeControl,
    WrongAuthority,
    NoTcpCapability,
    Oversized,
    ClientBudget,
}

struct TunnelReceipt {
    session: Negotiated,
    sent: usize,
    received: usize,
    bytes: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct RelayReceipt {
    sent: usize,
    received: usize,
    session_id: [u8; 16],
}

// Shared owner for both concurrently polled directions. RefCell is never
// borrowed across I/O awaits; one bounded charge happens before each
// nonempty payload operation. Existing carrier windows/deadlines remain.
struct FlowMeter {
    gate: RefCell<SessionGate>,
    channel: ChannelLease,
    lease: StreamLease,
    stream_id: u64,
    start: Instant,
}

impl FlowMeter {
    fn new(
        session: Negotiated,
        control_stream_id: u64,
        stream_id: u64,
        cap: usize,
    ) -> Result<Self> {
        let start = Instant::now();
        let channel = session.channel();
        let usage = Usage {
            records: cap as u64,
            bytes: cap as u64,
        };
        let policy = Policy {
            active_streams: 1,
            lifetime_streams: 1,
            per_stream: usage,
            per_session: usage,
            lifetime_ms: LIMIT.as_millis() as u64,
        };
        let mut gate = SessionGate::new(session, control_stream_id, policy, 0)?;
        let lease = gate.open(channel, stream_id, FlowKind::Tcp, 0)?;
        Ok(Self {
            gate: RefCell::new(gate),
            channel,
            lease,
            stream_id,
            start,
        })
    }

    fn now(&self) -> u64 {
        self.start.elapsed().as_millis().min(u128::from(u64::MAX)) as u64
    }

    fn charge(&self, direction: Direction, bytes: usize) -> Result<()> {
        // An empty HTTP DATA frame/FIN is not an application TCP payload.
        if bytes != 0 {
            self.gate.borrow_mut().charge(
                self.channel,
                self.lease,
                self.stream_id,
                direction,
                bytes,
                self.now(),
            )?;
        }
        Ok(())
    }

    fn finish(&self, sent: usize, received: usize) -> Result<()> {
        let mut gate = self.gate.borrow_mut();
        assert_eq!(gate.usage(Direction::Send).bytes, sent as u64);
        assert_eq!(gate.usage(Direction::Receive).bytes, received as u64);
        gate.close(self.channel, self.lease, self.stream_id, self.now())?;
        assert_eq!(gate.active_streams(), 0);
        gate.shutdown(self.channel)?;
        Ok(())
    }
}

fn checked_total(current: usize, count: usize) -> Result<usize> {
    let next = current.checked_add(count).ok_or(FixtureError::Body)?;
    if next > MAX_BYTES {
        return Err(FixtureError::Body);
    }
    Ok(next)
}

/// A CONNECT stream is one-shot and scoped to the same authenticated control
/// connection, the negotiated TCP feature, and the test harness's literal
/// socket. URI parsing cannot cause an unapproved dial. An invalid attempt
/// consumes the grant and no second request can reuse it.
struct ConnectGrant {
    local_target: SocketAddr,
    consumed: bool,
}

impl ConnectGrant {
    fn new(local_target: SocketAddr) -> Result<Self> {
        if !local_target.is_ipv4() || !local_target.ip().is_loopback() || local_target.port() == 0 {
            return Err(FixtureError::Request);
        }
        Ok(Self {
            local_target,
            consumed: false,
        })
    }

    fn admit(&mut self, selected: u16, request: &Request<()>) -> Result<SocketAddr> {
        if self.consumed {
            return Err(FixtureError::Request);
        }
        self.consumed = true;
        if selected & TCP_CONNECT == 0
            || request.method() != Method::CONNECT
            || request.uri().scheme().is_some()
            || request.uri().path_and_query().is_some()
            || request.uri().authority().map(http::uri::Authority::as_str)
                != Some(self.local_target.to_string().as_str())
            || request.headers().contains_key(header::CONTENT_LENGTH)
            || request.headers().contains_key(header::TRANSFER_ENCODING)
        {
            return Err(FixtureError::Request);
        }
        Ok(self.local_target)
    }
}

/// Respect the H2 flow-control grant before queueing DATA. No unbounded
/// send_data calls and no allocation proportional to advertised window size.
pub(super) async fn send_chunk(stream: &mut h2::SendStream<Bytes>, mut data: Bytes) -> Result<()> {
    while !data.is_empty() {
        let requested = data.len().min(CHUNK);
        stream.reserve_capacity(requested);
        let allowed = loop {
            let available = stream.capacity().min(requested);
            if available > 0 {
                break available;
            }
            poll_fn(|cx| stream.poll_capacity(cx))
                .await
                .ok_or(FixtureError::Closed)??;
        };
        stream.send_data(data.split_to(allowed), false)?;
    }
    Ok(())
}

async fn upstream(
    mut body: h2::RecvStream,
    mut tcp: tokio::net::tcp::OwnedWriteHalf,
    meter: &FlowMeter,
) -> Result<usize> {
    let mut total = 0;
    while let Some(data) = body.data().await {
        let data = data?;
        meter.charge(Direction::Receive, data.len())?;
        total = checked_total(total, data.len())?;
        tcp.write_all(&data).await?;
        // Return the receive window only after the destination accepts data.
        body.flow_control().release_capacity(data.len())?;
    }
    if body.trailers().await?.is_some() {
        return Err(FixtureError::Request);
    }
    tcp.shutdown().await?;
    Ok(total)
}

async fn downstream(
    mut tcp: tokio::net::tcp::OwnedReadHalf,
    mut stream: h2::SendStream<Bytes>,
    meter: &FlowMeter,
) -> Result<usize> {
    let mut total = 0;
    let mut buffer = [0; CHUNK];
    loop {
        let count = tcp.read(&mut buffer).await?;
        if count == 0 {
            stream.send_data(Bytes::new(), true)?;
            return Ok(total);
        }
        meter.charge(Direction::Send, count)?;
        total = checked_total(total, count)?;
        send_chunk(&mut stream, Bytes::copy_from_slice(&buffer[..count])).await?;
    }
}

async fn relay_tunnel(
    negotiated: Negotiated,
    control_stream_id: u64,
    request: Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    local_target: SocketAddr,
    dials: Rc<Cell<usize>>,
) -> Result<RelayReceipt> {
    let (parts, body) = request.into_parts();
    let request = Request::from_parts(parts, ());
    let mut grant = ConnectGrant::new(local_target)?;
    let target = grant.admit(negotiated.selected(), &request)?;
    let stream_id = u64::from(body.stream_id().as_u32());
    let meter = FlowMeter::new(negotiated, control_stream_id, stream_id, MAX_BYTES)?;
    // Target is the host-provided numeric loopback address, not parsed from
    // request data. Count the attempt before the only dial in this adapter.
    dials.set(dials.get() + 1);
    let tcp = TcpStream::connect(target).await?;
    let (read, write) = tcp.into_split();
    let response = Response::builder().status(StatusCode::OK).body(())?;
    let stream = respond.send_response(response, false)?;
    let (received, sent) = tokio::try_join!(
        upstream(body, write, &meter),
        downstream(read, stream, &meter)
    )?;
    meter.finish(sent, received)?;
    Ok(RelayReceipt {
        sent,
        received,
        session_id: *negotiated.session_id(),
    })
}

async fn relay_data(
    io: RetainedIo<TcpStream>,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    target: SocketAddr,
    dials: Rc<Cell<usize>>,
    confirmed: tokio::sync::oneshot::Receiver<()>,
) -> Result<RelayReceipt> {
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
        .handshake(tls)
        .await?;
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    let control_stream_id = u64::from(request.body().stream_id().as_u32());
    let control = relay_request(request, respond, TCP_CONNECT);
    tokio::pin!(control);
    let negotiated = tokio::select! {
        biased;
        result = &mut control => result?,
        other = h2.accept() => {
            if other.is_some() { return Err(FixtureError::Request); }
            return Err(FixtureError::Closed);
        }
    };
    // A separate standard CONNECT stream on the SAME connection; the
    // prior control exchange is no bearer authorization on another channel.
    let (request, respond) = h2.accept().await.ok_or(FixtureError::Closed)??;
    // This fixture grants only one tunnel. Start graceful shutdown while
    // that stream is still active, so no later request becomes a dial.
    h2.graceful_shutdown();
    let transfer = relay_tunnel(
        negotiated,
        control_stream_id,
        request,
        respond,
        target,
        dials,
    );
    tokio::pin!(transfer);
    let receipt = tokio::select! {
        biased;
        result = &mut transfer => result?,
        other = h2.accept() => {
            if other.is_some() { return Err(FixtureError::Request); }
            return Err(FixtureError::Closed);
        }
    };
    let (confirmed, shutdown) = tokio::join!(confirmed, poll_fn(|cx| h2.poll_closed(cx)));
    confirmed.map_err(|_| FixtureError::Closed)?;
    shutdown?;
    Ok(receipt)
}

fn payload(size: usize) -> Vec<u8> {
    (0..size).map(|i| ((i * 31 + i / 17) % 256) as u8).collect()
}

async fn client_control(
    h2: &mut h2::client::SendRequest<Bytes>,
    mode: TunnelMode,
) -> Result<(Negotiated, u64)> {
    let channel = ChannelLease::from_host(
        NonZeroU64::new(1).unwrap(),
        Carrier::Http2Capsules,
        true,
        true,
        true,
        false,
    )?;
    let required = if matches!(mode, TunnelMode::NoTcpCapability) {
        CONNECT_IP
    } else {
        TCP_CONNECT
    };
    let control = ClientControl::begin(channel, required, 0, 1500)?;
    let request = Request::builder()
        .method(Method::POST)
        .uri(CONTROL_URI)
        .header(header::CONTENT_TYPE, BODY_TYPE)
        .header(header::CONTENT_LENGTH, HELLO_LEN)
        .body(())?;
    let (response, mut send) = h2.send_request(request, false)?;
    let control_stream_id = u64::from(send.stream_id().as_u32());
    send.send_data(Bytes::copy_from_slice(&control.request()), true)?;
    let response = response.await?;
    if response.status() != StatusCode::OK || !exact_headers(response.headers(), ACCEPT_LEN) {
        return Err(FixtureError::Request);
    }
    Ok((
        control.complete(
            channel,
            &fixed_body::<ACCEPT_LEN>(response.into_body()).await?,
        )?,
        control_stream_id,
    ))
}

fn connect_request(target: SocketAddr, mode: TunnelMode) -> Result<Request<()>> {
    let authority = if matches!(mode, TunnelMode::WrongAuthority) {
        "127.0.0.1:1".to_owned()
    } else {
        target.to_string()
    };
    let uri = http::Uri::builder().authority(authority).build()?;
    Ok(Request::builder()
        .method(Method::CONNECT)
        .uri(uri)
        .body(())?)
}

async fn client_data(
    io: RetainedIo<TcpStream>,
    config: Arc<ClientConfig>,
    name: ServerName<'static>,
    target: SocketAddr,
    mode: TunnelMode,
    confirmed: tokio::sync::oneshot::Sender<()>,
) -> Result<TunnelReceipt> {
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
        if matches!(mode, TunnelMode::BeforeControl) {
            let (response, _) = h2.send_request(connect_request(target, mode)?, true)?;
            // The relay must refuse before even considering a destination.
            response.await?;
            return Err(FixtureError::Request);
        }
        let (session, control_stream_id) = client_control(&mut h2, mode).await?;
        // Wait for the previous POST stream's completion / peer stream limit.
        let mut sender = h2.clone().ready().await?;
        let (response, mut stream) = sender.send_request(connect_request(target, mode)?, false)?;
        let response = response.await?;
        if response.status() != StatusCode::OK
            || response.headers().contains_key(header::CONTENT_LENGTH)
        {
            return Err(FixtureError::Request);
        }
        let stream_id = u64::from(stream.stream_id().as_u32());
        let cap = if matches!(mode, TunnelMode::Oversized) {
            MAX_BYTES + 1 // explicit adversarial fixture to test relay limit
        } else if matches!(mode, TunnelMode::ClientBudget) {
            4 * CHUNK
        } else {
            MAX_BYTES
        };
        let meter = FlowMeter::new(session, control_stream_id, stream_id, cap)?;
        let mut recv = response.into_body();
        let size = if matches!(mode, TunnelMode::Oversized) {
            MAX_BYTES + 1
        } else {
            MAX_BYTES
        };
        let expected = payload(size);
        let send = async {
            for bytes in expected.chunks(CHUNK) {
                meter.charge(Direction::Send, bytes.len())?;
                send_chunk(&mut stream, Bytes::copy_from_slice(bytes)).await?;
            }
            stream.send_data(Bytes::new(), true)?;
            Ok::<usize, FixtureError>(size)
        };
        let receive = async {
            let mut bytes = Vec::with_capacity(MAX_BYTES);
            while let Some(data) = recv.data().await {
                let data = data?;
                meter.charge(Direction::Receive, data.len())?;
                checked_total(bytes.len(), data.len())?;
                bytes.extend_from_slice(&data);
                recv.flow_control().release_capacity(data.len())?;
            }
            if recv.trailers().await?.is_some() {
                return Err(FixtureError::Request);
            }
            Ok::<Vec<u8>, FixtureError>(bytes)
        };
        let (sent, bytes) = tokio::try_join!(send, receive)?;
        if bytes != expected {
            return Err(FixtureError::Body);
        }
        meter.finish(sent, bytes.len())?;
        confirmed.send(()).map_err(|_| FixtureError::Closed)?;
        Ok(TunnelReceipt {
            session,
            sent,
            received: bytes.len(),
            bytes,
        })
    };
    let mut work = Box::pin(work);
    let mut driver = Box::pin(driver);
    tokio::select! {
        biased;
        result = &mut work => {
            let receipt = result?;
            drop(work);
            driver.await?;
            Ok(receipt)
        }
        closed = &mut driver => {
            // If transport failed, no further stream progress is possible.
            // Return its actual error rather than awaiting a stranded stream.
            closed?;
            work.await
        }
    }
}

async fn echo(listener: TcpListener, observed: Rc<Cell<usize>>) -> Result<usize> {
    let (mut socket, peer) = listener.accept().await?;
    if !peer.ip().is_loopback() {
        return Err(FixtureError::Request);
    }
    let mut total = 0;
    let mut buffer = [0; CHUNK];
    loop {
        let read = socket.read(&mut buffer).await?;
        if read == 0 {
            socket.shutdown().await?;
            return Ok(total);
        }
        // Count actual target reads before the write or a rejection error.
        // A deliberate relay cancellation can reset this socket while the
        // echo is writing; do not lose the independent delivery receipt.
        let next = total.checked_add(read).ok_or(FixtureError::Body)?;
        observed.set(next);
        total = checked_total(total, read)?;
        socket.write_all(&buffer[..read]).await?;
    }
}

struct Outcome {
    client: Result<TunnelReceipt>,
    relay: Result<RelayReceipt>,
    dials: usize,
    echo: Option<Result<usize>>,
    echo_observed: usize,
}

async fn exercise(mode: TunnelMode) -> Outcome {
    let fixture = fixture(ClientMode::Allowed);
    let target_listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let target = target_listener.local_addr().unwrap();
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
    let observed = Rc::new(Cell::new(0));
    let (tx, rx) = tokio::sync::oneshot::channel();

    let linked = async {
        let mut client_task = Box::pin(client_data(
            RetainedIo(client_owner.clone()),
            fixture.client,
            fixture.server_name,
            target,
            mode,
            tx,
        ));
        let mut relay_task = Box::pin(relay_data(
            RetainedIo(relay_owner.clone()),
            fixture.server,
            fixture.allowed_leaf,
            target,
            dials.clone(),
            rx,
        ));
        // Retain both endpoints only on successful completion. A refused
        // endpoint is dropped immediately so a peer can't wait forever.
        tokio::select! {
            result = &mut client_task => {
                drop(client_task);
                assert_eq!(Rc::strong_count(&client_owner), 1);
                let retained = if result.is_ok() { Some(client_owner) } else { drop(client_owner); None };
                let relay = relay_task.await;
                assert_eq!(Rc::strong_count(&relay_owner), 1);
                drop(retained);
                (result, relay)
            }
            result = &mut relay_task => {
                drop(relay_task);
                assert_eq!(Rc::strong_count(&relay_owner), 1);
                let retained = if result.is_ok() { Some(relay_owner) } else { drop(relay_owner); None };
                let client = client_task.await;
                assert_eq!(Rc::strong_count(&client_owner), 1);
                drop(retained);
                (client, result)
            }
        }
    };
    timeout(LIMIT, async {
        tokio::pin!(linked);
        let echo = echo(target_listener, observed.clone());
        tokio::pin!(echo);
        tokio::select! {
            result = &mut linked => {
                let echo_result = if dials.get() > 0 { Some(echo.await) } else { None };
                Outcome { client: result.0, relay: result.1, dials: dials.get(), echo: echo_result, echo_observed: observed.get() }
            }
            result = &mut echo => {
                let (client, relay) = linked.await;
                Outcome { client, relay, dials: dials.get(), echo: Some(result), echo_observed: observed.get() }
            }
        }
    })
    .await
    .expect("bounded TCP fixture did not settle")
}

#[tokio::test]
async fn standard_connect_transfers_exact_tcp_bytes_with_backpressure_and_half_close() {
    let outcome = exercise(TunnelMode::Valid).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    assert_eq!(client.session.selected(), TCP_CONNECT);
    assert_eq!(client.session.session_id(), &relay.session_id);
    assert_eq!(outcome.dials, 1);
    assert_eq!(client.sent, MAX_BYTES);
    assert_eq!(client.received, MAX_BYTES);
    assert_eq!(client.bytes, payload(MAX_BYTES));
    assert_eq!(relay.sent, MAX_BYTES);
    assert_eq!(relay.received, MAX_BYTES);
    assert_eq!(outcome.echo.unwrap().unwrap(), MAX_BYTES);
    assert_eq!(outcome.echo_observed, MAX_BYTES);
}

#[tokio::test]
async fn premature_connect_wrong_authority_or_missing_capability_never_dials() {
    for mode in [
        TunnelMode::BeforeControl,
        TunnelMode::WrongAuthority,
        TunnelMode::NoTcpCapability,
    ] {
        let outcome = exercise(mode).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.dials, 0);
        assert!(outcome.echo.is_none());
        assert_eq!(outcome.echo_observed, 0);
    }
}

fn assert_refused_target(outcome: Outcome, cap: usize) {
    // This is a negative-path receipt, never a successful echo. Budget
    // refusal may close/reset the socket while the echo writes. Preserve
    // error type and independently check actual reads, including any
    // bytes received before the transport abort.
    assert!(outcome.echo_observed <= cap);
    match outcome.echo.expect("target was dialed") {
        Ok(bytes) => assert_eq!(bytes, outcome.echo_observed),
        Err(FixtureError::Io(error)) => assert!(
            matches!(
                error.kind(),
                io::ErrorKind::ConnectionReset
                    | io::ErrorKind::ConnectionAborted
                    | io::ErrorKind::BrokenPipe
            ),
            "unexpected target I/O failure: {error:?}"
        ),
        Err(error) => panic!("unexpected target failure: {error:?}"),
    }
}

#[tokio::test]
async fn oversized_payload_is_refused_before_forwarding_over_budget() {
    let outcome = exercise(TunnelMode::Oversized).await;
    assert!(outcome.client.is_err());
    assert!(matches!(
        &outcome.relay,
        Err(FixtureError::Resource(ResourceError::Budget))
    ));
    assert_eq!(outcome.dials, 1);
    assert_refused_target(outcome, MAX_BYTES);
}

#[tokio::test]
async fn client_tcp_byte_limit_refuses_before_queueing_excess_data() {
    let outcome = exercise(TunnelMode::ClientBudget).await;
    assert!(matches!(
        &outcome.client,
        Err(FixtureError::Resource(ResourceError::Budget))
    ));
    assert!(outcome.relay.is_err());
    assert_eq!(outcome.dials, 1);
    assert_refused_target(outcome, 4 * CHUNK);
}

#[test]
fn exact_loopback_connect_grant_is_consumed_even_after_refusal() {
    let target: SocketAddr = "127.0.0.1:8080".parse().unwrap();
    let request = connect_request(target, TunnelMode::Valid).unwrap();
    let mut grant = ConnectGrant::new(target).unwrap();
    assert_eq!(grant.admit(TCP_CONNECT, &request).unwrap(), target);
    assert!(grant.admit(TCP_CONNECT, &request).is_err());
    let mut refused = ConnectGrant::new(target).unwrap();
    assert!(refused.admit(CONNECT_IP, &request).is_err());
    assert!(refused.admit(TCP_CONNECT, &request).is_err());
    assert!(ConnectGrant::new("192.0.2.1:8080".parse().unwrap()).is_err());
    assert!(ConnectGrant::new("127.0.0.1:0".parse().unwrap()).is_err());
}
