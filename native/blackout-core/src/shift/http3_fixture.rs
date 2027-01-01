//! Private real HTTP/3 over QUIC loopback fixture. Test-only mutual TLS 1.3,
//! real H3 SETTINGS, fixed Shift control and RFC 9297 unreliable datagrams
//! on an authorized CONNECT-UDP stream to a host-owned UDP echo socket.
//! No general proxy, public relay, OS VPN route, or external network traffic.

use super::http2_fixture::{fixture, ClientMode};
use super::resources::{Direction, FlowKind, Policy, ResourceError, SessionGate, Usage};
use super::*;
use bytes::{Buf, Bytes};
use h3::ConnectionState;
use h3_datagram::datagram::Datagram;
use http::{header, Method, Request, Response, StatusCode};
use quinn::crypto::rustls::{HandshakeData, QuicClientConfig, QuicServerConfig};
use rustls::pki_types::CertificateDer;
use std::{
    borrow::Cow,
    cell::Cell,
    future::poll_fn,
    net::SocketAddr,
    rc::Rc,
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{net::UdpSocket, sync::oneshot, time::timeout};

const HOST: &str = "shift.test";
const CONTROL_URI: &str = "https://shift.test/shift/v1/session";
const BODY_TYPE: &str = "application/octet-stream";
const ALPN: &[u8] = b"h3";
const LIMIT: Duration = Duration::from_secs(5);
const MAX_DATAGRAM: usize = 1000;
const PACKET_SIZES: [usize; 5] = [0, 1, 64, 512, MAX_DATAGRAM];

#[derive(Debug, thiserror::Error)]
enum H3FixtureError {
    #[error("loopback I/O")]
    Io(#[from] std::io::Error),
    #[error("QUIC connect")]
    Connect(#[from] quinn::ConnectError),
    #[error("QUIC connection")]
    Quic(#[from] quinn::ConnectionError),
    #[error("HTTP/3 connection")]
    H3(#[from] h3::error::ConnectionError),
    #[error("HTTP/3 stream")]
    Stream(#[from] h3::error::StreamError),
    #[error("HTTP/3 request headers")]
    Http(#[from] http::Error),
    #[error("QUIC datagram send")]
    Send(#[from] quinn::SendDatagramError),
    #[error("Shift control validation")]
    Control(#[from] ShiftError),
    #[error("Shift stream resource admission")]
    Resource(#[from] ResourceError),
    #[error("TLS 1.3 or H3 ALPN/peer identity not established")]
    Authentication,
    #[error("unauthorized client leaf")]
    ClientIdentity,
    #[error("H3/QUIC datagrams are not mutually available")]
    DatagramUnavailable,
    #[error("malformed H3 request, body, or datagram")]
    Body,
    #[error("unexpected peer close or timeout")]
    Closed,
}

type Result<T> = std::result::Result<T, H3FixtureError>;

#[derive(Clone, Copy)]
enum H3Mode {
    ControlOnly,
    Datagram,
    NoH3DatagramSetting,
    NoQuicDatagrams,
    WrongAuthority,
    DropEcho,
    ClientBudget,
    RelayBudget,
}

fn wants_datagram(mode: H3Mode) -> bool {
    !matches!(mode, H3Mode::ControlOnly)
}

fn fixture_policy(short: bool) -> Policy {
    let usage = Usage {
        records: if short { 4 } else { 5 },
        bytes: PACKET_SIZES.iter().sum::<usize>() as u64,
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

fn check_quic(conn: &quinn::Connection) -> Result<Vec<CertificateDer<'static>>> {
    // The pinned Quinn rustls crypto config negotiates TLS 1.3 for QUIC.
    // The handshake must finish normally; never call into_0rtt.
    let handshake = conn
        .handshake_data()
        .ok_or(H3FixtureError::Authentication)?
        .downcast::<HandshakeData>()
        .map_err(|_| H3FixtureError::Authentication)?;
    if handshake.protocol.as_deref() != Some(ALPN) || !conn.remote_address().ip().is_loopback() {
        return Err(H3FixtureError::Authentication);
    }
    let peer = conn
        .peer_identity()
        .ok_or(H3FixtureError::Authentication)?
        .downcast::<Vec<CertificateDer<'static>>>()
        .map_err(|_| H3FixtureError::Authentication)?;
    if peer.is_empty() {
        return Err(H3FixtureError::Authentication);
    }
    Ok(*peer)
}

fn headers_match(headers: &http::HeaderMap, size: usize) -> bool {
    let mut kind = headers.get_all(header::CONTENT_TYPE).iter();
    let mut length = headers.get_all(header::CONTENT_LENGTH).iter();
    kind.next()
        .is_some_and(|v| v.as_bytes() == BODY_TYPE.as_bytes())
        && kind.next().is_none()
        && length
            .next()
            .is_some_and(|v| v.as_bytes() == size.to_string().as_bytes())
        && length.next().is_none()
}

fn has_capsules(headers: &http::HeaderMap) -> bool {
    let mut values = headers.get_all("capsule-protocol").iter();
    values.next().is_some_and(|v| v.as_bytes() == b"?1") && values.next().is_none()
}

fn udp_path(target: SocketAddr) -> String {
    format!("/.well-known/masque/udp/{}/{}/", target.ip(), target.port())
}

fn carrier<C: ConnectionState>(
    state: &C,
    quic: &quinn::Connection,
    mode: H3Mode,
) -> Result<Carrier> {
    // The pinned h3 API returns a borrowed SETTINGS value only after the
    // actual peer SETTINGS frame was decoded. The default is owned.
    let settings = state.settings();
    if !matches!(&settings, Cow::Borrowed(_)) {
        return Err(H3FixtureError::Authentication);
    }
    if wants_datagram(mode) {
        if !settings.enable_datagram()
            || !settings.enable_extended_connect()
            || quic.max_datagram_size().is_none()
        {
            return Err(H3FixtureError::DatagramUnavailable);
        }
        Ok(Carrier::Http3Datagrams)
    } else {
        Ok(Carrier::Http3Capsules)
    }
}

fn lease(quic: &quinn::Connection, carrier: Carrier) -> Result<ChannelLease> {
    let id = NonZeroU64::new(quic.stable_id() as u64).ok_or(H3FixtureError::Authentication)?;
    Ok(ChannelLease::from_host(
        id, carrier, true, true, true, false,
    )?)
}

fn append<const N: usize>(body: &mut [u8; N], used: &mut usize, mut data: impl Buf) -> Result<()> {
    let end = used
        .checked_add(data.remaining())
        .ok_or(H3FixtureError::Body)?;
    let slot = body.get_mut(*used..end).ok_or(H3FixtureError::Body)?;
    data.copy_to_slice(slot);
    *used = end;
    Ok(())
}

fn encode_datagram(stream: h3::quic::StreamId, payload: &[u8]) -> Result<Bytes> {
    if payload.len() > MAX_DATAGRAM {
        return Err(H3FixtureError::Body);
    }
    // RFC 9298 context ID 0, then RFC 9297 quarter-stream-ID via h3-datagram.
    let mut bytes = Vec::with_capacity(payload.len() + 1);
    bytes.push(0);
    bytes.extend_from_slice(payload);
    let mut encoded = Datagram::new(stream, Bytes::from(bytes)).encode();
    Ok(encoded.copy_to_bytes(encoded.remaining()))
}

fn decode_datagram(stream: h3::quic::StreamId, bytes: Bytes) -> Result<Bytes> {
    let datagram = Datagram::decode(bytes).map_err(|_| H3FixtureError::Body)?;
    if datagram.stream_id() != stream {
        return Err(H3FixtureError::Body);
    }
    let mut payload = datagram.into_payload();
    let data = capsule::context_zero(&payload, MAX_DATAGRAM)
        .map_err(|_| H3FixtureError::Body)?
        .ok_or(H3FixtureError::Body)?;
    let width = payload.len() - data.len();
    payload.advance(width);
    Ok(payload)
}

fn send_datagram(
    quic: &quinn::Connection,
    stream: h3::quic::StreamId,
    payload: &[u8],
) -> Result<()> {
    let encoded = encode_datagram(stream, payload)?;
    if encoded.len()
        > quic
            .max_datagram_size()
            .ok_or(H3FixtureError::DatagramUnavailable)?
    {
        return Err(H3FixtureError::Body);
    }
    quic.send_datagram(encoded)?;
    Ok(())
}

async fn receive_datagram(quic: &quinn::Connection, stream: h3::quic::StreamId) -> Result<Bytes> {
    let data = timeout(Duration::from_secs(1), quic.read_datagram())
        .await
        .map_err(|_| H3FixtureError::Closed)??;
    decode_datagram(stream, data)
}

struct Receipt {
    session: Negotiated,
    packets: usize,
    bytes: usize,
}

fn udp_payload(index: usize, size: usize) -> Vec<u8> {
    (0..size)
        .map(|i| ((index * 17 + i * 31 + i / 7) % 256) as u8)
        .collect()
}

async fn relay_exchange(
    quic: &quinn::Connection,
    allowed: CertificateDer<'static>,
    target: SocketAddr,
    mode: H3Mode,
    dials: Rc<Cell<usize>>,
    confirmed: oneshot::Receiver<()>,
) -> Result<Receipt> {
    let certs = check_quic(quic)?;
    if certs.first() != Some(&allowed) {
        return Err(H3FixtureError::ClientIdentity);
    }
    let advertise = wants_datagram(mode) && !matches!(mode, H3Mode::NoH3DatagramSetting);
    let mut server = h3::server::builder()
        .max_field_section_size(4096)
        .max_buffered_extension_streams(0)
        .enable_datagram(advertise)
        .enable_extended_connect(advertise)
        .build(h3_quinn::Connection::new(quic.clone()))
        .await?;
    let (request, mut stream) = server
        .accept()
        .await?
        .ok_or(H3FixtureError::Closed)?
        .resolve_request()
        .await?;
    let channel = lease(quic, carrier(&server, quic, mode)?)?;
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
    let mut relay = RelayControl::new(channel);
    let supported = if wants_datagram(mode) {
        CONNECT_UDP | HTTP_DATAGRAM
    } else {
        TCP_CONNECT
    };
    let (response, session) = relay.accept(channel, &body, supported, 1400)?;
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
    let control_stream_id = stream.id().into_inner();
    drop(stream);

    let mut packets = 0;
    let mut bytes = 0;
    if wants_datagram(mode) {
        let (request, mut stream) = server
            .accept()
            .await?
            .ok_or(H3FixtureError::Closed)?
            .resolve_request()
            .await?;
        if session.selected() != (CONNECT_UDP | HTTP_DATAGRAM)
            || request.method() != Method::CONNECT
            || request.uri().scheme_str() != Some("https")
            || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
            || request
                .uri()
                .path_and_query()
                .map(http::uri::PathAndQuery::as_str)
                != Some(udp_path(target).as_str())
            || request.extensions().get::<h3::ext::Protocol>()
                != Some(&h3::ext::Protocol::CONNECT_UDP)
            || !has_capsules(request.headers())
            || request.headers().contains_key(header::CONTENT_LENGTH)
            || !target.ip().is_loopback()
        {
            return Err(H3FixtureError::Body);
        }
        let start = Instant::now();
        let mut gate = SessionGate::new(
            session,
            control_stream_id,
            fixture_policy(matches!(mode, H3Mode::RelayBudget)),
            0,
        )?;
        let id = stream.id();
        let stream_id = id.into_inner();
        let flow = gate.open(channel, stream_id, FlowKind::UdpDatagram, elapsed_ms(start))?;
        dials.set(dials.get() + 1);
        let socket = UdpSocket::bind(("127.0.0.1", 0)).await?;
        socket.connect(target).await?;
        stream
            .send_response(
                Response::builder()
                    .status(StatusCode::OK)
                    .header("capsule-protocol", "?1")
                    .body(())?,
            )
            .await?;
        // Fixed-size/count sequential local lab only, never a general relay.
        for _ in PACKET_SIZES {
            let data = receive_datagram(quic, id).await?;
            gate.charge(
                channel,
                flow,
                stream_id,
                Direction::Receive,
                data.len(),
                elapsed_ms(start),
            )?;
            if socket.send(&data).await? != data.len() {
                return Err(H3FixtureError::Body);
            }
            let mut buffer = [0; MAX_DATAGRAM + 1];
            let len = timeout(Duration::from_secs(1), socket.recv(&mut buffer))
                .await
                .map_err(|_| H3FixtureError::Closed)??;
            if len > MAX_DATAGRAM {
                return Err(H3FixtureError::Body);
            }
            gate.charge(
                channel,
                flow,
                stream_id,
                Direction::Send,
                len,
                elapsed_ms(start),
            )?;
            send_datagram(quic, id, &buffer[..len])?;
            packets += 1;
            bytes += len;
        }
        if stream.recv_data().await?.is_some() || stream.recv_trailers().await?.is_some() {
            return Err(H3FixtureError::Body);
        }
        stream.finish().await?;
        gate.close(channel, flow, stream_id, elapsed_ms(start))?;
        assert_eq!(
            gate.usage(Direction::Send),
            Usage {
                records: packets as u64,
                bytes: bytes as u64
            }
        );
        assert_eq!(gate.usage(Direction::Receive), gate.usage(Direction::Send));
        assert_eq!(gate.active_streams(), 0);
        gate.shutdown(channel)?;
    }
    // End after the peer has independently validated the full response and
    // any datagrams. The test-only rendezvous is not an H3 wire message.
    confirmed.await.map_err(|_| H3FixtureError::Closed)?;
    server.shutdown(0).await?;
    Ok(Receipt {
        session,
        packets,
        bytes,
    })
}

async fn await_settings(
    driver: &mut h3::client::Connection<h3_quinn::Connection, Bytes>,
) -> Result<()> {
    poll_fn(|cx| {
        if let std::task::Poll::Ready(error) = driver.poll_close(cx) {
            return std::task::Poll::Ready(Err(H3FixtureError::H3(error)));
        }
        if matches!(driver.settings(), Cow::Borrowed(_)) {
            std::task::Poll::Ready(Ok(()))
        } else {
            std::task::Poll::Pending
        }
    })
    .await
}

async fn client_exchange(
    quic: &quinn::Connection,
    target: SocketAddr,
    mode: H3Mode,
    confirmed: oneshot::Sender<()>,
) -> Result<Receipt> {
    check_quic(quic)?;
    let (mut driver, mut sender) = h3::client::builder()
        .max_field_section_size(4096)
        .max_buffered_extension_streams(0)
        .enable_datagram(wants_datagram(mode))
        .enable_extended_connect(wants_datagram(mode))
        .build(h3_quinn::Connection::new(quic.clone()))
        .await?;
    await_settings(&mut driver).await?;
    let channel = lease(quic, carrier(&driver, quic, mode)?)?;
    let work = async {
        let required = if wants_datagram(mode) {
            CONNECT_UDP | HTTP_DATAGRAM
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
        let mut stream = sender.send_request(request).await?;
        let body = control.request();
        stream.send_data(Bytes::copy_from_slice(&body[..7])).await?;
        stream.send_data(Bytes::copy_from_slice(&body[7..])).await?;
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
        let control_stream_id = stream.id().into_inner();
        drop(stream);
        let mut bytes = 0;
        let mut packets = 0;
        if wants_datagram(mode) {
            let address = if matches!(mode, H3Mode::WrongAuthority) {
                "wrong.shift.test"
            } else {
                HOST
            };
            let request = Request::builder()
                .method(Method::CONNECT)
                .uri(format!("https://{address}{}", udp_path(target)))
                .extension(h3::ext::Protocol::CONNECT_UDP)
                .header("capsule-protocol", "?1")
                .body(())?;
            let mut stream = sender.send_request(request).await?;
            let response = stream.recv_response().await?;
            if response.status() != StatusCode::OK
                || !has_capsules(response.headers())
                || response.headers().contains_key(header::CONTENT_LENGTH)
            {
                return Err(H3FixtureError::Body);
            }
            let start = Instant::now();
            let mut gate = SessionGate::new(
                session,
                control_stream_id,
                fixture_policy(matches!(mode, H3Mode::ClientBudget)),
                0,
            )?;
            let id = stream.id();
            let stream_id = id.into_inner();
            let flow = gate.open(channel, stream_id, FlowKind::UdpDatagram, elapsed_ms(start))?;
            for (index, size) in PACKET_SIZES.into_iter().enumerate() {
                let expected = udp_payload(index, size);
                gate.charge(
                    channel,
                    flow,
                    stream_id,
                    Direction::Send,
                    expected.len(),
                    elapsed_ms(start),
                )?;
                send_datagram(quic, id, &expected)?;
                let echo = receive_datagram(quic, id).await?;
                gate.charge(
                    channel,
                    flow,
                    stream_id,
                    Direction::Receive,
                    echo.len(),
                    elapsed_ms(start),
                )?;
                if echo.as_ref() != expected {
                    return Err(H3FixtureError::Body);
                }
                bytes += echo.len();
                packets += 1;
            }
            stream.finish().await?;
            if stream.recv_data().await?.is_some() || stream.recv_trailers().await?.is_some() {
                return Err(H3FixtureError::Body);
            }
            gate.close(channel, flow, stream_id, elapsed_ms(start))?;
            assert_eq!(
                gate.usage(Direction::Send),
                Usage {
                    records: packets as u64,
                    bytes: bytes as u64
                }
            );
            assert_eq!(gate.usage(Direction::Receive), gate.usage(Direction::Send));
            assert_eq!(gate.active_streams(), 0);
            gate.shutdown(channel)?;
        }
        confirmed.send(()).map_err(|_| H3FixtureError::Closed)?;
        Ok(Receipt {
            session,
            packets,
            bytes,
        })
    };
    tokio::pin!(work);
    let receipt = tokio::select! {
        biased;
        result=&mut work=>result?,
        error=driver.wait_idle()=>return Err(H3FixtureError::H3(error)),
    };
    let close = driver.wait_idle().await;
    if !close.is_h3_no_error() {
        return Err(H3FixtureError::H3(close));
    }
    Ok(receipt)
}

fn transport(datagrams: bool) -> Arc<quinn::TransportConfig> {
    let mut config = quinn::TransportConfig::default();
    config.max_concurrent_bidi_streams(4u32.into());
    config.max_concurrent_uni_streams(8u32.into());
    config.datagram_receive_buffer_size(if datagrams { Some(64 * 1024) } else { None });
    config.datagram_send_buffer_size(if datagrams { 64 * 1024 } else { 0 });
    config.max_idle_timeout(Some(Duration::from_secs(4).try_into().unwrap()));
    Arc::new(config)
}

async fn echo(socket: UdpSocket, count: Rc<Cell<usize>>, drop_echo: bool) -> Result<()> {
    let mut buffer = [0; MAX_DATAGRAM + 1];
    loop {
        let (len, peer) = socket.recv_from(&mut buffer).await?;
        if !peer.ip().is_loopback() || len > MAX_DATAGRAM || count.get() >= PACKET_SIZES.len() {
            return Err(H3FixtureError::Body);
        }
        count.set(count.get() + 1);
        if !drop_echo && socket.send_to(&buffer[..len], peer).await? != len {
            return Err(H3FixtureError::Body);
        }
    }
}

struct Outcome {
    client: Result<Receipt>,
    relay: Result<Receipt>,
    dials: usize,
    echo: usize,
}

async fn exercise(mode: H3Mode, identity: ClientMode) -> Outcome {
    let fixture = fixture(identity);
    let mut server_tls = (*fixture.server).clone();
    server_tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut client_tls = (*fixture.client).clone();
    client_tls.alpn_protocols = if matches!(identity, ClientMode::WrongAlpn) {
        vec![b"h2".to_vec()]
    } else {
        vec![ALPN.to_vec()]
    };
    let mut server_config =
        quinn::ServerConfig::with_crypto(Arc::new(QuicServerConfig::try_from(server_tls).unwrap()));
    server_config.transport_config(transport(
        wants_datagram(mode) && !matches!(mode, H3Mode::NoQuicDatagrams),
    ));
    let mut client_config =
        quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(client_tls).unwrap()));
    client_config.transport_config(transport(wants_datagram(mode)));
    let local: SocketAddr = "127.0.0.1:0".parse().unwrap();
    let relay = quinn::Endpoint::server(server_config, local).unwrap();
    let mut client = quinn::Endpoint::client(local).unwrap();
    client.set_default_client_config(client_config);
    let relay_addr = relay.local_addr().unwrap();
    let target_socket = UdpSocket::bind(local).await.unwrap();
    let target = target_socket.local_addr().unwrap();
    let count = Rc::new(Cell::new(0));
    let dials = Rc::new(Cell::new(0));
    let (tx, rx) = oneshot::channel();
    let client_task = async {
        let conn = client
            .connect(relay_addr, fixture.server_name.to_str().as_ref())?
            .await?;
        let result = client_exchange(&conn, target, mode, tx).await;
        if result.is_err() {
            conn.close(0x101u32.into(), b"fixture refused");
        }
        result
    };
    let relay_task = async {
        let conn = relay.accept().await.ok_or(H3FixtureError::Closed)?.await?;
        let result =
            relay_exchange(&conn, fixture.allowed_leaf, target, mode, dials.clone(), rx).await;
        conn.close(
            if result.is_ok() { 0x100u32 } else { 0x101u32 }.into(),
            b"fixture closed",
        );
        result
    };
    let (client_result, relay_result) = timeout(LIMIT, async {
        let linked = async { tokio::join!(client_task, relay_task) };
        tokio::pin!(linked);
        let echo = echo(
            target_socket,
            count.clone(),
            matches!(mode, H3Mode::DropEcho),
        );
        tokio::pin!(echo);
        tokio::select! {
            result=&mut linked=>result,
            error=&mut echo=>panic!("private UDP echo stopped unexpectedly: {error:?}"),
        }
    })
    .await
    .expect("bounded H3 fixture did not settle");
    client.close(0x100u32.into(), b"fixture endpoint closed");
    relay.close(0x100u32.into(), b"fixture endpoint closed");
    timeout(LIMIT, async {
        tokio::join!(client.wait_idle(), relay.wait_idle())
    })
    .await
    .expect("QUIC endpoints did not settle");
    Outcome {
        client: client_result,
        relay: relay_result,
        dials: dials.get(),
        echo: count.get(),
    }
}

#[tokio::test]
async fn authenticated_http3_control_over_real_quic() {
    let outcome = exercise(H3Mode::ControlOnly, ClientMode::Allowed).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    assert_eq!(client.session.selected(), TCP_CONNECT);
    assert_eq!(client.session.session_id(), relay.session.session_id());
    assert_eq!(client.session.payload_limit(), 1400);
    assert_eq!(outcome.dials, 0);
}

#[tokio::test]
async fn actual_http3_unreliable_datagrams_reach_private_udp_echo() {
    let outcome = exercise(H3Mode::Datagram, ClientMode::Allowed).await;
    let client = outcome.client.unwrap();
    let relay = outcome.relay.unwrap();
    assert_eq!(client.session.selected(), CONNECT_UDP | HTTP_DATAGRAM);
    assert_eq!(client.session.session_id(), relay.session.session_id());
    assert_eq!(client.packets, PACKET_SIZES.len());
    assert_eq!(client.bytes, PACKET_SIZES.iter().sum::<usize>());
    assert_eq!(relay.packets, client.packets);
    assert_eq!(relay.bytes, client.bytes);
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.echo, PACKET_SIZES.len());
}

#[tokio::test]
async fn missing_transport_or_http_datagram_setting_never_downgrades() {
    for mode in [H3Mode::NoH3DatagramSetting, H3Mode::NoQuicDatagrams] {
        let outcome = exercise(mode, ClientMode::Allowed).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.dials, 0);
        assert_eq!(outcome.echo, 0);
    }
}

#[tokio::test]
async fn wrong_identity_root_name_alpn_or_destination_never_opens_udp() {
    for identity in [
        ClientMode::MissingCertificate,
        ClientMode::DifferentClient,
        ClientMode::WrongServerRoot,
        ClientMode::WrongServerName,
        ClientMode::WrongAlpn,
    ] {
        let outcome = exercise(H3Mode::Datagram, identity).await;
        assert!(outcome.client.is_err());
        assert!(outcome.relay.is_err());
        assert_eq!(outcome.dials, 0);
    }
    let outcome = exercise(H3Mode::WrongAuthority, ClientMode::Allowed).await;
    assert!(outcome.client.is_err());
    assert!(outcome.relay.is_err());
    assert_eq!(outcome.dials, 0);
}

#[tokio::test]
async fn missing_datagram_echo_fails_without_unbounded_retry() {
    let outcome = exercise(H3Mode::DropEcho, ClientMode::Allowed).await;
    assert!(outcome.client.is_err());
    assert!(outcome.relay.is_err());
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.echo, 1);
}

#[tokio::test]
async fn resource_budget_blocks_fifth_datagram_before_target_delivery() {
    let client = exercise(H3Mode::ClientBudget, ClientMode::Allowed).await;
    assert!(matches!(
        client.client,
        Err(H3FixtureError::Resource(ResourceError::Budget))
    ));
    assert!(client.relay.is_err());
    assert_eq!(client.dials, 1);
    assert_eq!(client.echo, 4);
    let relay = exercise(H3Mode::RelayBudget, ClientMode::Allowed).await;
    assert!(matches!(
        relay.relay,
        Err(H3FixtureError::Resource(ResourceError::Budget))
    ));
    assert!(relay.client.is_err());
    assert_eq!(relay.dials, 1);
    assert_eq!(relay.echo, 4);
}

#[test]
fn datagram_stream_and_context_are_strict_and_size_bounded() {
    let stream = h3::quic::StreamId::try_from(4).unwrap();
    let other = h3::quic::StreamId::try_from(8).unwrap();
    let encoded = encode_datagram(stream, b"abc").unwrap();
    assert_eq!(
        decode_datagram(stream, encoded.clone()).unwrap(),
        Bytes::from_static(b"abc")
    );
    assert!(decode_datagram(other, encoded).is_err());
    assert!(decode_datagram(stream, Bytes::from_static(&[1, 1, 0])).is_err());
    assert!(encode_datagram(stream, &[0; MAX_DATAGRAM + 1]).is_err());
    assert_eq!(
        decode_datagram(stream, Bytes::from_static(&[1, 0x40, 0, 7])).unwrap(),
        Bytes::from_static(&[7])
    );
}

mod tcp_fixture;
