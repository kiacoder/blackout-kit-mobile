//! Userspace Netstack: translates raw TUN IP packets into flows.
//!
//! Architecture:
//! - `TunDevice` owns the Android TUN file descriptor (raw packet I/O).
//! - `NetstackCore` terminates TCP properly via smoltcp (handshake,
//!   reassembly, ACKs, FIN/RST) — each app connection masquerades as the
//!   real destination. Relay data flows both directions:
//!   app → smoltcp socket → upstream pump → outbound (direct / VLESS).
//! - UDP is relayed via per-flow datagram sockets; responses are rebuilt
//!   as full IP/UDP packets (correct headers + checksums) and injected
//!   back into the TUN.
//! - Egress packets (handshake ACKs, FINs, relayed responses) travel the
//!   egress channel to the writer task, which writes them to the TUN fd.
//!
//! IPv6 is not relayed yet (v6-through-core needs a real v6 netstack);
//! v6 packets are counted and dropped, and apps fall back over v4.

mod device;
mod flows;
mod packet;

#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use smoltcp::iface::{Interface, SocketSet};
use smoltcp::socket::tcp::{Socket as TcpSocket, SocketBuffer, State as TcpState};
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr, Ipv4Address, Ipv6Address};
use tokio::sync::mpsc;

use crate::outbound::TcpOutbound;
use device::ChannelDevice;
use flows::{FlowKey, TcpFlow, UdpFlow, UpstreamMsg};

/// Must match VPN_MTU in BlackoutVpnService.kt.
const TUN_MTU: usize = 1400;
const TCP_MAX_FLOWS: usize = 256;
const UDP_MAX_FLOWS: usize = 256;
const TCP_SOCKET_BUFFER_BYTES: usize = 32 * 1024;
const UPSTREAM_CHANNEL_CAPACITY: usize = 16;
const PENDING_CHUNK_LIMIT: usize = 4;
const INGRESS_PACKET_LIMIT: usize = 256;
const UDP_RECEIVE_BUDGET: usize = 16;
const EGRESS_CHANNEL_CAPACITY: usize = 4096;
/// Netstack servicing cadence. Fast enough for interactive traffic;
/// smoltcp timers (retransmits, delayed ACKs) tick between polls.
const TICK_MS: i64 = 10;
const UDP_IDLE_TIMEOUT_MS: i64 = 30_000;
/// Abort TCP flows that never completed their upstream dial.
const TCP_STALE_FLOW_MS: i64 = 120_000;
const CLEANUP_INTERVAL_MS: i64 = 1_000;
/// The TUN interface address configured by BlackoutVpnService.kt is
/// 10.111.222.1/30; the core masquerades from the sibling address.
const CORE_INTERFACE_ADDR: (u8, u8, u8, u8) = (10, 111, 222, 2);
const CORE_INTERFACE_PREFIX: u8 = 30;

pub struct TunDevice {
    #[cfg(unix)]
    io: tokio::io::unix::AsyncFd<std::os::fd::OwnedFd>,
}

impl TunDevice {
    /// Duplicate the caller's nonblocking descriptor exactly once. Never
    /// alter its shared file-status flags or take ownership of the original.
    /// Must be called in a Tokio runtime with I/O enabled.
    #[cfg(unix)]
    pub fn new(fd: i32) -> std::io::Result<Self> {
        use std::os::fd::FromRawFd;
        // SAFETY: fcntl checks the supplied descriptor; the successful
        // duplicate is independently owned and closed by OwnedFd.
        let duplicate = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
        if duplicate < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let owned = unsafe { std::os::fd::OwnedFd::from_raw_fd(duplicate) };
        let flags = unsafe { libc::fcntl(duplicate, libc::F_GETFL) };
        if flags < 0 {
            return Err(std::io::Error::last_os_error());
        }
        if flags & libc::O_NONBLOCK == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "TUN descriptor must already be nonblocking",
            ));
        }
        Ok(Self {
            // SAFETY: OwnedFd retains the same live descriptor until the
            // AsyncFd registration is dropped; no external close or replace.
            io: unsafe { tokio::io::unix::AsyncFd::register(owned)? },
        })
    }

    #[cfg(not(unix))]
    pub fn new(_fd: i32) -> std::io::Result<Self> {
        Err(std::io::Error::from(std::io::ErrorKind::Unsupported))
    }

    #[cfg(unix)]
    pub async fn read_packet(&self, buf: &mut [u8]) -> std::io::Result<usize> {
        use std::os::fd::AsRawFd;
        loop {
            let mut ready = self.io.readable().await?;
            match ready.try_io(|inner| {
                let n =
                    unsafe { libc::read(inner.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
                if n < 0 {
                    Err(std::io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Err(e)) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Ok(result) => return result,
                Err(_) => continue,
            }
        }
    }

    #[cfg(not(unix))]
    pub async fn read_packet(&self, _buf: &mut [u8]) -> std::io::Result<usize> {
        Err(std::io::Error::from(std::io::ErrorKind::Unsupported))
    }

    #[cfg(unix)]
    pub async fn write_packet(&self, buf: &[u8]) -> std::io::Result<usize> {
        use std::os::fd::AsRawFd;
        loop {
            let mut ready = self.io.writable().await?;
            match ready.try_io(|inner| {
                let n = unsafe { libc::write(inner.as_raw_fd(), buf.as_ptr().cast(), buf.len()) };
                if n < 0 {
                    Err(std::io::Error::last_os_error())
                } else if n as usize != buf.len() {
                    // TUN writes are packet-oriented. Never send a short
                    // write's remainder as a separate malformed packet.
                    Err(std::io::Error::from(std::io::ErrorKind::WriteZero))
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Err(e)) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Ok(result) => return result,
                Err(_) => continue,
            }
        }
    }

    #[cfg(not(unix))]
    pub async fn write_packet(&self, _buf: &[u8]) -> std::io::Result<usize> {
        Err(std::io::Error::from(std::io::ErrorKind::Unsupported))
    }
}

#[cfg(all(test, unix))]
mod tun_device_tests {
    use super::*;
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixDatagram;

    #[tokio::test]
    async fn cancellation_and_drop_preserve_borrowed_descriptor() {
        let (original, peer) = UnixDatagram::pair().unwrap();
        original.set_nonblocking(true).unwrap();
        let device = TunDevice::new(original.as_raw_fd()).unwrap();
        let duplicate = device.io.get_ref().as_raw_fd();
        assert_ne!(duplicate, original.as_raw_fd());
        assert_ne!(
            unsafe { libc::fcntl(duplicate, libc::F_GETFD) } & libc::FD_CLOEXEC,
            0
        );
        let mut buf = [0; 32];
        assert!(
            tokio::time::timeout(Duration::from_millis(20), device.read_packet(&mut buf))
                .await
                .is_err()
        );
        peer.send(b"fixture").unwrap();
        let n = tokio::time::timeout(Duration::from_secs(1), device.read_packet(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&buf[..n], b"fixture");
        assert_eq!(device.write_packet(b"reply").await.unwrap(), 5);
        assert_eq!(peer.recv(&mut buf).unwrap(), 5);
        drop(device);
        peer.send(b"still-open").unwrap();
        assert_eq!(original.recv(&mut buf).unwrap(), 10);
        assert_eq!(&buf[..10], b"still-open");
    }

    #[tokio::test]
    async fn blocking_descriptor_is_rejected_without_changing_flags() {
        let (original, _peer) = UnixDatagram::pair().unwrap();
        let fd = original.as_raw_fd();
        let before = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        assert!(TunDevice::new(fd).is_err());
        assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFL) }, before);
        assert!(TunDevice::new(-1).is_err());
    }
}

fn to_smoltcp_ip(ip: std::net::IpAddr) -> IpAddress {
    match ip {
        std::net::IpAddr::V4(v4) => IpAddress::Ipv4(Ipv4Address::from_octets(v4.octets())),
        std::net::IpAddr::V6(v6) => IpAddress::Ipv6(Ipv6Address::from_octets(v6.octets())),
    }
}

/// The netstack state machine: owns the smoltcp interface, the flow tables
/// and all relay logic. Fully host-testable (no real fds involved).
pub struct NetstackCore {
    device: ChannelDevice,
    iface: Interface,
    sockets: SocketSet<'static>,
    tcp_flows: HashMap<FlowKey, TcpFlow>,
    pumps: tokio::task::JoinSet<()>,
    udp_flows: HashMap<FlowKey, UdpFlow>,
    outbound: TcpOutbound,
    /// UDP relay is only safe when traffic is NOT proxied; with a proxy
    /// outbound, UDP would bypass the tunnel, so it is dropped instead.
    udp_relay_enabled: bool,
    started: std::time::Instant,
    last_cleanup_ms: i64,
}

impl NetstackCore {
    pub fn new(outbound: TcpOutbound, egress_tx: mpsc::Sender<Vec<u8>>) -> Self {
        let mut device = ChannelDevice::new(egress_tx, TUN_MTU);
        let mut config = smoltcp::iface::Config::new(HardwareAddress::Ip);
        config.random_seed = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos() as u64 ^ (d.as_secs() << 8))
            .unwrap_or(0xB1ACC07);
        let mut iface = Interface::new(config, &mut device, smoltcp::time::Instant::from_millis(0));
        iface.set_any_ip(true);
        let (a, b, c, d) = CORE_INTERFACE_ADDR;
        iface.update_ip_addrs(|addrs| {
            addrs
                .push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Address::from_octets([a, b, c, d])),
                    CORE_INTERFACE_PREFIX,
                ))
                .expect("core interface address slot");
        });
        // AnyIP acceptance requires a route whose gateway is one of our own
        // addresses (smoltcp routes.lookup → has_ip_addr(router)). The
        // default route through ourselves accepts packets to ANY v4 dst —
        // exactly what a TUN netstack masquerading as arbitrary servers needs.
        iface
            .routes_mut()
            .add_default_ipv4_route(Ipv4Address::from_octets([a, b, c, d]))
            .expect("core default route slot");
        let sockets = SocketSet::new(vec![]);
        let udp_relay_enabled = matches!(outbound, TcpOutbound::Direct);
        if !udp_relay_enabled {
            tracing::info!(
                outbound = %outbound.describe(),
                "UDP relay disabled: proxied UDP would bypass the tunnel"
            );
        }
        Self {
            device,
            iface,
            sockets,
            tcp_flows: HashMap::new(),
            pumps: tokio::task::JoinSet::new(),
            udp_flows: HashMap::new(),
            outbound,
            udp_relay_enabled,
            started: std::time::Instant::now(),
            last_cleanup_ms: 0,
        }
    }

    fn now_ms(&self) -> i64 {
        self.started.elapsed().as_millis() as i64
    }

    /// Feeds one captured TUN packet into the netstack. UDP datagrams are
    /// relayed directly (they never enter smoltcp); TCP packets may create
    /// a masquerade listener before smoltcp consumes the SYN.
    pub async fn ingest(&mut self, packet: Vec<u8>) {
        if packet.len() > TUN_MTU || self.device.ingress.len() >= INGRESS_PACKET_LIMIT {
            return;
        }
        if let Some(header) = packet::PacketHeader::parse(&packet) {
            if !header.src_ip.is_ipv4() {
                // IPv6 not relayed yet — dropped (counted by the driver).
                return;
            }
            match header.protocol {
                17 => {
                    if self.udp_relay_enabled {
                        self.handle_udp_datagram(&packet, &header).await;
                    } else {
                        tracing::debug!("UDP dropped (proxied outbound)");
                    }
                    return;
                }
                6 => {
                    let key = FlowKey {
                        src: header.src_ip,
                        src_port: header.src_port,
                        dst: header.dst_ip,
                        dst_port: header.dst_port,
                    };
                    // Only a fresh SYN (no ACK) opens a flow; retransmits of
                    // an already-known tuple are handled by smoltcp itself.
                    let is_syn = header.tcp_flags(&packet) == Some(0x02);
                    if is_syn && !self.tcp_flows.contains_key(&key) {
                        self.create_tcp_listener(&key);
                    }
                }
                _ => return,
            }
        } else {
            return;
        }
        self.device.ingress.push_back(packet);
    }

    /// One servicing step: poll smoltcp (consume ingress, emit egress),
    /// pump established TCP flows, pump UDP relay responses, and run the
    /// periodic cleanup.
    pub async fn tick(&mut self) {
        while let Some(result) = self.pumps.try_join_next() {
            if result.is_err_and(|e| !e.is_cancelled()) {
                tracing::warn!("upstream pump terminated unexpectedly");
            }
        }
        let now = smoltcp::time::Instant::from_millis(self.now_ms());
        let Self {
            iface,
            device,
            sockets,
            ..
        } = self;
        iface.poll(now, device, sockets);

        self.pump_tcp();
        self.pump_udp().await;

        let now_ms = self.now_ms();
        if now_ms - self.last_cleanup_ms >= CLEANUP_INTERVAL_MS {
            self.last_cleanup_ms = now_ms;
            self.cleanup(now_ms);
        }
    }

    fn create_tcp_listener(&mut self, key: &FlowKey) {
        if self.tcp_flows.len() >= TCP_MAX_FLOWS {
            tracing::warn!("TCP flow table full; refusing new connection");
            return;
        }
        let rx_buffer = SocketBuffer::new(vec![0u8; TCP_SOCKET_BUFFER_BYTES]);
        let tx_buffer = SocketBuffer::new(vec![0u8; TCP_SOCKET_BUFFER_BYTES]);
        let mut socket = TcpSocket::new(rx_buffer, tx_buffer);
        let listen_endpoint = (to_smoltcp_ip(key.dst), key.dst_port);
        if let Err(error) = socket.listen(listen_endpoint) {
            tracing::warn!(error = ?error, "cannot listen on target endpoint");
            return;
        }
        let handle = self.sockets.add(socket);
        self.tcp_flows
            .insert(*key, TcpFlow::new(handle, self.now_ms()));
        tracing::debug!("new TCP flow masquerading as target");
    }

    fn pump_tcp(&mut self) {
        let now_ms = self.now_ms();
        let keys: Vec<FlowKey> = self.tcp_flows.keys().copied().collect();
        for key in keys {
            let Some(flow) = self.tcp_flows.get_mut(&key) else {
                continue;
            };
            let handle = flow.handle;
            let socket = self.sockets.get_mut::<TcpSocket>(handle);

            // a) Handshake finished → dial upstream through the dispatcher.
            if !flow.connecting && socket.state() == TcpState::Established {
                flow.connecting = true;
                if self.pumps.len() >= TCP_MAX_FLOWS {
                    socket.abort();
                    flow.dead = true;
                    continue;
                }
                // Two channels: pump→netstack (upstream data) and
                // netstack→pump (app data). Both directions need capacity.
                let (to_netstack_tx, net_rx) =
                    mpsc::channel::<UpstreamMsg>(UPSTREAM_CHANNEL_CAPACITY);
                let (net_tx, to_pump_rx) = mpsc::channel::<UpstreamMsg>(UPSTREAM_CHANNEL_CAPACITY);
                flow.up_tx = Some(net_tx);
                flow.up_rx = Some(net_rx);
                flow.pump = Some(flows::spawn_upstream_pump(
                    &mut self.pumps,
                    self.outbound.clone(),
                    key.target(),
                    to_netstack_tx,
                    to_pump_rx,
                ));
            }

            // b) Stale dial guard: never-established flows are torn down.
            if !flow.connecting && now_ms - flow.created_ms > TCP_STALE_FLOW_MS {
                tracing::warn!("flow never established; aborting");
                socket.abort();
                flow.dead = true;
            }

            // c) Drain upstream messages into the pending queue.
            if let Some(up_rx) = flow.up_rx.as_mut() {
                // Leave excess data in the bounded channel to propagate
                // backpressure to the upstream stream.
                while flow.pending_to_socket.len() < PENDING_CHUNK_LIMIT {
                    let msg = match up_rx.try_recv() {
                        Ok(msg) => msg,
                        Err(mpsc::error::TryRecvError::Empty) => break,
                        Err(mpsc::error::TryRecvError::Disconnected) => {
                            if !flow.upstream_eof_seen {
                                socket.abort();
                                flow.dead = true;
                            }
                            break;
                        }
                    };
                    match msg {
                        UpstreamMsg::Data(chunk) => {
                            flow.pending_to_socket.push_back(chunk);
                        }
                        UpstreamMsg::Eof => {
                            flow.upstream_eof_seen = true;
                        }
                        UpstreamMsg::DialFailed => {
                            tracing::info!("refusing flow (outbound cannot dial)");
                            socket.abort();
                            flow.dead = true;
                            break;
                        }
                    }
                }
            }
            // d) Push pending upstream data into the smoltcp tx buffer.
            // MUST happen before the FIN gate below, or in-flight data
            // would be dropped when the upstream EOF arrives.
            while let Some(chunk) = flow.pending_to_socket.front_mut() {
                if !socket.can_send() {
                    break;
                }
                match socket.send_slice(chunk) {
                    Ok(0) => break, // tx buffer full
                    Ok(n) if n >= chunk.len() => {
                        flow.pending_to_socket.pop_front();
                    }
                    Ok(n) => {
                        chunk.drain(..n);
                        break;
                    }
                    Err(_) => {
                        socket.abort();
                        flow.dead = true;
                        break;
                    }
                }
            }
            if flow.upstream_eof_seen && flow.pending_to_socket.is_empty() && socket.may_send() {
                // FIN toward the app once our tx buffer has drained (smoltcp
                // queues the FIN behind buffered data). Gated on may_send so
                // it fires exactly once per flow.
                socket.close();
            }

            // e') Peer-FIN probe: after the peer's FIN, the rx buffer is
            // empty so can_recv() is false and the recv loop above never
            // runs. A recv_slice attempt errors with Finished exactly when
            // the peer has closed — that error drives the close chain.
            if !flow.peer_eof_seen && flow.up_tx.is_some() && !socket.can_recv() {
                let mut probe = [0u8; 1];
                if socket.recv_slice(&mut probe).is_err() {
                    flow.peer_eof_seen = true;
                }
            }

            // e) Move app data from the smoltcp rx buffer toward upstream.
            while socket.can_recv() && flow.pending_to_upstream.len() < PENDING_CHUNK_LIMIT {
                let mut buf = [0u8; 16384];
                match socket.recv_slice(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        flow.pending_to_upstream.push_back(buf[..n].to_vec());
                    }
                    // Finished (peer FIN) or illegal: stop reading either way.
                    Err(_) => {
                        flow.peer_eof_seen = true;
                        break;
                    }
                }
            }
            if let Some(up_tx) = flow.up_tx.as_mut() {
                while let Some(chunk) = flow.pending_to_upstream.pop_front() {
                    match up_tx.try_send(UpstreamMsg::Data(chunk)) {
                        Ok(()) => {}
                        Err(mpsc::error::TrySendError::Full(UpstreamMsg::Data(chunk))) => {
                            flow.pending_to_upstream.push_front(chunk);
                            break;
                        }
                        Err(_) => {
                            socket.abort();
                            flow.dead = true;
                            flow.up_tx = None;
                            break;
                        }
                    }
                }
            }
            if flow.peer_eof_seen && flow.pending_to_upstream.is_empty() && !socket.can_recv() {
                // Dropping the sender closes the channel → the pump shuts
                // the upstream write half (FIN toward the server).
                flow.up_tx = None;
            }

            // f) Retire finished flows. Aborted sockets are kept for one
            // extra poll: smoltcp emits the RST from the CLOSED state during
            // dispatch, so removing the socket in the same tick would eat it.
            let state = socket.state();
            let remove = if flow.dead {
                if flow.rst_flushed {
                    true
                } else {
                    flow.rst_flushed = true;
                    false
                }
            } else {
                state == TcpState::Closed || state == TcpState::TimeWait
            };
            if remove {
                self.sockets.remove(handle);
                self.tcp_flows.remove(&key);
            }
        }
    }

    async fn handle_udp_datagram(&mut self, packet: &[u8], header: &packet::PacketHeader) {
        let Some(payload) = packet::udp_payload(packet, header) else {
            return;
        };
        if payload.len() > TUN_MTU.saturating_sub(28) {
            tracing::debug!(
                len = payload.len(),
                "UDP datagram exceeds TUN MTU; dropping"
            );
            return;
        }
        let key = FlowKey {
            src: header.src_ip,
            src_port: header.src_port,
            dst: header.dst_ip,
            dst_port: header.dst_port,
        };
        let now_ms = self.now_ms();
        if !self.udp_flows.contains_key(&key) {
            if self.udp_flows.len() >= UDP_MAX_FLOWS {
                self.evict_oldest_udp_flow();
            }
            match tokio::net::UdpSocket::bind("0.0.0.0:0").await {
                Ok(socket) => {
                    self.udp_flows.insert(
                        key,
                        UdpFlow {
                            socket,
                            last_active_ms: now_ms,
                        },
                    );
                }
                Err(error) => {
                    tracing::warn!(error = %error, "cannot bind UDP relay socket");
                    return;
                }
            }
        }
        let Some(flow) = self.udp_flows.get_mut(&key) else {
            return;
        };
        let target = key.target();
        match flow.socket.send_to(payload, target).await {
            Ok(_) => flow.last_active_ms = now_ms,
            Err(error) => tracing::warn!(error_kind = ?error.kind(), "UDP relay send failed"),
        }
    }

    async fn pump_udp(&mut self) {
        if !self.udp_relay_enabled || self.udp_flows.is_empty() {
            return;
        }
        let keys: Vec<FlowKey> = self.udp_flows.keys().copied().collect();
        let now_ms = self.now_ms();
        let ip_id = (now_ms & 0xffff) as u16;
        let mut buf = [0u8; 65536];
        for key in keys {
            let Some(flow) = self.udp_flows.get_mut(&key) else {
                continue;
            };
            for _ in 0..UDP_RECEIVE_BUDGET {
                match flow.socket.try_recv_from(&mut buf) {
                    Ok((n, _from)) => {
                        flow.last_active_ms = now_ms;
                        if n > TUN_MTU.saturating_sub(28) {
                            continue;
                        }
                        // Full-cone style rewrite: the response is rebuilt as
                        // if it came from the ORIGINAL destination so the
                        // app's conntrack accepts it.
                        let response = packet::build_udp_response_packet(
                            key.dst,
                            key.dst_port,
                            key.src,
                            key.src_port,
                            &buf[..n],
                            ip_id,
                        );
                        if response.is_empty() {
                            continue;
                        }
                        let _ = self.device.egress_tx.try_send(response);
                    }
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(error) => {
                        tracing::warn!(error_kind = ?error.kind(), "UDP relay socket error");
                        self.udp_flows.remove(&key);
                        break;
                    }
                }
            }
        }
    }

    fn evict_oldest_udp_flow(&mut self) {
        let oldest = self
            .udp_flows
            .iter()
            .min_by_key(|(_, flow)| flow.last_active_ms)
            .map(|(key, _)| *key);
        if let Some(key) = oldest {
            self.udp_flows.remove(&key);
        }
    }

    fn cleanup(&mut self, now_ms: i64) {
        // TCP: retire flows that finished or rotted.
        let stale_keys: Vec<FlowKey> = self
            .tcp_flows
            .iter()
            .filter(|(_, flow)| flow.quiesced() && now_ms - flow.created_ms > 5_000)
            .map(|(key, _)| *key)
            .collect();
        for key in stale_keys {
            if let Some(flow) = self.tcp_flows.remove(&key) {
                let socket = self.sockets.get_mut::<TcpSocket>(flow.handle);
                if socket.state() != TcpState::Closed {
                    socket.abort();
                }
                self.sockets.remove(flow.handle);
                tracing::debug!("quiesced TCP flow retired");
            }
        }
        // UDP: drop idle flows.
        self.udp_flows
            .retain(|_, flow| now_ms - flow.last_active_ms <= UDP_IDLE_TIMEOUT_MS);
    }

    async fn shutdown(&mut self) {
        self.tcp_flows.clear();
        self.udp_flows.clear();
        // Cancel and join even pumps blocked on their upstream socket.
        self.pumps.shutdown().await;
    }

    #[cfg(test)]
    pub(crate) fn tcp_flow_count(&self) -> usize {
        self.tcp_flows.len()
    }
}

/// Continuous netstack loop: reads raw packets from the TUN fd, feeds the
/// core, and writes egress packets back through the writer task.
pub async fn run_tun_netstack(
    tun_device: Arc<TunDevice>,
    stats: Arc<crate::EngineStats>,
    is_running: Arc<AtomicBool>,
    outbound: TcpOutbound,
    mut shutdown_rx: tokio::sync::oneshot::Receiver<()>,
) {
    tracing::info!(outbound = %outbound.describe(), "netstack loop starting");

    // Writer task: sends proxy responses back into the TUN fd. This is the
    // return path — previously nothing ever fed it, so responses were lost.
    let (egress_tx, mut egress_rx) = mpsc::channel::<Vec<u8>>(EGRESS_CHANNEL_CAPACITY);
    // Both futures belong to the session. Dropping the session cancels the
    // pending read and write rather than leaving a detached descriptor owner.
    let writer = async {
        while let Some(packet) = egress_rx.recv().await {
            match tun_device.write_packet(&packet).await {
                Ok(n) => {
                    stats.rx_bytes.fetch_add(n as u64, Ordering::Relaxed);
                    stats.rx_packets.fetch_add(1, Ordering::Relaxed);
                }
                Err(error) => {
                    tracing::warn!(error_kind = ?error.kind(), "TUN device write error");
                    break;
                }
            }
        }
    };
    let mut core = NetstackCore::new(outbound, egress_tx);
    let reader = async {
        // Reader borrows the core; it stays available to join pumps on exit.
        let mut buf = vec![0u8; 65535];
        let mut ticker = tokio::time::interval(Duration::from_millis(TICK_MS as u64));
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

        while is_running.load(Ordering::Relaxed) {
            tokio::select! {
                _ = ticker.tick() => {
                    core.tick().await;
                }
                read = tun_device.read_packet(&mut buf) => {
                    match read {
                        Ok(n) if n > 0 => {
                            stats.tx_bytes.fetch_add(n as u64, Ordering::Relaxed);
                            stats.tx_packets.fetch_add(1, Ordering::Relaxed);
                            core.ingest(buf[..n].to_vec()).await;
                            core.tick().await;
                        }
                        Ok(_) => break,
                        Err(error) => {
                            tracing::warn!(error = %error, "TUN device read error");
                            break;
                        }
                    }
                }
            }
        }
    };
    tokio::select! {
        _ = writer => {},
        _ = reader => {},
        _ = &mut shutdown_rx => {},
    }
    core.shutdown().await;
    tracing::info!("netstack loop exited");
}
