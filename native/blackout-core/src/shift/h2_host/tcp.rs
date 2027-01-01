//! Default-off scoped HTTP/2 CONNECT TCP client data owner. No application
//! config, DNS, listener, direct fallback or reusable live stream escapes.
use super::super::resources::{Direction, FlowKind, Policy, SessionGate, StreamLease, Usage};
use super::*;
use std::sync::Mutex;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::Instant;

const CHUNK: usize = 1024;
const MAX_FLOW_BYTES: usize = 16 * 1024 * 1024;
const MAX_FLOW_LIFETIME: Duration = Duration::from_secs(300);

/// Trusted host grants exactly one numeric CONNECT destination, independent
/// from the enrolled physical relay. The authenticated relay must authorize
/// it as well. No names, port zero, multicast or unspecified addresses.
/// This is an internal opt-in policy, not a general app-facing proxy config.
pub struct TcpFlowSpec {
    destination: SocketAddr,
    payload_limit: u16,
    bytes_per_direction: usize,
    lifetime: Duration,
    authority: http::uri::Authority,
}

impl TcpFlowSpec {
    pub fn new(
        destination: SocketAddr,
        payload_limit: u16,
        bytes_per_direction: usize,
        lifetime: Duration,
    ) -> Result<Self, H2HostError> {
        validate_limit(payload_limit)?;
        let addr = destination.ip();
        if destination.port() == 0
            || addr.is_unspecified()
            || addr.is_multicast()
            || matches!(addr, std::net::IpAddr::V4(v4) if v4.is_broadcast())
            || matches!(destination, SocketAddr::V6(v6) if v6.scope_id() != 0 || v6.flowinfo() != 0)
            || !(1..=MAX_FLOW_BYTES).contains(&bytes_per_direction)
            || lifetime < Duration::from_millis(1)
            || lifetime > MAX_FLOW_LIFETIME
        {
            return Err(H2HostError::Enrollment);
        }
        let authority = destination
            .to_string()
            .parse()
            .map_err(|_| H2HostError::Enrollment)?;
        Ok(Self {
            destination,
            payload_limit,
            bytes_per_direction,
            lifetime,
            authority,
        })
    }

    pub fn destination(&self) -> SocketAddr {
        self.destination
    }
}

/// Closed transfer receipt; no session/stream/socket escapes this scope.
/// Payload counts represent this client's completed local operations, not
/// remote target receipt, unless independently verified by the host.
#[derive(Debug, PartialEq, Eq)]
pub struct TcpFlowProof {
    pub control_stream_id: u32,
    pub data_stream_id: u32,
    pub payload_limit: u16,
    pub sent: u64,
    pub received: u64,
}

/// One protected physical relay connection; authenticated control first,
/// then one exact CONNECT on a distinct H2 stream, and bounded duplex data.
/// The caller transfers ownership of its local AsyncRead/Write endpoint,
/// no raw network socket from this adapter is returned. All work/drivers
/// drop on route invalidation or timeout. No automatic reconnect.
pub async fn run_tcp_flow<S>(
    permit: &RoutePermit,
    binder: &dyn SocketBinder,
    enrollment: Enrollment,
    spec: TcpFlowSpec,
    local: S,
) -> Result<TcpFlowProof, H2HostError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    if permit.endpoint() != enrollment.endpoint {
        return Err(H2HostError::Enrollment);
    }
    let material = enrollment.tls_config()?;
    let lifetime = spec.lifetime;
    let limit = spec.payload_limit;
    let result = permit
        .run_tcp(binder, WAIT, |socket| async move {
            Ok(timeout(
                lifetime,
                negotiate(socket, material, limit, |session, control_id, sender| {
                    transfer(session, control_id, sender, spec, local)
                }),
            )
            .await
            .map_err(|_| H2HostError::Timeout)
            .and_then(|result| result))
        })
        .await?;
    result
}

async fn transfer<S>(
    session: Negotiated,
    control_id: u32,
    sender: h2::client::SendRequest<Bytes>,
    spec: TcpFlowSpec,
    local: S,
) -> Result<TcpFlowProof, H2HostError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut sender = sender.ready().await?;
    let uri = Uri::builder()
        .authority(spec.authority)
        .build()
        .map_err(|_| H2HostError::Enrollment)?;
    let request = Request::builder()
        .method("CONNECT")
        .uri(uri)
        .body(())
        .map_err(|_| H2HostError::Response)?;
    let (response, send) = sender.send_request(request, false)?;
    let data_id = send.stream_id().as_u32();
    // Admission before any data operation; the host granted this exact
    // authority and the cooperating relay must also accept the CONNECT.
    let meter = Meter::new(
        session,
        u64::from(control_id),
        u64::from(data_id),
        spec.bytes_per_direction,
        spec.lifetime,
    )?;
    let response = response.await?;
    if response.status() != StatusCode::OK
        || response.headers().contains_key(header::CONTENT_LENGTH)
        || response.headers().contains_key(header::TRANSFER_ENCODING)
        || response.headers().contains_key("capsule-protocol")
    {
        return Err(H2HostError::Response);
    }
    let recv = response.into_body();
    if recv.stream_id().as_u32() != data_id {
        return Err(H2HostError::Response);
    }
    let (sent, received) = bridge(send, recv, local, &meter).await?;
    Ok(TcpFlowProof {
        control_stream_id: control_id,
        data_stream_id: data_id,
        payload_limit: session.payload_limit(),
        sent,
        received,
    })
}

pub(super) struct Meter {
    gate: Mutex<SessionGate>,
    channel: ChannelLease,
    flow: StreamLease,
    stream_id: u64,
    start: Instant,
    chunk: usize,
}

impl Meter {
    pub(super) fn new(
        session: Negotiated,
        control: u64,
        data: u64,
        cap: usize,
        lifetime: Duration,
    ) -> Result<Self, H2HostError> {
        let count = cap as u64;
        let usage = Usage {
            records: count,
            bytes: count,
        };
        let channel = session.channel();
        let mut gate = SessionGate::new(
            session,
            control,
            Policy {
                active_streams: 1,
                lifetime_streams: 1,
                per_stream: usage,
                per_session: usage,
                lifetime_ms: lifetime.as_millis().min(u128::from(u64::MAX)) as u64,
            },
            0,
        )?;
        let flow = gate.open(channel, data, FlowKind::Tcp, 0)?;
        Ok(Self {
            gate: Mutex::new(gate),
            channel,
            flow,
            stream_id: data,
            start: Instant::now(),
            chunk: CHUNK.min(usize::from(session.payload_limit())),
        })
    }

    fn now_ms(&self) -> u64 {
        self.start.elapsed().as_millis().min(u128::from(u64::MAX)) as u64
    }

    fn charge(&self, direction: Direction, bytes: usize) -> Result<(), H2HostError> {
        let mut gate = self.gate.lock().map_err(|_| H2HostError::Closed)?;
        gate.charge(
            self.channel,
            self.flow,
            self.stream_id,
            direction,
            bytes,
            self.now_ms(),
        )?;
        Ok(())
    }

    fn close(&self, sent: u64, received: u64) -> Result<(), H2HostError> {
        let mut gate = self.gate.lock().map_err(|_| H2HostError::Closed)?;
        if gate.usage(Direction::Send).bytes != sent
            || gate.usage(Direction::Receive).bytes != received
        {
            return Err(H2HostError::Response);
        }
        gate.close(self.channel, self.flow, self.stream_id, self.now_ms())?;
        gate.shutdown(self.channel)?;
        Ok(())
    }
}

async fn send_chunk(send: &mut h2::SendStream<Bytes>, mut bytes: Bytes) -> Result<(), H2HostError> {
    while !bytes.is_empty() {
        let wanted = bytes.len();
        send.reserve_capacity(wanted);
        let count = loop {
            let available = send.capacity().min(wanted);
            if available > 0 {
                break available;
            }
            std::future::poll_fn(|cx| send.poll_capacity(cx))
                .await
                .ok_or(H2HostError::Closed)??;
        };
        send.send_data(bytes.split_to(count), false)?;
    }
    Ok(())
}

/// Shared scoped payload pump. In each direction reserve bounded bytes
/// before delivery, wait for actual H2 flow control, never hold the meter
/// lock across await, return receive capacity only after local write.
/// FIN is not a charged TCP payload. Either side's error cancels the other.
pub(super) async fn bridge<S>(
    mut send: h2::SendStream<Bytes>,
    mut recv: h2::RecvStream,
    local: S,
    meter: &Meter,
) -> Result<(u64, u64), H2HostError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let (mut read, mut write) = tokio::io::split(local);
    let upload = async {
        let mut sent = 0u64;
        let mut buffer = [0; CHUNK];
        loop {
            let size = read.read(&mut buffer[..meter.chunk]).await?;
            if size == 0 {
                send.send_data(Bytes::new(), true)?;
                return Ok::<_, H2HostError>(sent);
            }
            meter.charge(Direction::Send, size)?;
            send_chunk(&mut send, Bytes::copy_from_slice(&buffer[..size])).await?;
            sent += size as u64;
        }
    };
    let download = async {
        let mut received = 0u64;
        while let Some(data) = recv.data().await {
            let data = data?;
            for chunk in data.chunks(meter.chunk) {
                meter.charge(Direction::Receive, chunk.len())?;
                write.write_all(chunk).await?;
                recv.flow_control().release_capacity(chunk.len())?;
                received += chunk.len() as u64;
            }
        }
        if recv.trailers().await?.is_some() {
            return Err(H2HostError::Response);
        }
        write.shutdown().await?;
        Ok::<_, H2HostError>(received)
    };
    let (sent, received) = tokio::try_join!(upload, download)?;
    meter.close(sent, received)?;
    Ok((sent, received))
}
