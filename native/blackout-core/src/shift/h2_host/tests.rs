//! Independent host-control loopback peer. All test credentials ephemeral.
use super::*;
use crate::shift::host::RouteAuthority;
use rcgen::{BasicConstraints, CertificateParams, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair};
use rustls::{pki_types::PrivatePkcs8KeyDer, server::WebPkiClientVerifier, ServerConfig};
use std::{cell::Cell, num::NonZeroU64, rc::Rc};
use tokio::{
    net::{TcpListener, TcpSocket},
    sync::oneshot,
};
use tokio_rustls::TlsAcceptor;

const HOST: &str = "shift.test";
const TEST_WAIT: Duration = Duration::from_secs(3);

#[derive(Clone, Copy)]
enum Mode {
    Valid,
    WrongPin,
    WrongRoot,
    WrongName,
    NoClientRequest,
    WrongClient,
    WrongAlpn,
    BadNonce,
    ExtraBody,
    Revoke,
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

fn setup(
    mode: Mode,
    endpoint: SocketAddr,
) -> (Enrollment, Arc<ServerConfig>, CertificateDer<'static>) {
    let (server_ca, server_issuer) = root();
    let (client_ca, client_issuer) = root();
    let relay = leaf(&server_issuer, HOST, ExtendedKeyUsagePurpose::ServerAuth);
    let client = leaf(
        &client_issuer,
        "client.shift.test",
        ExtendedKeyUsagePurpose::ClientAuth,
    );
    let allowed = client.cert.clone();
    let mut roots = RootCertStore::empty();
    roots.add(client_ca).unwrap();
    let verifier = WebPkiClientVerifier::builder(Arc::new(roots))
        .build()
        .unwrap();
    let build = ServerConfig::builder_with_protocol_versions(&[&rustls::version::TLS13]);
    let build = if matches!(mode, Mode::NoClientRequest) {
        build.with_no_client_auth()
    } else {
        build.with_client_cert_verifier(verifier)
    };
    let mut server = build
        .with_single_cert(vec![relay.cert.clone()], relay.key)
        .unwrap();
    server.alpn_protocols = vec![if matches!(mode, Mode::WrongAlpn) {
        b"http/1.1".to_vec()
    } else {
        ALPN.to_vec()
    }];
    server.max_early_data_size = 0;
    server.send_tls13_tickets = 0;
    let expected = if matches!(mode, Mode::WrongPin) {
        leaf(&server_issuer, HOST, ExtendedKeyUsagePurpose::ServerAuth).cert
    } else {
        relay.cert
    };
    let ca = if matches!(mode, Mode::WrongRoot) {
        root().0
    } else {
        server_ca
    };
    let name = if matches!(mode, Mode::WrongName) {
        "other.shift.test"
    } else {
        HOST
    };
    let client = if matches!(mode, Mode::WrongClient) {
        leaf(
            &client_issuer,
            "wrong.shadow.test",
            ExtendedKeyUsagePurpose::ClientAuth,
        )
    } else {
        client
    };
    let enrollment = Enrollment::new(
        endpoint,
        name.to_owned(),
        ca,
        expected,
        vec![client.cert],
        client.key,
    )
    .unwrap();
    (enrollment, Arc::new(server), allowed)
}

struct LocalBinder;
impl SocketBinder for LocalBinder {
    fn protect_and_bind(
        &self,
        socket: &TcpSocket,
        _: NonZeroU64,
        endpoint: SocketAddr,
    ) -> std::io::Result<()> {
        assert!(endpoint.ip().is_loopback());
        socket.bind("127.0.0.1:0".parse().unwrap())
    }
}

async fn peer(
    listener: TcpListener,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    mode: Mode,
    calls: Rc<Cell<usize>>,
    completed: oneshot::Sender<()>,
) -> Result<(), H2HostError> {
    let (socket, source) = listener.accept().await?;
    assert!(source.ip().is_loopback());
    let tls = TlsAcceptor::from(config).accept(socket).await?;
    let conn = tls.get_ref().1;
    if conn.protocol_version() != Some(ProtocolVersion::TLSv1_3)
        || conn.alpn_protocol() != Some(ALPN)
        || conn.peer_certificates().and_then(|certs| certs.first()) != Some(&allowed)
    {
        // For NoClientRequest, keep the unauthenticated peer open briefly so
        // the client must reject on its own instead of merely seeing a reset.
        if matches!(mode, Mode::NoClientRequest) {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        return Err(H2HostError::Authentication);
    }
    let mut connection = h2::server::Builder::new()
        .max_concurrent_streams(1)
        .max_header_list_size(4096)
        .initial_window_size(4096)
        .handshake::<_, Bytes>(tls)
        .await?;
    let (request, mut respond) = connection.accept().await.ok_or(H2HostError::Closed)??;
    let work = async {
        if request.method() != "POST"
            || request.uri().scheme_str() != Some("https")
            || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
            || request.uri().path() != "/shift/v1/session"
            || request
                .headers()
                .get(header::CONTENT_LENGTH)
                .map(|v| v.as_bytes())
                != Some(b"40")
            || request
                .headers()
                .get(header::CONTENT_TYPE)
                .map(|v| v.as_bytes())
                != Some(BODY_TYPE.as_bytes())
        {
            return Err(H2HostError::Response);
        }
        let mut stream = request.into_body();
        let mut body = [0; HELLO_LEN];
        let mut used = 0usize;
        while let Some(data) = stream.data().await {
            let data = data?;
            let end = used + data.len();
            body.get_mut(used..end)
                .ok_or(H2HostError::Response)?
                .copy_from_slice(&data);
            used = end;
            stream.flow_control().release_capacity(data.len())?;
        }
        if used != HELLO_LEN || stream.trailers().await?.is_some() {
            return Err(H2HostError::Response);
        }
        calls.set(calls.get() + 1);
        completed.send(()).map_err(|_| H2HostError::Closed)?;
        if matches!(mode, Mode::Revoke) {
            std::future::pending::<()>().await;
        }
        let channel = ChannelLease::from_host(
            NonZeroU64::new(2).unwrap(),
            Carrier::Http2Capsules,
            true,
            true,
            true,
            false,
        )?;
        let mut relay = RelayControl::new(channel);
        let (mut bytes, _) = relay.accept(channel, &body, TCP_CONNECT, 1400)?;
        if matches!(mode, Mode::BadNonce) {
            bytes[2] ^= 1;
        }
        let mut encoded = bytes.to_vec();
        if matches!(mode, Mode::ExtraBody) {
            encoded.push(1);
        }
        let response = http::Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, BODY_TYPE)
            .header(header::CONTENT_LENGTH, ACCEPT_LEN)
            .body(())
            .unwrap();
        let mut send = respond.send_response(response, false)?;
        send.send_data(Bytes::copy_from_slice(&encoded[..7]), false)?;
        send.send_data(Bytes::copy_from_slice(&encoded[7..]), true)?;
        Ok(())
    };
    tokio::pin!(work);
    let result = tokio::select! {
        biased;
        result = &mut work => result,
        _ = connection.accept() => return Err(H2HostError::Closed),
    };
    // Continue polling the driver after the frame is queued. The private
    // client deliberately drops the connection after obtaining its proof.
    // Peer shutdown is not treated as evidence of clean transport shutdown.
    if result.is_ok() {
        let _ = std::future::poll_fn(|cx| connection.poll_closed(cx)).await;
    }
    result
}

async fn exercise(mode: Mode) -> (Result<ControlProof, H2HostError>, usize) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = listener.local_addr().unwrap();
    let (enrollment, config, allowed) = setup(mode, endpoint);
    let (mut authority, permit) =
        RouteAuthority::issue(NonZeroU64::new(1).unwrap(), endpoint, TEST_WAIT).unwrap();
    let calls = Rc::new(Cell::new(0));
    let (tx, rx) = oneshot::channel();
    let client = verify_control(&permit, &LocalBinder, enrollment, 1500);
    let server = peer(listener, config, allowed, mode, calls.clone(), tx);
    let revoker = async {
        if matches!(mode, Mode::Revoke) {
            rx.await.unwrap();
            authority.revoke();
        } else {
            // Retain authority through the network exchange.
            let _ = rx.await;
        }
    };
    let (result, _, _) = timeout(TEST_WAIT, async { tokio::join!(client, server, revoker) })
        .await
        .expect("guarded H2 exchange did not settle");
    (result, calls.get())
}

#[tokio::test]
async fn actual_guarded_h2_control_verifies_tls_and_fixed_response() {
    let (result, calls) = exercise(Mode::Valid).await;
    let proof = result.unwrap();
    assert_eq!(proof.selected, TCP_CONNECT);
    assert_eq!(proof.payload_limit, 1400);
    assert_eq!(proof.request_stream_id, 1);
    assert_eq!(calls, 1);
}

#[tokio::test]
async fn unauthenticated_or_unenrolled_peers_never_get_control() {
    for mode in [
        Mode::WrongPin,
        Mode::WrongRoot,
        Mode::WrongName,
        Mode::NoClientRequest,
        Mode::WrongClient,
        Mode::WrongAlpn,
    ] {
        let (result, calls) = exercise(mode).await;
        if matches!(mode, Mode::NoClientRequest) {
            assert!(matches!(result, Err(H2HostError::Authentication)));
        } else {
            assert!(result.is_err());
        }
        assert_eq!(calls, 0);
    }
}

#[tokio::test]
async fn malformed_response_does_not_produce_a_control_proof() {
    for mode in [Mode::BadNonce, Mode::ExtraBody] {
        let (result, calls) = exercise(mode).await;
        assert!(result.is_err());
        assert_eq!(calls, 1);
    }
}

#[tokio::test]
async fn revocation_closes_blocked_authenticated_control_exchange() {
    let (result, calls) = exercise(Mode::Revoke).await;
    assert!(matches!(result, Err(H2HostError::Host(HostError::Revoked))));
    assert_eq!(calls, 1);
}

#[tokio::test]
async fn mismatched_enrolled_endpoint_or_invalid_payload_never_dials() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = listener.local_addr().unwrap();
    let (_authority, permit) =
        RouteAuthority::issue(NonZeroU64::new(1).unwrap(), endpoint, TEST_WAIT).unwrap();
    let other: SocketAddr = "127.0.0.1:1".parse().unwrap();
    let (enrollment, _, _) = setup(Mode::Valid, other);
    assert!(matches!(
        verify_control(&permit, &LocalBinder, enrollment, 1500).await,
        Err(H2HostError::Enrollment)
    ));
    let (enrollment, _, _) = setup(Mode::Valid, endpoint);
    assert!(matches!(
        verify_control(&permit, &LocalBinder, enrollment, 0).await,
        Err(H2HostError::Negotiation(ShiftError::PayloadLimit))
    ));
    assert!(timeout(Duration::from_millis(50), listener.accept())
        .await
        .is_err());
}

#[derive(Clone, Copy)]
enum FlowMode {
    Valid,
    WrongTarget,
    ClientBudget,
    RevokeData,
}

const FLOW_BYTES: usize = 64 * 1024;

async fn accept_control(
    request: Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
) -> Result<(Negotiated, u64), H2HostError> {
    if request.method() != "POST"
        || request.uri().authority().map(http::uri::Authority::as_str) != Some(HOST)
        || request.uri().path() != "/shift/v1/session"
        || request
            .headers()
            .get(header::CONTENT_LENGTH)
            .map(|v| v.as_bytes())
            != Some(b"40")
    {
        return Err(H2HostError::Response);
    }
    let mut stream = request.into_body();
    let id = u64::from(stream.stream_id().as_u32());
    let mut bytes = [0; HELLO_LEN];
    let mut used = 0usize;
    while let Some(data) = stream.data().await {
        let data = data?;
        let end = used + data.len();
        bytes
            .get_mut(used..end)
            .ok_or(H2HostError::Response)?
            .copy_from_slice(&data);
        used = end;
        stream.flow_control().release_capacity(data.len())?;
    }
    if used != HELLO_LEN || stream.trailers().await?.is_some() {
        return Err(H2HostError::Response);
    }
    let channel = ChannelLease::from_host(
        NonZeroU64::new(2).unwrap(),
        Carrier::Http2Capsules,
        true,
        true,
        true,
        false,
    )?;
    let (body, session) = RelayControl::new(channel).accept(channel, &bytes, TCP_CONNECT, 1400)?;
    let mut send = respond.send_response(
        http::Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, BODY_TYPE)
            .header(header::CONTENT_LENGTH, ACCEPT_LEN)
            .body(())
            .unwrap(),
        false,
    )?;
    send.send_data(Bytes::copy_from_slice(&body), true)?;
    Ok((session, id))
}

struct FlowRelay {
    session: Negotiated,
    control_id: u64,
    target: SocketAddr,
    dials: Rc<Cell<usize>>,
}

impl FlowRelay {
    async fn transfer(
        self,
        request: Request<h2::RecvStream>,
        mut respond: h2::server::SendResponse<Bytes>,
    ) -> Result<(u64, u64), H2HostError> {
        // Independently enforce the relay's exact approved host-owned
        // numeric loopback endpoint. Never dial parsed request input.
        if request.method() != "CONNECT"
            || request.uri().scheme().is_some()
            || request.uri().path_and_query().is_some()
            || request.uri().authority().map(http::uri::Authority::as_str)
                != Some(self.target.to_string().as_str())
            || request.headers().contains_key(header::CONTENT_LENGTH)
            || request.headers().contains_key(header::TRANSFER_ENCODING)
            || !self.target.ip().is_loopback()
        {
            return Err(H2HostError::Response);
        }
        let data_id = u64::from(request.body().stream_id().as_u32());
        let meter = tcp::Meter::new(
            self.session,
            self.control_id,
            data_id,
            FLOW_BYTES,
            TEST_WAIT,
        )?;
        self.dials.set(self.dials.get() + 1);
        let target_stream = TcpStream::connect(self.target).await?;
        let send = respond.send_response(
            http::Response::builder()
                .status(StatusCode::OK)
                .body(())
                .unwrap(),
            false,
        )?;
        tcp::bridge(send, request.into_body(), target_stream, &meter).await
    }
}

async fn flow_peer(
    listener: TcpListener,
    config: Arc<ServerConfig>,
    allowed: CertificateDer<'static>,
    target: SocketAddr,
    dials: Rc<Cell<usize>>,
) -> Result<(u64, u64), H2HostError> {
    let (socket, source) = listener.accept().await?;
    assert!(source.ip().is_loopback());
    let tls = TlsAcceptor::from(config).accept(socket).await?;
    let conn = tls.get_ref().1;
    if conn.protocol_version() != Some(ProtocolVersion::TLSv1_3)
        || conn.alpn_protocol() != Some(ALPN)
        || conn.peer_certificates().and_then(|certs| certs.first()) != Some(&allowed)
    {
        return Err(H2HostError::Authentication);
    }
    let mut connection = h2::server::Builder::new()
        .max_concurrent_streams(1)
        .max_header_list_size(4096)
        .initial_window_size(4096)
        .handshake::<_, Bytes>(tls)
        .await?;
    let (request, respond) = connection.accept().await.ok_or(H2HostError::Closed)??;
    let control = accept_control(request, respond);
    tokio::pin!(control);
    let (session, control_id) = tokio::select! {
        biased;
        result = &mut control => result?,
        _ = connection.accept() => return Err(H2HostError::Closed),
    };
    let (request, respond) = connection.accept().await.ok_or(H2HostError::Closed)??;
    let transfer = FlowRelay {
        session,
        control_id,
        target,
        dials,
    }
    .transfer(request, respond);
    tokio::pin!(transfer);
    let receipt = tokio::select! {
        biased;
        result = &mut transfer => result?,
        _ = connection.accept() => return Err(H2HostError::Closed),
    };
    // Flush the final DATA/FIN and preserve relay receipt. The client
    // closes its route scope after its verified local half-close.
    let _ = std::future::poll_fn(|cx| connection.poll_closed(cx)).await;
    Ok(receipt)
}

use tokio::io::{AsyncReadExt, AsyncWriteExt};

async fn target_echo(
    listener: TcpListener,
    mode: FlowMode,
    observed: Rc<Cell<usize>>,
    notify: oneshot::Sender<()>,
) -> Result<(), H2HostError> {
    let (mut socket, _) = listener.accept().await?;
    let mut bytes = [0; 1024];
    let mut notify = Some(notify);
    loop {
        let size = socket.read(&mut bytes).await?;
        if size == 0 {
            socket.shutdown().await?;
            return Ok(());
        }
        observed.set(observed.get() + size);
        if observed.get() > FLOW_BYTES {
            return Err(H2HostError::Response);
        }
        if matches!(mode, FlowMode::RevokeData) {
            if let Some(notify) = notify.take() {
                notify.send(()).unwrap();
            }
            // No echo; client is blocked until the platform revokes.
        } else {
            socket.write_all(&bytes[..size]).await?;
        }
    }
}

struct FlowOutcome {
    client: Result<TcpFlowProof, H2HostError>,
    relay: Result<(u64, u64), H2HostError>,
    dials: usize,
    observed: usize,
    echo: Option<Result<(), H2HostError>>,
    local: Result<Vec<u8>, std::io::Error>,
}

async fn exercise_flow(mode: FlowMode) -> FlowOutcome {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = listener.local_addr().unwrap();
    let target_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = target_listener.local_addr().unwrap();
    let (enrollment, config, allowed) = setup(Mode::Valid, endpoint);
    let (mut authority, permit) =
        RouteAuthority::issue(NonZeroU64::new(1).unwrap(), endpoint, TEST_WAIT).unwrap();
    let claimed_target = if matches!(mode, FlowMode::WrongTarget) {
        "127.0.0.1:1".parse().unwrap()
    } else {
        target
    };
    let cap = if matches!(mode, FlowMode::ClientBudget) {
        4096
    } else {
        FLOW_BYTES
    };
    let spec = TcpFlowSpec::new(claimed_target, 1500, cap, TEST_WAIT).unwrap();
    let (local, app) = tokio::io::duplex(4096);
    let client = run_tcp_flow(&permit, &LocalBinder, enrollment, spec, local);
    let dials = Rc::new(Cell::new(0));
    let relay = flow_peer(listener, config, allowed, target, dials.clone());
    let (tx, rx) = oneshot::channel();
    let observed = Rc::new(Cell::new(0));
    let app_flow = async {
        let mut app = app;
        if matches!(mode, FlowMode::RevokeData) {
            app.write_all(&[7]).await?;
            let mut echoed = Vec::new();
            app.read_to_end(&mut echoed).await?;
            return Ok::<_, std::io::Error>(echoed);
        }
        let (mut read, mut write) = tokio::io::split(app);
        let upload = async {
            let payload = flow_payload();
            write.write_all(&payload).await?;
            write.shutdown().await
        };
        let download = async {
            let mut echoed = Vec::new();
            read.read_to_end(&mut echoed).await?;
            Ok::<_, std::io::Error>(echoed)
        };
        let (_, bytes) = tokio::try_join!(upload, download)?;
        Ok::<_, std::io::Error>(bytes)
    };
    let echo = target_echo(target_listener, mode, observed.clone(), tx);
    let revoke = async {
        if matches!(mode, FlowMode::RevokeData) {
            rx.await.unwrap();
            authority.revoke();
        }
    };
    let (client, relay, local, echo, _) = timeout(TEST_WAIT, async {
        let linked = async { tokio::join!(client, relay, app_flow, revoke) };
        tokio::pin!(linked);
        tokio::pin!(echo);
        tokio::select! {
            result = &mut linked => {
                let receipt = if dials.get() > 0 { Some(echo.await) } else { None };
                (result.0, result.1, result.2, receipt, result.3)
            }
            receipt = &mut echo => {
                let result = linked.await;
                (result.0, result.1, result.2, Some(receipt), result.3)
            }
        }
    })
    .await
    .expect("guarded H2 TCP data path did not settle");
    FlowOutcome {
        client,
        relay,
        dials: dials.get(),
        observed: observed.get(),
        echo,
        local,
    }
}

fn flow_payload() -> Vec<u8> {
    (0..FLOW_BYTES)
        .map(|index| ((index * 31 + index / 17) % 256) as u8)
        .collect()
}

#[tokio::test]
async fn guarded_host_tcp_data_exact_loopback_and_half_close() {
    let outcome = exercise_flow(FlowMode::Valid).await;
    let receipt = outcome.client.unwrap();
    assert_ne!(receipt.control_stream_id, receipt.data_stream_id);
    assert_eq!(receipt.control_stream_id, 1);
    assert_eq!(receipt.payload_limit, 1400);
    assert_eq!(
        (receipt.sent, receipt.received),
        (FLOW_BYTES as u64, FLOW_BYTES as u64)
    );
    assert_eq!(
        outcome.relay.unwrap(),
        (FLOW_BYTES as u64, FLOW_BYTES as u64)
    );
    assert_eq!(outcome.dials, 1);
    assert_eq!(outcome.observed, FLOW_BYTES);
    assert_eq!(outcome.local.unwrap(), flow_payload());
    outcome.echo.unwrap().unwrap();
}

#[tokio::test]
async fn guarded_host_tcp_refused_authority_never_dials_target() {
    let outcome = exercise_flow(FlowMode::WrongTarget).await;
    assert!(outcome.client.is_err());
    assert!(outcome.relay.is_err());
    assert_eq!(outcome.dials, 0);
    assert_eq!(outcome.observed, 0);
    assert!(outcome.echo.is_none());
}

fn assert_closed_target(outcome: &FlowOutcome, ceiling: usize) {
    assert_eq!(outcome.dials, 1);
    assert!(outcome.observed <= ceiling);
    match outcome.echo.as_ref().expect("target was dialed") {
        Ok(()) => (),
        Err(H2HostError::Tls(error)) => assert!(matches!(
            error.kind(),
            std::io::ErrorKind::ConnectionReset
                | std::io::ErrorKind::ConnectionAborted
                | std::io::ErrorKind::BrokenPipe
        )),
        Err(error) => panic!("unexpected target failure: {error:?}"),
    }
}

#[tokio::test]
async fn guarded_host_tcp_budget_and_active_route_revocation() {
    let budget = exercise_flow(FlowMode::ClientBudget).await;
    assert!(matches!(
        &budget.client,
        Err(H2HostError::Resource(
            super::super::resources::ResourceError::Budget
        ))
    ));
    assert!(budget.relay.is_err());
    assert_closed_target(&budget, 4096);
    let revoked = exercise_flow(FlowMode::RevokeData).await;
    assert!(matches!(
        &revoked.client,
        Err(H2HostError::Host(HostError::Revoked))
    ));
    assert!(revoked.relay.is_err());
    assert_eq!(revoked.observed, 1);
    assert_closed_target(&revoked, 1);
}
