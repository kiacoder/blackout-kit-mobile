//! Private authenticated H3 standard CONNECT TCP fixture. Only a
//! host-created local echo socket can be dialed; not a general proxy.
use super::super::resources::StreamLease;
use super::*;
use std::cell::RefCell;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

const TCP_BYTES: usize = 64 * 1024;
const CHUNK: usize = 1024;

#[derive(Clone, Copy)]
enum TcpMode {
    Valid,
    BeforeControl,
    WrongAuthority,
    MissingCapability,
    ClientBudget,
    RelayBudget,
}

struct Meter {
    gate: RefCell<SessionGate>,
    lease: StreamLease,
    channel: ChannelLease,
    stream: u64,
    start: Instant,
}

impl Meter {
    fn new(session: Negotiated, control: u64, stream: u64, cap: usize) -> Result<Self> {
        let channel = session.channel();
        let usage = Usage {
            records: cap as u64,
            bytes: cap as u64,
        };
        let mut gate = SessionGate::new(
            session,
            control,
            Policy {
                active_streams: 1,
                lifetime_streams: 1,
                per_stream: usage,
                per_session: usage,
                lifetime_ms: LIMIT.as_millis() as u64,
            },
            0,
        )?;
        let lease = gate.open(channel, stream, FlowKind::Tcp, 0)?;
        Ok(Self {
            gate: RefCell::new(gate),
            lease,
            channel,
            stream,
            start: Instant::now(),
        })
    }

    fn charge(&self, direction: Direction, size: usize) -> Result<()> {
        if size != 0 {
            self.gate.borrow_mut().charge(
                self.channel,
                self.lease,
                self.stream,
                direction,
                size,
                elapsed_ms(self.start),
            )?;
        }
        Ok(())
    }

    fn close(&self, sent: usize, received: usize) -> Result<()> {
        let mut gate = self.gate.borrow_mut();
        assert_eq!(gate.usage(Direction::Send).bytes, sent as u64);
        assert_eq!(gate.usage(Direction::Receive).bytes, received as u64);
        gate.close(
            self.channel,
            self.lease,
            self.stream,
            elapsed_ms(self.start),
        )?;
        assert_eq!(gate.active_streams(), 0);
        gate.shutdown(self.channel)?;
        Ok(())
    }
}

fn connect_request(target: SocketAddr, mode: TcpMode) -> Result<Request<()>> {
    let authority = if matches!(mode, TcpMode::WrongAuthority) {
        "127.0.0.1:1".to_owned()
    } else {
        target.to_string()
    };
    let uri = http::Uri::builder()
        .authority(authority)
        .build()
        .map_err(|_| H3FixtureError::Body)?;
    Ok(Request::builder()
        .method(Method::CONNECT)
        .uri(uri)
        .body(())?)
}

fn authorize(request: &Request<()>, session: Negotiated, target: SocketAddr) -> Result<()> {
    if session.selected() & TCP_CONNECT == 0
        || !target.is_ipv4()
        || !target.ip().is_loopback()
        || target.port() == 0
        || request.method() != Method::CONNECT
        || request.uri().scheme().is_some()
        || request.uri().path_and_query().is_some()
        || request.uri().authority().map(http::uri::Authority::as_str)
            != Some(target.to_string().as_str())
        || request.extensions().get::<h3::ext::Protocol>().is_some()
        || request.headers().contains_key("capsule-protocol")
        || request.headers().contains_key(header::CONTENT_LENGTH)
        || request.headers().contains_key(header::TRANSFER_ENCODING)
    {
        return Err(H3FixtureError::Body);
    }
    Ok(())
}

fn fixture_payload(size: usize) -> Vec<u8> {
    (0..size).map(|i| ((i * 31 + i / 17) % 256) as u8).collect()
}

#[derive(Debug)]
struct TcpReceipt {
    session: [u8; 16],
    sent: usize,
    received: usize,
}

async fn relay(
    quic: &quinn::Connection,
    allowed: CertificateDer<'static>,
    target: SocketAddr,
    dials: Rc<Cell<usize>>,
    confirmed: oneshot::Receiver<()>,
) -> Result<TcpReceipt> {
    let certs = check_quic(quic)?;
    if certs.first() != Some(&allowed) {
        return Err(H3FixtureError::ClientIdentity);
    }
    let mut server = h3::server::builder()
        .max_field_section_size(4096)
        .max_buffered_extension_streams(0)
        .enable_datagram(false)
        .enable_extended_connect(false)
        .build(h3_quinn::Connection::new(quic.clone()))
        .await?;
    let (request, mut stream) = server
        .accept()
        .await?
        .ok_or(H3FixtureError::Closed)?
        .resolve_request()
        .await?;
    let channel = lease(quic, carrier(&server, quic, H3Mode::ControlOnly)?)?;
    if request.method() != Method::POST
        || request.uri().scheme_str() != Some("https")
        || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
        || request
            .uri()
            .path_and_query()
            .map(http::uri::PathAndQuery::as_str)
            != Some("/shift/v1/session")
        || !headers_match(request.headers(), HELLO_LEN)
    {
        return Err(H3FixtureError::Body);
    }
    let mut body = [0; HELLO_LEN];
    let mut used = 0;
    while let Some(data) = stream.recv_data().await? {
        append(&mut body, &mut used, data)?;
    }
    if used != HELLO_LEN || stream.recv_trailers().await?.is_some() {
        return Err(H3FixtureError::Body);
    }
    let mut control = RelayControl::new(channel);
    let (response, session) = control.accept(channel, &body, TCP_CONNECT, 1400)?;
    let control_id = stream.id().into_inner();
    stream
        .send_response(
            Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, BODY_TYPE)
                .header(header::CONTENT_LENGTH, ACCEPT_LEN)
                .body(())?,
        )
        .await?;
    stream.send_data(Bytes::copy_from_slice(&response)).await?;
    stream.finish().await?;
    drop(stream);
    let (request, mut stream) = server
        .accept()
        .await?
        .ok_or(H3FixtureError::Closed)?
        .resolve_request()
        .await?;
    authorize(&request, session, target)?;
    let meter = Meter::new(session, control_id, stream.id().into_inner(), TCP_BYTES)?;
    dials.set(dials.get() + 1);
    let socket = TcpStream::connect(target).await?;
    let (mut read, mut write) = socket.into_split();
    stream
        .send_response(Response::builder().status(StatusCode::OK).body(())?)
        .await?;
    let (mut send, mut recv) = stream.split();
    let upload = async {
        let mut count = 0;
        while let Some(mut data) = recv.recv_data().await? {
            // TCP is a stream, not a datagram; QUIC framing can be split or
            // coalesced. Bound each application reservation independently.
            while data.has_remaining() {
                let size = data.remaining().min(CHUNK);
                meter.charge(Direction::Receive, size)?;
                let bytes = data.copy_to_bytes(size);
                write.write_all(&bytes).await?;
                count += size;
            }
        }
        if recv.recv_trailers().await?.is_some() {
            return Err(H3FixtureError::Body);
        }
        write.shutdown().await?;
        Ok::<usize, H3FixtureError>(count)
    };
    let download = async {
        let mut count = 0;
        let mut bytes = [0; CHUNK];
        loop {
            let size = read.read(&mut bytes).await?;
            if size == 0 {
                send.finish().await?;
                return Ok::<usize, H3FixtureError>(count);
            }
            meter.charge(Direction::Send, size)?;
            send.send_data(Bytes::copy_from_slice(&bytes[..size]))
                .await?;
            count += size;
        }
    };
    let (received, sent) = tokio::try_join!(upload, download)?;
    meter.close(sent, received)?;
    confirmed.await.map_err(|_| H3FixtureError::Closed)?;
    drop(send);
    drop(recv);
    server.shutdown(0).await?;
    Ok(TcpReceipt {
        session: *session.session_id(),
        sent,
        received,
    })
}

async fn client(
    quic: &quinn::Connection,
    target: SocketAddr,
    mode: TcpMode,
    confirmed: oneshot::Sender<()>,
) -> Result<TcpReceipt> {
    check_quic(quic)?;
    let (mut driver, mut sender) = h3::client::builder()
        .max_field_section_size(4096)
        .max_buffered_extension_streams(0)
        .enable_datagram(false)
        .enable_extended_connect(false)
        .build(h3_quinn::Connection::new(quic.clone()))
        .await?;
    await_settings(&mut driver).await?;
    let channel = lease(quic, carrier(&driver, quic, H3Mode::ControlOnly)?)?;
    let work = async {
        if matches!(mode, TcpMode::BeforeControl) {
            let mut stream = sender.send_request(connect_request(target, mode)?).await?;
            stream.finish().await?;
            stream.recv_response().await?;
            return Err(H3FixtureError::Body);
        }
        let required = if matches!(mode, TcpMode::MissingCapability) {
            CONNECT_IP
        } else {
            TCP_CONNECT
        };
        let control = ClientControl::begin(channel, required, 0, 1500)?;
        let mut stream = sender
            .send_request(
                Request::builder()
                    .method(Method::POST)
                    .uri(CONTROL_URI)
                    .header(header::CONTENT_TYPE, BODY_TYPE)
                    .header(header::CONTENT_LENGTH, HELLO_LEN)
                    .body(())?,
            )
            .await?;
        stream
            .send_data(Bytes::copy_from_slice(&control.request()))
            .await?;
        stream.finish().await?;
        let response = stream.recv_response().await?;
        if response.status() != StatusCode::OK || !headers_match(response.headers(), ACCEPT_LEN) {
            return Err(H3FixtureError::Body);
        }
        let mut body = [0; ACCEPT_LEN];
        let mut used = 0;
        while let Some(data) = stream.recv_data().await? {
            append(&mut body, &mut used, data)?;
        }
        if used != ACCEPT_LEN || stream.recv_trailers().await?.is_some() {
            return Err(H3FixtureError::Body);
        }
        let session = control.complete(channel, &body)?;
        let control_id = stream.id().into_inner();
        drop(stream);
        let mut stream = sender.send_request(connect_request(target, mode)?).await?;
        let response = stream.recv_response().await?;
        if response.status() != StatusCode::OK
            || response.headers().contains_key(header::CONTENT_LENGTH)
            || response.headers().contains_key("capsule-protocol")
        {
            return Err(H3FixtureError::Body);
        }
        let cap = if matches!(mode, TcpMode::RelayBudget) {
            TCP_BYTES + 1
        } else if matches!(mode, TcpMode::ClientBudget) {
            CHUNK * 4
        } else {
            TCP_BYTES
        };
        let meter = Meter::new(session, control_id, stream.id().into_inner(), cap)?;
        let expected = fixture_payload(if matches!(mode, TcpMode::RelayBudget) {
            TCP_BYTES + 1
        } else {
            TCP_BYTES
        });
        let (mut send, mut recv) = stream.split();
        let upload = async {
            for chunk in expected.chunks(CHUNK) {
                meter.charge(Direction::Send, chunk.len())?;
                send.send_data(Bytes::copy_from_slice(chunk)).await?;
            }
            send.finish().await?;
            Ok::<usize, H3FixtureError>(expected.len())
        };
        let download = async {
            let mut count = 0;
            while let Some(mut data) = recv.recv_data().await? {
                while data.has_remaining() {
                    let size = data.remaining().min(CHUNK);
                    meter.charge(Direction::Receive, size)?;
                    let bytes = data.copy_to_bytes(size);
                    let end = count + size;
                    if expected.get(count..end) != Some(bytes.as_ref()) {
                        return Err(H3FixtureError::Body);
                    }
                    count = end;
                }
            }
            if recv.recv_trailers().await?.is_some() || count != expected.len() {
                return Err(H3FixtureError::Body);
            }
            Ok::<usize, H3FixtureError>(count)
        };
        let (sent, received) = tokio::try_join!(upload, download)?;
        meter.close(sent, received)?;
        drop(send);
        drop(recv);
        confirmed.send(()).map_err(|_| H3FixtureError::Closed)?;
        Ok(TcpReceipt {
            session: *session.session_id(),
            sent,
            received,
        })
    };
    tokio::pin!(work);
    let receipt = tokio::select! {
        biased;
        result = &mut work => result?,
        error = driver.wait_idle() => return Err(H3FixtureError::H3(error)),
    };
    let close = driver.wait_idle().await;
    if !close.is_h3_no_error() {
        return Err(H3FixtureError::H3(close));
    }
    Ok(receipt)
}

async fn echo(listener: TcpListener, observed: Rc<Cell<usize>>) -> Result<()> {
    let (mut socket, peer) = listener.accept().await?;
    if !peer.ip().is_loopback() {
        return Err(H3FixtureError::Body);
    }
    let mut bytes = [0; CHUNK];
    loop {
        let size = socket.read(&mut bytes).await?;
        if size == 0 {
            socket.shutdown().await?;
            return Ok(());
        }
        let total = observed.get() + size;
        observed.set(total);
        if total > TCP_BYTES {
            return Err(H3FixtureError::Body);
        }
        socket.write_all(&bytes[..size]).await?;
    }
}

struct Outcome {
    client: Result<TcpReceipt>,
    relay: Result<TcpReceipt>,
    dials: usize,
    observed: usize,
    echo: Option<Result<()>>,
}

fn tcp_transport() -> Arc<quinn::TransportConfig> {
    let mut config = quinn::TransportConfig::default();
    config.max_concurrent_bidi_streams(2u32.into());
    config.max_concurrent_uni_streams(8u32.into());
    config.stream_receive_window(4096u32.into());
    config.receive_window(32_768u32.into());
    config.datagram_receive_buffer_size(None);
    config.datagram_send_buffer_size(0);
    config.max_idle_timeout(Some(Duration::from_secs(4).try_into().unwrap()));
    Arc::new(config)
}

async fn exercise_tcp(mode: TcpMode) -> Outcome {
    let fixture = fixture(ClientMode::Allowed);
    let mut server_tls = (*fixture.server).clone();
    server_tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut client_tls = (*fixture.client).clone();
    client_tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut server_config =
        quinn::ServerConfig::with_crypto(Arc::new(QuicServerConfig::try_from(server_tls).unwrap()));
    server_config.transport_config(tcp_transport());
    let mut client_config =
        quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(client_tls).unwrap()));
    client_config.transport_config(tcp_transport());
    let loopback: SocketAddr = "127.0.0.1:0".parse().unwrap();
    let server = quinn::Endpoint::server(server_config, loopback).unwrap();
    let mut endpoint = quinn::Endpoint::client(loopback).unwrap();
    endpoint.set_default_client_config(client_config);
    let listener = TcpListener::bind(loopback).await.unwrap();
    let target = listener.local_addr().unwrap();
    let relay_addr = server.local_addr().unwrap();
    let observed = Rc::new(Cell::new(0));
    let dials = Rc::new(Cell::new(0));
    let (tx, rx) = oneshot::channel();
    let client_task = async {
        let conn = endpoint
            .connect(relay_addr, fixture.server_name.to_str().as_ref())?
            .await?;
        let result = client(&conn, target, mode, tx).await;
        if result.is_err() {
            conn.close(0x101u32.into(), b"TCP fixture refused");
        }
        result
    };
    let relay_task = async {
        let conn = server.accept().await.ok_or(H3FixtureError::Closed)?.await?;
        let result = relay(&conn, fixture.allowed_leaf, target, dials.clone(), rx).await;
        conn.close(
            if result.is_ok() { 0x100u32 } else { 0x101u32 }.into(),
            b"TCP fixture closed",
        );
        result
    };
    let (client, relay, echo_result) = timeout(LIMIT, async {
        let linked = async { tokio::join!(client_task, relay_task) };
        tokio::pin!(linked);
        let echo_task = echo(listener, observed.clone());
        tokio::pin!(echo_task);
        tokio::select! {
            result = &mut linked => {
                let echo_result = if dials.get() > 0 { Some(echo_task.await) } else { None };
                (result.0, result.1, echo_result)
            }
            result = &mut echo_task => {
                let (client, relay) = linked.await;
                (client, relay, Some(result))
            }
        }
    })
    .await
    .expect("bounded H3 TCP fixture did not settle");
    endpoint.close(0x100u32.into(), b"fixture endpoint closed");
    server.close(0x100u32.into(), b"fixture endpoint closed");
    timeout(LIMIT, async {
        tokio::join!(endpoint.wait_idle(), server.wait_idle());
    })
    .await
    .expect("H3 TCP endpoints did not settle");
    Outcome {
        client,
        relay,
        dials: dials.get(),
        observed: observed.get(),
        echo: echo_result,
    }
}

#[tokio::test]
async fn real_h3_connect_tcp_exact_bidirectional_data_and_half_close() {
    let outcome = exercise_tcp(TcpMode::Valid).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    assert_eq!(client.session, relay.session);
    assert_eq!((client.sent, client.received), (TCP_BYTES, TCP_BYTES));
    assert_eq!((relay.sent, relay.received), (TCP_BYTES, TCP_BYTES));
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.observed, TCP_BYTES);
    outcome.echo.unwrap().unwrap();
}

#[tokio::test]
async fn h3_tcp_refuses_wrong_target_missing_control_or_capability() {
    for mode in [
        TcpMode::BeforeControl,
        TcpMode::WrongAuthority,
        TcpMode::MissingCapability,
    ] {
        let outcome = exercise_tcp(mode).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.dials, 0);
        assert_eq!(outcome.observed, 0);
        assert!(outcome.echo.is_none());
    }
}

#[tokio::test]
async fn h3_tcp_independent_client_and_relay_budget_refusals() {
    for mode in [TcpMode::ClientBudget, TcpMode::RelayBudget] {
        let outcome = exercise_tcp(mode).await;
        assert!(outcome.client.is_err() && outcome.relay.is_err());
        let limit = if matches!(mode, TcpMode::ClientBudget) {
            assert!(matches!(
                outcome.client,
                Err(H3FixtureError::Resource(ResourceError::Budget))
            ));
            4 * CHUNK
        } else {
            assert!(matches!(
                outcome.relay,
                Err(H3FixtureError::Resource(ResourceError::Budget))
            ));
            TCP_BYTES
        };
        assert_eq!(outcome.dials, 1);
        assert!(outcome.observed <= limit);
        match outcome.echo.unwrap() {
            Ok(()) => {}
            Err(H3FixtureError::Io(error)) => assert!(matches!(
                error.kind(),
                std::io::ErrorKind::ConnectionReset
                    | std::io::ErrorKind::ConnectionAborted
                    | std::io::ErrorKind::BrokenPipe
            )),
            Err(error) => panic!("unexpected echo failure: {error:?}"),
        }
    }
}
