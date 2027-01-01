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
