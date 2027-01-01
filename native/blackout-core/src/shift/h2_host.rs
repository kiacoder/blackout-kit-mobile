//! Opt-in runtime-source HTTP/2 control adapter for an enrolled Shift relay.
//! No OutboundConfig or JNI entry; returns a closed control proof, not a
//! usable tunnel. All TLS/H2/socket ownership remains in RoutePermit scope.
use super::{
    host::{HostError, RoutePermit, SocketBinder},
    *,
};
use bytes::Bytes;
use http::{header, Request, StatusCode, Uri};
use rustls::{
    client::{
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        ResolvesClientCert, Resumption, WebPkiServerVerifier,
    },
    pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime},
    sign::CertifiedKey,
    CertificateError, ClientConfig, DigitallySignedStruct, ProtocolVersion, RootCertStore,
    SignatureScheme,
};
use std::future::Future;
use std::{
    fmt,
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{net::TcpStream, time::timeout};
use tokio_rustls::TlsConnector;
mod tcp;
pub use tcp::{run_tcp_flow, TcpFlowProof, TcpFlowSpec};

const ALPN: &[u8] = b"h2";
const BODY_TYPE: &str = "application/octet-stream";
const WAIT: Duration = Duration::from_secs(10);
const MAX_CERT: usize = 16 * 1024;
const MAX_CHAIN: usize = 4;

#[derive(Debug, thiserror::Error)]
pub enum H2HostError {
    #[error("host socket admission failed")]
    Host(#[from] HostError),
    #[error("invalid enrolled relay or client credentials")]
    Enrollment,
    #[error("TLS authentication or I/O failed")]
    Tls(#[from] std::io::Error),
    #[error("required TLS1.3, ALPN or client authentication unavailable")]
    Authentication,
    #[error("HTTP2 connection failed")]
    H2(#[from] h2::Error),
    #[error("invalid bounded HTTP2 control response")]
    Response,
    #[error("Shift negotiation refused")]
    Negotiation(#[from] ShiftError),
    #[error("control deadline expired")]
    Timeout,
    #[error("Shift stream resource admission failed")]
    Resource(#[from] super::resources::ResourceError),
    #[error("connection ended before control response")]
    Closed,
}

/// Host-provisioned credentials only. No public/system trust fallback, no
/// arbitrary custom verifier, no user-selected insecure TLS configuration.
pub struct Enrollment {
    endpoint: SocketAddr,
    name: ServerName<'static>,
    control_uri: Uri,
    ca: CertificateDer<'static>,
    relay_leaf: CertificateDer<'static>,
    client_chain: Vec<CertificateDer<'static>>,
    client_key: PrivateKeyDer<'static>,
}

struct TlsMaterial {
    config: Arc<ClientConfig>,
    selected: Arc<AtomicBool>,
    name: ServerName<'static>,
    uri: Uri,
}

impl Enrollment {
    pub fn new(
        endpoint: SocketAddr,
        hostname: String,
        ca: CertificateDer<'static>,
        relay_leaf: CertificateDer<'static>,
        client_chain: Vec<CertificateDer<'static>>,
        client_key: PrivateKeyDer<'static>,
    ) -> Result<Self, H2HostError> {
        if endpoint.port() == 0
            || hostname.len() > 253
            || !(1..=MAX_CHAIN).contains(&client_chain.len())
            || ![&ca, &relay_leaf]
                .into_iter()
                .chain(client_chain.iter())
                .all(|cert| (1..=MAX_CERT).contains(&cert.len()))
            || !(1..=MAX_CERT).contains(&client_key.secret_der().len())
        {
            return Err(H2HostError::Enrollment);
        }
        let name = ServerName::try_from(hostname.clone()).map_err(|_| H2HostError::Enrollment)?;
        if !matches!(name, ServerName::DnsName(_)) {
            return Err(H2HostError::Enrollment);
        }
        let control_uri = Uri::builder()
            .scheme("https")
            .authority(hostname)
            .path_and_query("/shift/v1/session")
            .build()
            .map_err(|_| H2HostError::Enrollment)?;
        Ok(Self {
            endpoint,
            name,
            control_uri,
            ca,
            relay_leaf,
            client_chain,
            client_key,
        })
    }

    fn tls_config(self) -> Result<TlsMaterial, H2HostError> {
        let mut roots = RootCertStore::empty();
        roots.add(self.ca).map_err(|_| H2HostError::Enrollment)?;
        let standard = WebPkiServerVerifier::builder(Arc::new(roots))
            .build()
            .map_err(|_| H2HostError::Enrollment)?;
        let pinned = Arc::new(PinnedVerifier {
            standard,
            leaf: self.relay_leaf,
        });
        // Rustls exposes stricter verification through this interface.
        // The wrapper delegates *every cryptographic check* to WebPKI
        // and additionally requires the exact provisioned server leaf
        // before the client can send its own certificate/proof.
        let mut config = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
            .dangerous()
            .with_custom_certificate_verifier(pinned)
            .with_client_auth_cert(self.client_chain, self.client_key)
            .map_err(|_| H2HostError::Enrollment)?;
        let selected = Arc::new(AtomicBool::new(false));
        config.client_auth_cert_resolver = Arc::new(ObserveClientCert {
            delegate: config.client_auth_cert_resolver.clone(),
            selected: selected.clone(),
        });
        config.alpn_protocols = vec![ALPN.to_vec()];
        config.enable_early_data = false;
        config.resumption = Resumption::disabled();
        Ok(TlsMaterial {
            config: Arc::new(config),
            selected,
            name: self.name,
            uri: self.control_uri,
        })
    }
}

struct PinnedVerifier {
    standard: Arc<WebPkiServerVerifier>,
    leaf: CertificateDer<'static>,
}

impl fmt::Debug for PinnedVerifier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("EnrolledWebPkiVerifier")
    }
}

impl ServerCertVerifier for PinnedVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp_response: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if end_entity != &self.leaf {
            return Err(rustls::Error::InvalidCertificate(
                CertificateError::ApplicationVerificationFailure,
            ));
        }
        self.standard
            .verify_server_cert(end_entity, intermediates, server_name, ocsp_response, now)
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.standard.verify_tls12_signature(message, cert, sig)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.standard.verify_tls13_signature(message, cert, sig)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.standard.supported_verify_schemes()
    }
}

struct ObserveClientCert {
    delegate: Arc<dyn ResolvesClientCert>,
    selected: Arc<AtomicBool>,
}

impl fmt::Debug for ObserveClientCert {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("EnrolledClientCertResolver")
    }
}

impl ResolvesClientCert for ObserveClientCert {
    fn resolve(
        &self,
        root_hints: &[&[u8]],
        schemes: &[SignatureScheme],
    ) -> Option<Arc<CertifiedKey>> {
        let key = self.delegate.resolve(root_hints, schemes);
        if key.is_some() {
            self.selected.store(true, Ordering::Release);
        }
        key
    }

    fn has_certs(&self) -> bool {
        self.delegate.has_certs()
    }
}

/// Completed authenticated control exchange, not a live session or a traffic
/// capability. No sender, socket, channel lease or negotiated session token
/// escapes the route-owning future. No clean peer GOAWAY claim.
#[derive(Debug, PartialEq, Eq)]
pub struct ControlProof {
    pub selected: u16,
    pub payload_limit: u16,
    pub request_stream_id: u32,
}

/// Explicit private opt-in feature. Only TCP control is requested here,
/// while the actual TCP data adapter is still separate. No H2 proxy fallback.
pub async fn verify_control(
    permit: &RoutePermit,
    binder: &dyn SocketBinder,
    enrollment: Enrollment,
    payload_limit: u16,
) -> Result<ControlProof, H2HostError> {
    if permit.endpoint() != enrollment.endpoint {
        return Err(H2HostError::Enrollment);
    }
    validate_limit(payload_limit)?;
    // Build/validate credential inputs before any socket creation.
    let material = enrollment.tls_config()?;
    let result = permit
        .run_tcp(binder, WAIT, |stream| async move {
            Ok(timeout(
                WAIT,
                negotiate(
                    stream,
                    material,
                    payload_limit,
                    |session, stream_id, _sender| async move {
                        Ok(ControlProof {
                            selected: session.selected(),
                            payload_limit: session.payload_limit(),
                            request_stream_id: stream_id,
                        })
                    },
                ),
            )
            .await
            .map_err(|_| H2HostError::Timeout)
            .and_then(|result| result))
        })
        .await?;
    result
}

async fn negotiate<T, F, Fut>(
    stream: TcpStream,
    material: TlsMaterial,
    payload_limit: u16,
    after_control: F,
) -> Result<T, H2HostError>
where
    F: FnOnce(Negotiated, u32, h2::client::SendRequest<Bytes>) -> Fut,
    Fut: Future<Output = Result<T, H2HostError>>,
{
    let TlsMaterial {
        config,
        selected: client_selected,
        name,
        uri,
    } = material;
    let tls = TlsConnector::from(config).connect(name, stream).await?;
    let conn = tls.get_ref().1;
    if conn.protocol_version() != Some(ProtocolVersion::TLSv1_3)
        || conn.alpn_protocol() != Some(ALPN)
        || conn
            .peer_certificates()
            .is_none_or(|certs| certs.is_empty())
        || !client_selected.load(Ordering::Acquire)
    {
        return Err(H2HostError::Authentication);
    }
    // The trusted pinned server requested our enrolled credential. Its
    // authenticated successful control response is required too; mere
    // selection is not a proof that arbitrary servers verified our cert.
    let channel_id =
        NonZeroU64::new(u64::from_be_bytes(random_id::<8>()?)).ok_or(ShiftError::Identifier)?;
    let channel =
        ChannelLease::from_host(channel_id, Carrier::Http2Capsules, true, true, true, false)?;
    let control = ClientControl::begin(channel, TCP_CONNECT, 0, payload_limit)?;
    let (sender, driver) = h2::client::Builder::new()
        .initial_window_size(4096)
        .max_header_list_size(4096)
        .handshake::<_, Bytes>(tls)
        .await?;
    let exchange = async {
        let mut sender = sender.ready().await?;
        let request = Request::builder()
            .method("POST")
            .uri(uri)
            .header(header::CONTENT_TYPE, BODY_TYPE)
            .header(header::CONTENT_LENGTH, HELLO_LEN)
            .body(())
            .map_err(|_| H2HostError::Response)?;
        let (response, mut send) = sender.send_request(request, false)?;
        let stream_id = send.stream_id().as_u32();
        send.send_data(Bytes::copy_from_slice(&control.request()), true)?;
        let response = response.await?;
        if response.status() != StatusCode::OK || !exact_headers(response.headers()) {
            return Err(H2HostError::Response);
        }
        let mut body = response.into_body();
        let mut bytes = [0; ACCEPT_LEN];
        let mut used = 0usize;
        while let Some(data) = body.data().await {
            let data = data?;
            let end = used.checked_add(data.len()).ok_or(H2HostError::Response)?;
            bytes
                .get_mut(used..end)
                .ok_or(H2HostError::Response)?
                .copy_from_slice(&data);
            used = end;
            body.flow_control().release_capacity(data.len())?;
        }
        if used != ACCEPT_LEN || body.trailers().await?.is_some() {
            return Err(H2HostError::Response);
        }
        let session = control.complete(channel, &bytes)?;
        after_control(session, stream_id, sender).await
    };
    tokio::pin!(exchange);
    tokio::pin!(driver);
    // No detached task. Control and the optional data owner are driven on
    // the same scoped H2 connection. Completion/error/revocation drops it.
    tokio::select! {
        biased;
        result = &mut exchange => result,
        close = &mut driver => { close?; Err(H2HostError::Closed) },
    }
}

fn exact_headers(headers: &http::HeaderMap) -> bool {
    let mut kind = headers.get_all(header::CONTENT_TYPE).iter();
    let mut length = headers.get_all(header::CONTENT_LENGTH).iter();
    kind.next()
        .is_some_and(|v| v.as_bytes() == BODY_TYPE.as_bytes())
        && kind.next().is_none()
        && length.next().is_some_and(|v| v.as_bytes() == b"54")
        && length.next().is_none()
        && !headers.contains_key(header::TRANSFER_ENCODING)
}

#[cfg(test)]
mod tests;
