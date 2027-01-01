//! Private HTTP/2 integration fixture, compiled only in tests. Real rustls
//! mutual TLS 1.3 and h2 framing over an ephemeral loopback TCP connection.
//! No public listener, deployed credentials, arbitrary proxying or data plane.

use super::*;
use bytes::Bytes;
use http::{header, Method, Request, Response, StatusCode};
use rcgen::{BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair};
use rustls::{
    client::Resumption,
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName},
    server::WebPkiClientVerifier,
    ClientConfig, ProtocolVersion, RootCertStore, ServerConfig,
};
use std::{future::poll_fn, io, sync::Arc, time::Duration};
use tokio::{
    net::{TcpListener, TcpStream},
    time::timeout,
};
use tokio_rustls::{TlsAcceptor, TlsConnector};

const HOST: &str = "shift.test";
const CONTROL_URI: &str = "https://shift.test/shift/v1/session";
const BODY_TYPE: &str = "application/octet-stream";
const ALPN: &[u8] = b"h2";
const LIMIT: Duration = Duration::from_secs(5);

#[derive(Debug, thiserror::Error)]
enum FixtureError {
    #[error("loopback or TLS I/O failed")]
    Io(#[from] io::Error),
    #[error("HTTP/2 connection or stream failed")]
    H2(#[from] h2::Error),
    #[error("HTTP/2 headers are invalid")]
    Http(#[from] http::Error),
    #[error("authenticated TLS or ALPN not established")]
    Authentication,
    #[error("unapproved client leaf identity")]
    ClientIdentity,
    #[error("invalid single Shift request")]
    Request,
    #[error("invalid bounded control body")]
    Body,
    #[error("peer closed before the control exchange")]
    Closed,
    #[error("Shift control negotiation failed")]
    Control(#[from] ShiftError),
    #[error("Shift stream resource admission failed")]
    Resource(#[from] super::resources::ResourceError),
}

type Result<T> = std::result::Result<T, FixtureError>;

// Completed control is distinct from clean transport teardown. Preserve
// both results; never mark a driver error as a clean close or usable tunnel.
struct ControlObservation {
    negotiated: Negotiated,
    shutdown: std::result::Result<(), h2::Error>,
}

// Hold the underlying socket ownership until both H2/TLS drivers have
// settled. H2 may finish one driver before its peer sends TLS close_notify;
// dropping the OS socket/read half at that instant produces a broken pipe or
// TCP reset. This wrapper does not change bytes, shutdown or routing, and
// grants no second reader/writer. The fixture owns the final Rc until join.
struct RetainedIo<S>(std::rc::Rc<std::cell::RefCell<S>>);

impl<S: tokio::io::AsyncRead + Unpin> tokio::io::AsyncRead for RetainedIo<S> {
    fn poll_read(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        std::pin::Pin::new(&mut *self.0.borrow_mut()).poll_read(cx, buf)
    }
}

impl<S: tokio::io::AsyncWrite + Unpin> tokio::io::AsyncWrite for RetainedIo<S> {
    fn poll_write(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<io::Result<usize>> {
        std::pin::Pin::new(&mut *self.0.borrow_mut()).poll_write(cx, buf)
    }

    fn poll_flush(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        std::pin::Pin::new(&mut *self.0.borrow_mut()).poll_flush(cx)
    }

    fn poll_shutdown(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        std::pin::Pin::new(&mut *self.0.borrow_mut()).poll_shutdown(cx)
    }
}

struct Leaf {
    cert: CertificateDer<'static>,
    key: PrivateKeyDer<'static>,
}

fn root() -> (CertificateDer<'static>, Issuer<'static, KeyPair>) {
    let mut params = CertificateParams::new(Vec::<String>::new()).unwrap();
    params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    let key = KeyPair::generate().unwrap();
    let cert = params.self_signed(&key).unwrap().der().clone();
    (cert, Issuer::new(params, key))
}

fn leaf(issuer: &Issuer<'static, KeyPair>, name: &str, usage: ExtendedKeyUsagePurpose) -> Leaf {
    let mut params = CertificateParams::new(vec![name.to_owned()]).unwrap();
    params.extended_key_usages = vec![usage];
    let key = KeyPair::generate().unwrap();
    let cert = params.signed_by(&key, issuer).unwrap().der().clone();
    Leaf {
        cert,
        key: PrivatePkcs8KeyDer::from(key.serialize_der()).into(),
    }
}

fn roots(cert: CertificateDer<'static>) -> RootCertStore {
    let mut roots = RootCertStore::empty();
    roots.add(cert).unwrap();
    roots
}

#[derive(Clone, Copy)]
pub(super) enum ClientMode {
    Allowed,
    MissingCertificate,
    DifferentClient,
    WrongServerRoot,
    WrongAlpn,
    WrongServerName,
    Tls12Only,
}

pub(super) struct Fixture {
    pub(super) server: Arc<ServerConfig>,
    pub(super) client: Arc<ClientConfig>,
    pub(super) allowed_leaf: CertificateDer<'static>,
    pub(super) server_name: ServerName<'static>,
}

pub(super) fn fixture(mode: ClientMode) -> Fixture {
    // Entirely ephemeral test-only keys and CA roots. No fixture identity is
    // installed in an OS trust store or reused in a deployed configuration.
    let (server_ca, server_issuer) = root();
    let (client_ca, client_issuer) = root();
    let server_leaf = leaf(&server_issuer, HOST, ExtendedKeyUsagePurpose::ServerAuth);
    let allowed = leaf(
        &client_issuer,
        "client.shift.test",
        ExtendedKeyUsagePurpose::ClientAuth,
    );
    let allowed_leaf = allowed.cert.clone();
    let verifier = WebPkiClientVerifier::builder(Arc::new(roots(client_ca)))
        .build()
        .unwrap();
    let mut server = ServerConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_client_cert_verifier(verifier)
        .with_single_cert(vec![server_leaf.cert], server_leaf.key)
        .unwrap();
    server.alpn_protocols = vec![ALPN.to_vec()];
    server.max_early_data_size = 0;
    server.send_tls13_tickets = 0;

    let trust = if matches!(mode, ClientMode::WrongServerRoot) {
        root().0
    } else {
        server_ca
    };
    let tls_version = if matches!(mode, ClientMode::Tls12Only) {
        &rustls::version::TLS12
    } else {
        &rustls::version::TLS13
    };
    let builder = ClientConfig::builder_with_protocol_versions(&[tls_version])
        .with_root_certificates(roots(trust));
    let mut client = match mode {
        ClientMode::MissingCertificate => builder.with_no_client_auth(),
        ClientMode::DifferentClient => {
            let other = leaf(
                &client_issuer,
                "other.shift.test",
                ExtendedKeyUsagePurpose::ClientAuth,
            );
            builder
                .with_client_auth_cert(vec![other.cert], other.key)
                .unwrap()
        }
        _ => builder
            .with_client_auth_cert(vec![allowed.cert], allowed.key)
            .unwrap(),
    };
    client.alpn_protocols = vec![if matches!(mode, ClientMode::WrongAlpn) {
        b"http/1.1".to_vec()
    } else {
        ALPN.to_vec()
    }];
    client.enable_early_data = false;
    client.resumption = Resumption::disabled();
    let name = if matches!(mode, ClientMode::WrongServerName) {
        "wrong.shift.test"
    } else {
        HOST
    };
    Fixture {
        server: Arc::new(server),
        client: Arc::new(client),
        allowed_leaf,
        server_name: ServerName::try_from(name.to_owned()).unwrap(),
    }
}

fn check_tls(version: Option<ProtocolVersion>, alpn: Option<&[u8]>) -> Result<()> {
    if version != Some(ProtocolVersion::TLSv1_3) || alpn != Some(ALPN) {
        return Err(FixtureError::Authentication);
    }
    Ok(())
}

fn exact_headers(headers: &http::HeaderMap, size: usize) -> bool {
    let mut content_type = headers.get_all(header::CONTENT_TYPE).iter();
    let mut content_length = headers.get_all(header::CONTENT_LENGTH).iter();
    content_type
        .next()
        .is_some_and(|v| v.as_bytes() == BODY_TYPE.as_bytes())
        && content_type.next().is_none()
        && content_length
            .next()
            .is_some_and(|v| v.as_bytes() == size.to_string().as_bytes())
        && content_length.next().is_none()
}

/// Reject overflow before copying. Only a stack array is allocated for the
/// bounded body; h2 flow-control limits and a global fixture timeout are
/// separate. No concatenation of unbounded peer-provided chunks.
async fn fixed_body<const N: usize>(mut stream: h2::RecvStream) -> Result<[u8; N]> {
    let mut body = [0; N];
    let mut used: usize = 0;
    while let Some(data) = stream.data().await {
        let data = data?;
        let end = used.checked_add(data.len()).ok_or(FixtureError::Body)?;
        let slot = body.get_mut(used..end).ok_or(FixtureError::Body)?;
        slot.copy_from_slice(&data);
        used = end;
        stream.flow_control().release_capacity(data.len())?;
    }
    if used != N || stream.trailers().await?.is_some() {
        return Err(FixtureError::Body);
    }
    Ok(body)
}

async fn relay_request(
    request: Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    supported: u16,
) -> Result<Negotiated> {
    if request.method() != Method::POST
        || request.uri().scheme_str() != Some("https")
        || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
        || request
            .uri()
            .path_and_query()
            .map(http::uri::PathAndQuery::as_str)
            != Some("/shift/v1/session")
        || !exact_headers(request.headers(), HELLO_LEN)
    {
        return Err(FixtureError::Request);
    }
    let request = fixed_body::<HELLO_LEN>(request.into_body()).await?;
    // Local server lease, never shared with the peer or read from the wire.
    // This function is reached only after mTLS, exact client pin and H2
    // handshake. No assertion of data-plane support or proxy traffic follows.
    let channel = ChannelLease::from_host(
        NonZeroU64::new(2).unwrap(),
        Carrier::Http2Capsules,
        true,
        true,
        true,
        false,
    )?;
    let mut relay = RelayControl::new(channel);
    let (response, negotiated) = relay.accept(channel, &request, supported, 1400)?;
    let headers = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, BODY_TYPE)
        .header(header::CONTENT_LENGTH, ACCEPT_LEN)
        .body(())?;
    let mut stream = respond.send_response(headers, false)?;
    stream.send_data(Bytes::copy_from_slice(&response), true)?;
    Ok(negotiated)
}

async fn relay_io<S>(
    socket: S,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    received: tokio::sync::oneshot::Receiver<()>,
) -> Result<ControlObservation>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let tls = TlsAcceptor::from(config).accept(socket).await?;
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
    // The single stream is admitted. Begin graceful shutdown while it is
    // still active so the GOAWAY/PING handshake runs before either side
    // drops its last completed stream.
    h2.graceful_shutdown();
    let processing = relay_request(request, respond, TCP_CONNECT | CONNECT_IP);
    tokio::pin!(processing);
    let negotiated = tokio::select! {
        biased;
        result = &mut processing => result?,
        other = h2.accept() => {
            // Only one request on this fixture connection. Do not let a peer
            // queue a second exchange or allocate another relay state.
            if other.is_some() {
                return Err(FixtureError::Request);
            }
            return Err(FixtureError::Closed);
        },
    };
    // Both the peer's independently verified response and the driver must
    // settle. No out-of-band rendezvous creates or validates a wire message.
    let (received, shutdown) = tokio::join!(received, poll_fn(|cx| h2.poll_closed(cx)));
    received.map_err(|_| FixtureError::Closed)?;
    Ok(ControlObservation {
        negotiated,
        shutdown,
    })
}

#[derive(Clone, Copy)]
enum RequestMode {
    Valid,
    WrongPath,
    WrongMethod,
    WrongType,
    WrongLength,
    ExtraBody,
    TruncatedBody,
    Trailers,
    RequiredDatagrams,
    RequiredUdp,
}

async fn client_io<S>(
    socket: S,
    config: Arc<ClientConfig>,
    name: ServerName<'static>,
    mode: RequestMode,
    received: tokio::sync::oneshot::Sender<()>,
) -> Result<ControlObservation>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let tls = TlsConnector::from(config).connect(name, socket).await?;
    let conn = tls.get_ref().1;
    check_tls(conn.protocol_version(), conn.alpn_protocol())?;
    if conn.peer_certificates().is_none() {
        return Err(FixtureError::Authentication);
    }
    let channel = ChannelLease::from_host(
        NonZeroU64::new(1).unwrap(),
        Carrier::Http2Capsules,
        true,
        true,
        true,
        false,
    )?;
    let required = match mode {
        RequestMode::RequiredDatagrams => CONNECT_UDP | HTTP_DATAGRAM,
        RequestMode::RequiredUdp => CONNECT_UDP,
        _ => CONNECT_IP,
    };
    let control = ClientControl::begin(channel, required, TCP_CONNECT, 1500)?;
    let (mut h2, driver) = h2::client::Builder::new()
        .initial_window_size(4096)
        .max_header_list_size(4096)
        .handshake(tls)
        .await?;
    // Keep the SendRequest handle alive until the peer finishes GOAWAY and
    // the H2 driver settles. A successful response is not a clean teardown.
    let exchange = async {
        let mut body = control.request().to_vec();
        match mode {
            RequestMode::ExtraBody => body.push(0),
            RequestMode::TruncatedBody => {
                body.pop();
            }
            _ => {}
        }
        let length = if matches!(mode, RequestMode::WrongLength) {
            HELLO_LEN + 1
        } else {
            body.len()
        };
        let uri = if matches!(mode, RequestMode::WrongPath) {
            "https://shift.test/other"
        } else {
            CONTROL_URI
        };
        let method = if matches!(mode, RequestMode::WrongMethod) {
            Method::GET
        } else {
            Method::POST
        };
        let content_type = if matches!(mode, RequestMode::WrongType) {
            "text/plain"
        } else {
            BODY_TYPE
        };
        let request = Request::builder()
            .method(method)
            .uri(uri)
            .header(header::CONTENT_TYPE, content_type)
            .header(header::CONTENT_LENGTH, length)
            .body(())?;
        let (response, mut stream) = h2.send_request(request, false)?;
        let trailers = matches!(mode, RequestMode::Trailers);
        // Exercise actual HTTP/2 frame reassembly rather than a single DATA.
        let remainder = body.split_off(7);
        stream.send_data(Bytes::from(body), false)?;
        stream.send_data(Bytes::from(remainder), !trailers)?;
        if trailers {
            let mut headers = http::HeaderMap::new();
            headers.insert("x-unexpected", "1".parse().unwrap());
            stream.send_trailers(headers)?;
        }
        let response = response.await?;
        if response.status() != StatusCode::OK || !exact_headers(response.headers(), ACCEPT_LEN) {
            return Err(FixtureError::Request);
        }
        let body = fixed_body::<ACCEPT_LEN>(response.into_body()).await?;
        let negotiated = control.complete(channel, &body)?;
        received.send(()).map_err(|_| FixtureError::Closed)?;
        Ok(negotiated)
    };
    let (outcome, transport) = tokio::join!(exchange, driver);
    let negotiated = outcome?;
    Ok(ControlObservation {
        negotiated,
        shutdown: transport,
    })
}

async fn exchange_io<S>(
    mode: ClientMode,
    request: RequestMode,
    client_stream: S,
    relay_stream: S,
) -> (Result<ControlObservation>, Result<ControlObservation>)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let fixture = fixture(mode);
    let client_owner = std::rc::Rc::new(std::cell::RefCell::new(client_stream));
    let relay_owner = std::rc::Rc::new(std::cell::RefCell::new(relay_stream));
    let (received_tx, received_rx) = tokio::sync::oneshot::channel();
    timeout(LIMIT, async move {
        let mut client_task = Box::pin(client_io(
            RetainedIo(client_owner.clone()), fixture.client, fixture.server_name,
            request, received_tx,
        ));
        let mut relay_task = Box::pin(relay_io(
            RetainedIo(relay_owner.clone()), fixture.server, fixture.allowed_leaf, received_rx,
        ));
        tokio::select! {
            client_result = &mut client_task => {
                drop(client_task);
                assert_eq!(std::rc::Rc::strong_count(&client_owner), 1);
                // On refusal the peer must see EOF immediately; only successful
                // completion retains the endpoint for orderly peer shutdown.
                let retained = if client_result.is_ok() { Some(client_owner) } else { drop(client_owner); None };
                let relay_result = relay_task.await;
                assert_eq!(std::rc::Rc::strong_count(&relay_owner), 1);
                drop(retained);
                (client_result, relay_result)
            }
            relay_result = &mut relay_task => {
                drop(relay_task);
                assert_eq!(std::rc::Rc::strong_count(&relay_owner), 1);
                let retained = if relay_result.is_ok() { Some(relay_owner) } else { drop(relay_owner); None };
                let client_result = client_task.await;
                assert_eq!(std::rc::Rc::strong_count(&client_owner), 1);
                drop(retained);
                (client_result, relay_result)
            }
        }
    }).await.expect("bounded local Shift exchange did not settle")
}

async fn exchange(
    mode: ClientMode,
    request: RequestMode,
) -> (Result<ControlObservation>, Result<ControlObservation>) {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let (client, relay) = timeout(LIMIT, async {
        tokio::join!(TcpStream::connect(address), listener.accept())
    })
    .await
    .expect("loopback connection timed out");
    let client = client.unwrap();
    let (relay, peer) = relay.unwrap();
    assert!(address.ip().is_loopback() && peer.ip().is_loopback());
    drop(listener);
    exchange_io(mode, request, client, relay).await
}

fn verify_control(client: &ControlObservation, relay: &ControlObservation) {
    let client = &client.negotiated;
    let relay = &relay.negotiated;
    assert_eq!(client.selected(), CONNECT_IP | TCP_CONNECT);
    assert_eq!(client.selected(), relay.selected());
    assert_eq!(client.payload_limit(), 1400);
    assert_eq!(client.payload_limit(), relay.payload_limit());
    assert_eq!(client.session_id(), relay.session_id());
    assert_ne!(client.channel(), relay.channel());
}

#[tokio::test]
async fn mutually_authenticated_tls13_http2_control_roundtrip_over_tcp() {
    let (client, relay) = exchange(ClientMode::Allowed, RequestMode::Valid).await;
    let client = client.unwrap();
    let relay = relay.unwrap();
    verify_control(&client, &relay);
    client.shutdown.unwrap();
    relay.shutdown.unwrap();
}

#[tokio::test]
async fn mutually_authenticated_tls13_http2_control_and_clean_in_memory_shutdown() {
    let (client_stream, relay_stream) = tokio::io::duplex(8192);
    let (client, relay) = exchange_io(
        ClientMode::Allowed,
        RequestMode::Valid,
        client_stream,
        relay_stream,
    )
    .await;
    let client = client.unwrap();
    let relay = relay.unwrap();
    verify_control(&client, &relay);
    client.shutdown.unwrap();
    relay.shutdown.unwrap();
}

#[tokio::test]
async fn wrong_server_identity_root_and_alpn_fail_without_control() {
    for mode in [
        ClientMode::WrongServerRoot,
        ClientMode::WrongServerName,
        ClientMode::WrongAlpn,
        ClientMode::Tls12Only,
    ] {
        let (client, relay) = exchange(mode, RequestMode::Valid).await;
        assert!(client.is_err());
        assert!(relay.is_err());
    }
}

#[tokio::test]
async fn missing_or_unapproved_client_identity_never_negotiates() {
    let (client, relay) = exchange(ClientMode::MissingCertificate, RequestMode::Valid).await;
    assert!(client.is_err());
    assert!(relay.is_err());
    let (client, relay) = exchange(ClientMode::DifferentClient, RequestMode::Valid).await;
    assert!(client.is_err());
    assert!(matches!(relay, Err(FixtureError::ClientIdentity)));
}

#[tokio::test]
async fn malformed_http_requests_and_bodies_fail_closed() {
    for mode in [
        RequestMode::WrongPath,
        RequestMode::WrongMethod,
        RequestMode::WrongType,
        RequestMode::WrongLength,
        RequestMode::ExtraBody,
        RequestMode::TruncatedBody,
        RequestMode::Trailers,
    ] {
        let (client, relay) = exchange(ClientMode::Allowed, mode).await;
        assert!(client.is_err());
        assert!(relay.is_err());
    }
}

#[tokio::test]
async fn unsupported_required_feature_refused_over_real_h2() {
    // H2 cannot silently replace a required unreliable H3 datagram capability.
    let (client, relay) = exchange(ClientMode::Allowed, RequestMode::RequiredDatagrams).await;
    assert!(matches!(
        client,
        Err(FixtureError::Control(ShiftError::Unsupported))
    ));
    assert!(relay.is_err());
    // A valid H2 request still fails if the private relay does not implement UDP.
    let (client, relay) = exchange(ClientMode::Allowed, RequestMode::RequiredUdp).await;
    assert!(client.is_err());
    assert!(matches!(
        relay,
        Err(FixtureError::Control(ShiftError::Unsupported))
    ));
}

mod tcp_fixture;

mod udp_fixture;

mod ip_fixture;
