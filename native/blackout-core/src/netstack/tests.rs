//! Host integration tests: exercise the netstack end-to-end without any
//! real TUN fd. A second smoltcp interface plays the "Android app" side,
//! channel-paired with the netstack core; the upstream is a real loopback
//! TCP/UDP echo served by the test runtime.

use std::collections::VecDeque;
use std::net::{IpAddr, Ipv4Addr};

use smoltcp::iface::{Config as IfaceConfig, Interface, SocketSet};
use smoltcp::socket::tcp::{Socket as TcpSocket, SocketBuffer, State as TcpState};
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr, Ipv4Address};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::packet::{internet_checksum, PacketHeader};
use super::{NetstackCore, TICK_MS};
use crate::outbound::TcpOutbound;

/// App-side smoltcp device: its egress feeds the netstack's ingress and
/// vice versa (wired by the Harness drive loop below).
struct ClientDevice {
    ingress: VecDeque<Vec<u8>>,
    egress: VecDeque<Vec<u8>>,
}

impl smoltcp::phy::Device for ClientDevice {
    type RxToken<'a> = ClientRxToken;
    type TxToken<'a> = ClientTxToken<'a>;

    fn receive(
        &mut self,
        _timestamp: smoltcp::time::Instant,
    ) -> Option<(Self::RxToken<'_>, Self::TxToken<'_>)> {
        let packet = self.ingress.pop_front()?;
        Some((ClientRxToken(packet), ClientTxToken(&mut self.egress)))
    }

    fn transmit(&mut self, _timestamp: smoltcp::time::Instant) -> Option<Self::TxToken<'_>> {
        Some(ClientTxToken(&mut self.egress))
    }

    fn capabilities(&self) -> smoltcp::phy::DeviceCapabilities {
        let mut caps = smoltcp::phy::DeviceCapabilities::default();
        caps.medium = smoltcp::phy::Medium::Ip;
        caps.max_transmission_unit = 1400;
        caps
    }
}

struct ClientRxToken(Vec<u8>);

impl smoltcp::phy::RxToken for ClientRxToken {
    fn consume<R, F>(self, f: F) -> R
    where
        F: FnOnce(&[u8]) -> R,
    {
        f(&self.0)
    }
}

struct ClientTxToken<'a>(&'a mut VecDeque<Vec<u8>>);

impl smoltcp::phy::TxToken for ClientTxToken<'_> {
    fn consume<R, F>(self, len: usize, f: F) -> R
    where
        F: FnOnce(&mut [u8]) -> R,
    {
        let mut buf = vec![0u8; len];
        let result = f(&mut buf);
        self.0.push_back(buf);
        result
    }
}

/// Drives the netstack core and a client-side smoltcp interface against
/// each other over in-memory packet queues.
struct Harness {
    core: NetstackCore,
    egress_rx: tokio::sync::mpsc::Receiver<Vec<u8>>,
    client_iface: Interface,
    client_sockets: SocketSet<'static>,
    client_device: ClientDevice,
    /// Test-visible copy of every packet the netstack emitted toward the
    /// "app" (the client iface consumes its own ingress queue during poll,
    /// dropping packets it has no socket for — e.g. relayed UDP responses).
    app_ingress: VecDeque<Vec<u8>>,
    round: i64,
}

const CLIENT_ADDR: Ipv4Addr = Ipv4Addr::new(10, 0, 0, 5);

static TRACING: std::sync::Once = std::sync::Once::new();

/// Enable tracing output during tests (RUST_LOG=debug cargo test ...).
fn init_tracing() {
    TRACING.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
            .try_init();
    });
}

impl Harness {
    fn new(core: NetstackCore, egress_rx: tokio::sync::mpsc::Receiver<Vec<u8>>) -> Self {
        let mut client_device = ClientDevice {
            ingress: VecDeque::new(),
            egress: VecDeque::new(),
        };
        let mut config = IfaceConfig::new(HardwareAddress::Ip);
        config.random_seed = 42;
        let mut client_iface = Interface::new(
            config,
            &mut client_device,
            smoltcp::time::Instant::from_millis(0),
        );
        client_iface.update_ip_addrs(|addrs| {
            addrs
                .push(IpCidr::new(
                    IpAddress::Ipv4(Ipv4Address::from_octets(CLIENT_ADDR.octets())),
                    24,
                ))
                .expect("client addr slot");
        });
        let client_sockets = SocketSet::new(vec![]);
        Self {
            core,
            egress_rx,
            client_iface,
            client_sockets,
            client_device,
            app_ingress: VecDeque::new(),
            round: 0,
        }
    }

    async fn drive(&mut self) {
        self.round += 1;
        let now = smoltcp::time::Instant::from_millis(self.round * TICK_MS);

        // Client-emitted packets → netstack ingress.
        while let Some(pkt) = self.client_device.egress.pop_front() {
            self.core.ingest(pkt).await;
        }
        // Netstack servicing step.
        self.core.tick().await;
        // Netstack egress → client ingress (plus a test-visible copy).
        while let Ok(pkt) = self.egress_rx.try_recv() {
            self.app_ingress.push_back(pkt.clone());
            self.client_device.ingress.push_back(pkt);
        }
        // Client servicing step.
        self.client_iface
            .poll(now, &mut self.client_device, &mut self.client_sockets);
    }

    async fn drive_until(
        &mut self,
        mut condition: impl FnMut(&mut Harness) -> bool,
        max_rounds: usize,
        what: &str,
    ) {
        for _ in 0..max_rounds {
            self.drive().await;
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
            if condition(self) {
                return;
            }
        }
        panic!("harness timeout waiting for: {what}");
    }
}

fn app_client_socket() -> TcpSocket<'static> {
    let rx = SocketBuffer::new(vec![0u8; 16 * 1024]);
    let tx = SocketBuffer::new(vec![0u8; 16 * 1024]);
    TcpSocket::new(rx, tx)
}

async fn spawn_tcp_echo() -> std::net::SocketAddr {
    // Returning the addr requires capturing it before spawning; use a oneshot.
    let (tx, rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let listener = match tokio::net::TcpListener::bind("127.0.0.1:0").await {
            Ok(l) => l,
            Err(_) => return,
        };
        let _ = tx.send(listener.local_addr().unwrap());
        loop {
            let Ok((mut sock, _)) = listener.accept().await else {
                return;
            };
            tokio::spawn(async move {
                let mut buf = [0u8; 4096];
                loop {
                    match sock.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if sock.write_all(&buf[..n]).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            });
        }
    });
    rx.await.expect("echo server did not bind")
}

fn drain_client_socket(harness: &mut Harness, handle: smoltcp::iface::SocketHandle) -> Vec<u8> {
    let socket = harness.client_sockets.get_mut::<TcpSocket>(handle);
    let mut received = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        match socket.recv_slice(&mut buf) {
            Ok(0) => break,
            Ok(n) => received.extend_from_slice(&buf[..n]),
            Err(_) => break,
        }
    }
    received
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tcp_echo_flows_bidirectionally_through_netstack() {
    let echo_addr = spawn_tcp_echo().await;
    let echo_ip = match echo_addr.ip() {
        IpAddr::V4(v4) => v4,
        other => panic!("unexpected echo server family: {other}"),
    };

    let (egress_tx, egress_rx) = tokio::sync::mpsc::channel(4096);
    let core = NetstackCore::new(TcpOutbound::Direct, egress_tx);
    let mut harness = Harness::new(core, egress_rx);

    // The "app" opens a connection to the echo server THROUGH the netstack.
    let handle = harness.client_sockets.add(app_client_socket());
    let remote = (
        IpAddress::Ipv4(Ipv4Address::from_octets(echo_ip.octets())),
        echo_addr.port(),
    );
    let local = (
        IpAddress::Ipv4(Ipv4Address::from_octets(CLIENT_ADDR.octets())),
        40000u16,
    );
    {
        let cx = harness.client_iface.context();
        harness
            .client_sockets
            .get_mut::<TcpSocket>(handle)
            .connect(cx, remote, local)
            .expect("client connect");
    }

    // Handshake completes; the netstack then dials the real loopback echo.
    harness
        .drive_until(
            |h| h.client_sockets.get::<TcpSocket>(handle).state() == TcpState::Established,
            400,
            "client handshake established",
        )
        .await;

    // App sends data; the echo must come back through the whole pipeline:
    // client → netstack socket → pump → loopback echo → pump → netstack → app.
    const PAYLOAD: &[u8] = b"hello blackout core, round trip me";
    {
        let socket = harness.client_sockets.get_mut::<TcpSocket>(handle);
        socket.send_slice(PAYLOAD).expect("client send");
    }

    harness
        .drive_until(
            |h| drain_client_socket(h, handle).len() >= PAYLOAD.len(),
            600,
            "echo payload received by app",
        )
        .await;

    // App closes; the FIN must propagate and the flow must retire.
    {
        let socket = harness.client_sockets.get_mut::<TcpSocket>(handle);
        socket.close();
    }
    harness
        .drive_until(
            |h| h.core.tcp_flow_count() == 0,
            400,
            "flow retirement after close",
        )
        .await;
    assert_eq!(
        harness.core.tcp_flow_count(),
        0,
        "flow must retire after close"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn udp_relay_injects_wellformed_response_packets() {
    init_tracing();
    // UDP echo "server" = the "DNS server". Owned by the test (not spawned)
    // so the test can verify exactly one request/reply exchange.
    let echo = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let echo_addr = echo.local_addr().unwrap();
    let echo_ip = match echo_addr.ip() {
        IpAddr::V4(v4) => v4,
        other => panic!("unexpected echo server family: {other}"),
    };

    let (egress_tx, egress_rx) = tokio::sync::mpsc::channel(4096);
    let core = NetstackCore::new(TcpOutbound::Direct, egress_tx);
    let mut harness = Harness::new(core, egress_rx);

    // Craft an app→server UDP datagram as it would arrive on the TUN.
    let app_port = 5555u16;
    let payload = b"blackout-udp-probe";
    let mut datagram = Vec::new();
    datagram.push(0x45);
    datagram.extend_from_slice(&[0]); // TOS (1 byte)
    let total_len = (20 + 8 + payload.len()) as u16;
    datagram.extend_from_slice(&total_len.to_be_bytes());
    datagram.extend_from_slice(&[0, 0, 0, 0]); // id + flags
    datagram.push(64);
    datagram.push(17);
    datagram.extend_from_slice(&[0, 0]); // header checksum zeroed on purpose
    datagram.extend_from_slice(&CLIENT_ADDR.octets());
    datagram.extend_from_slice(&echo_ip.octets());
    datagram.extend_from_slice(&app_port.to_be_bytes());
    datagram.extend_from_slice(&echo_addr.port().to_be_bytes());
    datagram.extend_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
    datagram.extend_from_slice(&[0, 0]); // udp checksum zeroed
    datagram.extend_from_slice(payload);

    harness.core.ingest(datagram).await;
    harness.drive().await;

    // The relay socket must have forwarded the payload to the echo server.
    let mut rx_buf = [0u8; 2048];
    let (n, relay_from) = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        echo.recv_from(&mut rx_buf),
    )
    .await
    .expect("echo must receive within timeout")
    .expect("echo recv");
    assert_eq!(&rx_buf[..n], payload);
    assert_eq!(n, payload.len());

    // The echo replies to the relay socket; the netstack must rebuild it as
    // a full IP packet masquerading as the original destination.
    echo.send_to(payload, relay_from).await.unwrap();
    let mut response: Option<Vec<u8>> = None;
    for _ in 0..200 {
        harness.drive().await;
        // Netstack egress is mirrored into app_ingress by drive().
        while let Some(pkt) = harness.app_ingress.pop_front() {
            if let Some(header) = PacketHeader::parse(&pkt) {
                if header.protocol == 17 && header.src_port == echo_addr.port() {
                    response = Some(pkt);
                    break;
                }
            }
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        if response.is_some() {
            break;
        }
    }
    let response = response.expect("netstack must emit a UDP response packet");
    let header = PacketHeader::parse(&response).unwrap();
    assert_eq!(
        header.src_ip,
        IpAddr::V4(echo_ip),
        "src must masquerade as the original target"
    );
    assert_eq!(header.dst_ip, IpAddr::V4(CLIENT_ADDR));
    assert_eq!(header.src_port, echo_addr.port());
    assert_eq!(header.dst_port, app_port);

    // IPv4 header checksum must be valid.
    let mut stripped = response.clone();
    stripped[10..12].copy_from_slice(&[0, 0]);
    assert_eq!(
        internet_checksum(&stripped[..20]).to_be_bytes(),
        response[10..12]
    );

    // UDP payload content must survive the round trip.
    let udp = super::packet::udp_payload(&response, &header).unwrap();
    assert_eq!(udp, payload);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unsupported_outbound_resets_flows_instead_of_leaking() {
    let (egress_tx, egress_rx) = tokio::sync::mpsc::channel(4096);
    let core = NetstackCore::new(
        TcpOutbound::Unsupported {
            protocol: "hysteria2",
            reason: "test".to_string(),
        },
        egress_tx,
    );
    let mut harness = Harness::new(core, egress_rx);

    let handle = harness.client_sockets.add(app_client_socket());
    // Any address works — the flow must be RST'd before any dial attempt,
    // never silently relayed direct.
    let remote = (
        IpAddress::Ipv4(Ipv4Address::from_octets(
            Ipv4Addr::new(203, 0, 113, 7).octets(),
        )),
        443u16,
    );
    let local = (
        IpAddress::Ipv4(Ipv4Address::from_octets(CLIENT_ADDR.octets())),
        40100u16,
    );
    {
        let cx = harness.client_iface.context();
        harness
            .client_sockets
            .get_mut::<TcpSocket>(handle)
            .connect(cx, remote, local)
            .expect("client connect");
    }

    let mut saw_rst = false;
    for _ in 0..300 {
        harness.drive().await;
        // Netstack egress (the RST) is mirrored into app_ingress by drive().
        while let Some(pkt) = harness.app_ingress.pop_front() {
            if let Some(header) = PacketHeader::parse(&pkt) {
                if let Some(flags) = header.tcp_flags(&pkt) {
                    if flags & 0x04 != 0 {
                        saw_rst = true;
                    }
                }
            }
        }
        tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        if saw_rst && harness.core.tcp_flow_count() == 0 {
            break;
        }
    }
    assert!(
        saw_rst,
        "unsupported outbound must RST the flow (no silent leak)"
    );
    assert_eq!(harness.core.tcp_flow_count(), 0, "refused flow must retire");
}

#[tokio::test]
async fn session_shutdown_joins_stalled_upstream_tasks() {
    struct DropSignal(Option<tokio::sync::oneshot::Sender<()>>);
    impl Drop for DropSignal {
        fn drop(&mut self) {
            if let Some(tx) = self.0.take() {
                let _ = tx.send(());
            }
        }
    }

    let (egress, _receiver) = tokio::sync::mpsc::channel(16);
    let mut core = NetstackCore::new(TcpOutbound::Direct, egress);
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let (dropped_tx, mut dropped_rx) = tokio::sync::oneshot::channel();
    core.pumps.spawn(async move {
        let _owned = DropSignal(Some(dropped_tx));
        let _ = started_tx.send(());
        std::future::pending::<()>().await;
    });
    started_rx.await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(1), core.shutdown())
        .await
        .unwrap();
    assert!(core.pumps.is_empty());
    assert_eq!(dropped_rx.try_recv(), Ok(()));
}

#[tokio::test]
async fn stalled_consumer_keeps_pending_queue_bounded() {
    use super::{FlowKey, UpstreamMsg, PENDING_CHUNK_LIMIT, UPSTREAM_CHANNEL_CAPACITY};
    let (egress, _receiver) = tokio::sync::mpsc::channel(16);
    let mut core = NetstackCore::new(TcpOutbound::Direct, egress);
    let key = FlowKey {
        src: IpAddr::V4(CLIENT_ADDR),
        src_port: 40123,
        dst: IpAddr::V4(Ipv4Addr::LOCALHOST),
        dst_port: 12345,
    };
    core.create_tcp_listener(&key);
    let (tx, rx) = tokio::sync::mpsc::channel(UPSTREAM_CHANNEL_CAPACITY);
    let flow = core.tcp_flows.get_mut(&key).unwrap();
    flow.connecting = true;
    flow.up_rx = Some(rx);
    for _ in 0..UPSTREAM_CHANNEL_CAPACITY {
        tx.try_send(UpstreamMsg::Data(vec![1; 16384])).unwrap();
    }
    for _ in 0..100 {
        core.pump_tcp();
        assert_eq!(
            core.tcp_flows[&key].pending_to_socket.len(),
            PENDING_CHUNK_LIMIT
        );
        while tx.try_send(UpstreamMsg::Data(vec![2; 16384])).is_ok() {}
        assert_eq!(tx.capacity(), 0);
    }
    core.shutdown().await;
    assert!(tx.is_closed());
}

#[tokio::test]
async fn ingress_queue_and_flow_table_are_bounded() {
    use super::{INGRESS_PACKET_LIMIT, TCP_MAX_FLOWS, TUN_MTU};
    let (egress, _receiver) = tokio::sync::mpsc::channel(16);
    let mut core = NetstackCore::new(TcpOutbound::Direct, egress);
    let mut packet = vec![0u8; 40];
    packet[0] = 0x45;
    packet[2..4].copy_from_slice(&40u16.to_be_bytes());
    packet[9] = 6;
    packet[12..16].copy_from_slice(&CLIENT_ADDR.octets());
    packet[16..20].copy_from_slice(&Ipv4Addr::LOCALHOST.octets());
    packet[22..24].copy_from_slice(&443u16.to_be_bytes());
    packet[32] = 0x50;
    packet[33] = 2;
    core.ingest(vec![0; TUN_MTU + 1]).await;
    core.ingest(vec![0; 20]).await;
    assert!(core.device.ingress.is_empty());
    for i in 0..(INGRESS_PACKET_LIMIT * 3) {
        packet[20..22].copy_from_slice(&(10000 + i as u16).to_be_bytes());
        core.ingest(packet.clone()).await;
    }
    assert_eq!(core.device.ingress.len(), INGRESS_PACKET_LIMIT);
    assert_eq!(core.tcp_flow_count(), TCP_MAX_FLOWS);
    core.shutdown().await;
}

#[tokio::test]
async fn idle_udp_flows_expire_and_receive_work_is_bounded() {
    use super::{FlowKey, UdpFlow, UDP_IDLE_TIMEOUT_MS, UDP_RECEIVE_BUDGET};
    let (egress, mut receiver) = tokio::sync::mpsc::channel(128);
    let mut core = NetstackCore::new(TcpOutbound::Direct, egress);
    let peer = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let relay = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let relay_addr = relay.local_addr().unwrap();
    let key = FlowKey {
        src: IpAddr::V4(CLIENT_ADDR),
        src_port: 40123,
        dst: peer.local_addr().unwrap().ip(),
        dst_port: peer.local_addr().unwrap().port(),
    };
    core.udp_flows.insert(
        key,
        UdpFlow {
            socket: relay,
            last_active_ms: -UDP_IDLE_TIMEOUT_MS - 1,
        },
    );
    core.pump_udp().await;
    assert_eq!(
        core.udp_flows[&key].last_active_ms,
        -UDP_IDLE_TIMEOUT_MS - 1
    );
    core.cleanup(0);
    assert!(core.udp_flows.is_empty());
    // Recreate a flow and queue more than one poll budget on loopback.
    let relay = tokio::net::UdpSocket::bind(relay_addr).await.unwrap();
    for _ in 0..(UDP_RECEIVE_BUDGET + 5) {
        peer.send_to(b"fixture", relay_addr).await.unwrap();
    }
    tokio::time::timeout(std::time::Duration::from_secs(1), relay.readable())
        .await
        .unwrap()
        .unwrap();
    core.udp_flows.insert(
        key,
        UdpFlow {
            socket: relay,
            last_active_ms: -1,
        },
    );
    core.pump_udp().await;
    let first = std::iter::from_fn(|| receiver.try_recv().ok()).count();
    assert!(first > 0 && first <= UDP_RECEIVE_BUDGET);
    assert!(core.udp_flows[&key].last_active_ms >= 0);
    core.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn large_transfer_survives_backpressure_and_half_close() {
    use super::PENDING_CHUNK_LIMIT;
    const SIZE: usize = 256 * 1024;
    let payload: Vec<u8> = (0..SIZE).map(|i| (i % 251) as u8).collect();
    let expected = payload.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut received = Vec::new();
        (&mut stream)
            .take((SIZE + 1) as u64)
            .read_to_end(&mut received)
            .await
            .unwrap();
        assert_eq!(received, expected);
        stream.write_all(&received).await.unwrap();
        stream.shutdown().await.unwrap();
    });
    let (egress, receiver) = tokio::sync::mpsc::channel(4096);
    let mut harness = Harness::new(NetstackCore::new(TcpOutbound::Direct, egress), receiver);
    let handle = harness.client_sockets.add(app_client_socket());
    let remote = (
        IpAddress::Ipv4(Ipv4Address::from_octets([127, 0, 0, 1])),
        port,
    );
    let local = (
        IpAddress::Ipv4(Ipv4Address::from_octets(CLIENT_ADDR.octets())),
        40200u16,
    );
    harness
        .client_sockets
        .get_mut::<TcpSocket>(handle)
        .connect(harness.client_iface.context(), remote, local)
        .unwrap();
    harness
        .drive_until(
            |h| h.client_sockets.get::<TcpSocket>(handle).state() == TcpState::Established,
            400,
            "large-transfer handshake",
        )
        .await;
    let mut sent = 0;
    let mut closed_at = None;
    let mut received = Vec::new();
    tokio::time::timeout(std::time::Duration::from_secs(20), async {
        for round in 0..3000 {
            let socket = harness.client_sockets.get_mut::<TcpSocket>(handle);
            if sent < SIZE && socket.can_send() {
                sent += socket.send_slice(&payload[sent..]).unwrap();
            }
            if sent == SIZE && closed_at.is_none() {
                socket.close();
                closed_at = Some(round);
            }
            // Deliberately leave the receive buffer full across many polls.
            if closed_at.is_some_and(|at| round > at + 100) {
                received.extend(drain_client_socket(&mut harness, handle));
            }
            harness.drive().await;
            harness.app_ingress.clear();
            for flow in harness.core.tcp_flows.values() {
                assert!(flow.pending_to_socket.len() <= PENDING_CHUNK_LIMIT);
                assert!(flow.pending_to_upstream.len() <= PENDING_CHUNK_LIMIT);
            }
            if received.len() >= SIZE && harness.core.tcp_flow_count() == 0 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(1)).await;
        }
        assert_eq!(sent, SIZE);
        assert!(
            received == payload,
            "large transfer lost or changed bytes: {}",
            received.len()
        );
        assert_eq!(harness.core.tcp_flow_count(), 0);
        harness.core.shutdown().await;
    })
    .await
    .expect("large transfer exceeded deadline");
    tokio::time::timeout(std::time::Duration::from_secs(1), server)
        .await
        .unwrap()
        .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn endurance_repeated_session_shutdown_reclaims_all_pumps() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    struct Counter(Arc<AtomicUsize>);
    impl Drop for Counter {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    const CYCLES: usize = 128;
    const PUMPS: usize = 8;
    let dropped = Arc::new(AtomicUsize::new(0));
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        for cycle in 0..CYCLES {
            let (egress, _receiver) = tokio::sync::mpsc::channel(16);
            let mut core = NetstackCore::new(TcpOutbound::Direct, egress);
            for _ in 0..PUMPS {
                let counter = Counter(dropped.clone());
                let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
                core.pumps.spawn(async move {
                    let _owned = counter;
                    let _ = ready_tx.send(());
                    std::future::pending::<()>().await;
                });
                ready_rx.await.unwrap();
            }
            core.shutdown().await;
            assert!(core.pumps.is_empty());
            assert_eq!(dropped.load(Ordering::SeqCst), (cycle + 1) * PUMPS);
        }
    })
    .await
    .expect("endurance shutdown matrix exceeded deadline");
}
