//! Host-owned pre-connect socket admission and revocable TCP execution.
//! This does not implement Android VpnService.protect or Network.bindSocket;
//! a trusted platform adapter must perform both on the exact borrowed socket.
//! No default route fallback, DNS lookup, protocol configuration or app entry.
use std::{future::Future, io, net::SocketAddr, num::NonZeroU64, time::Duration};
use tokio::{
    net::{TcpSocket, TcpStream},
    sync::watch,
    time::{timeout_at, Instant},
};

const MAX_LEASE: Duration = Duration::from_secs(300);
const MAX_CONNECT_WAIT: Duration = Duration::from_secs(10);

#[derive(Debug, thiserror::Error)]
pub enum HostError {
    #[error("invalid host route policy")]
    Policy,
    #[error("host route expired or revoked")]
    Revoked,
    #[error("pre-connect protection and route binding refused")]
    Protection,
    #[error("protected connection timed out")]
    ConnectTimeout,
    #[error("protected socket I/O failed")]
    Io(#[from] io::Error),
}

/// Trusted platform operation: protect AND bind the exact original,
/// unconnected socket to the selected physical network. Return success only
/// after both operations complete with current owner/route authorization.
/// Must not take ownership, connect, or retain a duplicate after returning.
/// A no-op implementation does not prove platform socket protection.
pub trait SocketBinder: Send + Sync {
    fn protect_and_bind(
        &self,
        socket: &TcpSocket,
        route_id: NonZeroU64,
        endpoint: SocketAddr,
    ) -> io::Result<()>;
}

/// Authority belongs to the platform's selected network/service owner.
/// Dropping or revoking it permanently closes the permit; no renewal or
/// retargeting of an existing permit. Create a fresh authority on handover.
pub struct RouteAuthority {
    revoke: Option<watch::Sender<()>>,
}

#[derive(Clone)]
pub struct RoutePermit {
    route_id: NonZeroU64,
    endpoint: SocketAddr,
    expires: Instant,
    revoked: watch::Receiver<()>,
}

impl RouteAuthority {
    /// Host provides a unique local route generation ID and an already
    /// enrolled, numeric relay endpoint. The 5-minute private guard ceiling
    /// limits proof lifetime; it is not a shipping reconnect recommendation.
    pub fn issue(
        route_id: NonZeroU64,
        endpoint: SocketAddr,
        lifetime: Duration,
    ) -> Result<(Self, RoutePermit), HostError> {
        let ip = endpoint.ip();
        if endpoint.port() == 0
            || ip.is_unspecified()
            || ip.is_multicast()
            || matches!(ip, std::net::IpAddr::V4(v4) if v4.is_broadcast())
            || lifetime.is_zero()
            || lifetime > MAX_LEASE
        {
            return Err(HostError::Policy);
        }
        let expires = Instant::now()
            .checked_add(lifetime)
            .ok_or(HostError::Policy)?;
        let (revoke, revoked) = watch::channel(());
        Ok((
            Self {
                revoke: Some(revoke),
            },
            RoutePermit {
                route_id,
                endpoint,
                expires,
                revoked,
            },
        ))
    }

    pub fn revoke(&mut self) {
        self.revoke.take();
    }
}

impl RoutePermit {
    pub fn is_current(&self) -> bool {
        self.revoked.has_changed().is_ok() && Instant::now() < self.expires
    }

    pub fn endpoint(&self) -> SocketAddr {
        self.endpoint
    }

    pub fn route_id(&self) -> NonZeroU64 {
        self.route_id
    }

    fn check(&self) -> Result<(), HostError> {
        if self.is_current() {
            Ok(())
        } else {
            Err(HostError::Revoked)
        }
    }

    /// No polling loop. The authority's closed channel wakes all owners and
    /// cannot be reopened; expiry is a monotonic timer. A platform must
    /// revoke immediately when its physical-network eligibility changes.
    async fn invalidated(&self) {
        let mut revoked = self.revoked.clone();
        tokio::select! {
            _ = revoked.changed() => {},
            _ = tokio::time::sleep_until(self.expires) => {},
        }
    }

    /// Connect only to the enrolled literal address using the admitted
    /// socket, then execute one trusted connection owner under the SAME
    /// route permit. A revoke/expiry drops the pending connect or session
    /// future. The owner must retain all I/O within that future (no detached
    /// tasks, returned sockets or external ownership transfers).
    /// This API is not wired into application OutboundConfig or JNI.
    pub async fn run_tcp<T, F, Fut>(
        &self,
        binder: &dyn SocketBinder,
        connect_wait: Duration,
        owner: F,
    ) -> Result<T, HostError>
    where
        F: FnOnce(TcpStream) -> Fut,
        Fut: Future<Output = Result<T, HostError>>,
    {
        self.check()?;
        if connect_wait.is_zero() || connect_wait > MAX_CONNECT_WAIT {
            return Err(HostError::Policy);
        }
        let socket = if self.endpoint.is_ipv4() {
            TcpSocket::new_v4()?
        } else {
            TcpSocket::new_v6()?
        };
        self.check()?;
        binder
            .protect_and_bind(&socket, self.route_id, self.endpoint)
            .map_err(|_| HostError::Protection)?;
        self.check()?;
        let connect_deadline = Instant::now()
            .checked_add(connect_wait)
            .ok_or(HostError::Policy)?
            .min(self.expires);
        let connect = async {
            let stream = timeout_at(connect_deadline, socket.connect(self.endpoint))
                .await
                .map_err(|_| HostError::ConnectTimeout)??;
            self.check()?;
            // Never consult DNS or reconnect an unprotected socket. The
            // kernel peer must match the exact host-enrolled endpoint.
            if stream.peer_addr()? != self.endpoint {
                return Err(HostError::Protection);
            }
            stream.set_nodelay(true)?;
            Ok::<_, HostError>(stream)
        };
        let stream = tokio::select! {
            biased;
            _ = self.invalidated() => return Err(HostError::Revoked),
            result = connect => result?,
        };
        self.check()?;
        let result = tokio::select! {
            biased;
            _ = self.invalidated() => return Err(HostError::Revoked),
            result = owner(stream) => result?,
        };
        self.check()?;
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        net::{IpAddr, Ipv4Addr},
        sync::{
            atomic::{AtomicUsize, Ordering},
            Mutex,
        },
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
        sync::oneshot,
        time::timeout,
    };

    const WAIT: Duration = Duration::from_secs(2);

    /// Test binder performs actual pre-connect local address bind and records
    /// the exact socket address. It is not Android platform protection.
    struct Binder {
        calls: AtomicUsize,
        local: Mutex<Option<SocketAddr>>,
        deny: bool,
    }

    impl Binder {
        fn new(deny: bool) -> Self {
            Self {
                calls: AtomicUsize::new(0),
                local: Mutex::new(None),
                deny,
            }
        }
    }

    impl SocketBinder for Binder {
        fn protect_and_bind(
            &self,
            socket: &TcpSocket,
            id: NonZeroU64,
            endpoint: SocketAddr,
        ) -> io::Result<()> {
            self.calls.fetch_add(1, Ordering::SeqCst);
            assert_eq!(id.get(), 17);
            assert!(endpoint.ip().is_loopback());
            if self.deny {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "test refusal",
                ));
            }
            let addr = if endpoint.is_ipv4() {
                "127.0.0.1:0"
            } else {
                "[::1]:0"
            };
            socket.bind(addr.parse().unwrap())?;
            *self.local.lock().unwrap() = Some(socket.local_addr()?);
            Ok(())
        }
    }

    fn authority(endpoint: SocketAddr, lifetime: Duration) -> (RouteAuthority, RoutePermit) {
        RouteAuthority::issue(NonZeroU64::new(17).unwrap(), endpoint, lifetime).unwrap()
    }

    #[tokio::test]
    async fn actual_tcp_connect_uses_the_exact_admitted_bound_socket() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = listener.local_addr().unwrap();
        let (_authority, permit) = authority(endpoint, WAIT);
        let binder = Binder::new(false);
        let owner = permit.run_tcp(&binder, WAIT, |mut stream| async move {
            stream.write_all(b"shift").await?;
            let mut answer = [0; 5];
            stream.read_exact(&mut answer).await?;
            Ok(answer)
        });
        let server = async {
            let (mut peer, source) = listener.accept().await.unwrap();
            assert_eq!(Some(source), *binder.local.lock().unwrap());
            let mut answer = [0; 5];
            peer.read_exact(&mut answer).await.unwrap();
            peer.write_all(&answer).await.unwrap();
        };
        let (receipt, _) = timeout(WAIT, async { tokio::join!(owner, server) })
            .await
            .unwrap();
        assert_eq!(receipt.unwrap(), *b"shift");
        assert_eq!(binder.calls.load(Ordering::SeqCst), 1);
        assert_eq!(permit.endpoint(), endpoint);
        assert_eq!(permit.route_id().get(), 17);
    }

    #[tokio::test]
    async fn denied_revoked_and_invalid_policy_never_dial() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = listener.local_addr().unwrap();
        let (mut authority, permit) = authority(endpoint, WAIT);
        let deny = Binder::new(true);
        assert!(matches!(
            permit
                .run_tcp(
                    &deny,
                    WAIT,
                    |_| -> std::future::Ready<Result<(), HostError>> {
                        panic!("refused owner called")
                    }
                )
                .await,
            Err(HostError::Protection)
        ));
        assert_eq!(deny.calls.load(Ordering::SeqCst), 1);
        let bound = Binder::new(false);
        assert!(matches!(
            permit
                .run_tcp(&bound, Duration::ZERO, |_| async { Ok(()) })
                .await,
            Err(HostError::Policy)
        ));
        authority.revoke();
        authority.revoke();
        assert!(matches!(
            permit.run_tcp(&bound, WAIT, |_| async { Ok(()) }).await,
            Err(HostError::Revoked)
        ));
        assert_eq!(bound.calls.load(Ordering::SeqCst), 0);
        assert!(timeout(Duration::from_millis(50), listener.accept())
            .await
            .is_err());
        for addr in [
            "0.0.0.0:443",
            "224.0.0.1:443",
            "255.255.255.255:443",
            "127.0.0.1:0",
            "[::]:443",
            "[ff02::1]:443",
        ] {
            assert!(RouteAuthority::issue(
                NonZeroU64::new(17).unwrap(),
                addr.parse().unwrap(),
                WAIT
            )
            .is_err());
        }
        assert!(
            RouteAuthority::issue(NonZeroU64::new(17).unwrap(), endpoint, Duration::ZERO).is_err()
        );
        assert!(RouteAuthority::issue(
            NonZeroU64::new(17).unwrap(),
            endpoint,
            MAX_LEASE + Duration::from_secs(1)
        )
        .is_err());
    }

    #[tokio::test]
    async fn revocation_inside_binding_prevents_connect() {
        struct RevokingBinder(Mutex<Option<RouteAuthority>>);
        impl SocketBinder for RevokingBinder {
            fn protect_and_bind(
                &self,
                socket: &TcpSocket,
                _: NonZeroU64,
                _: SocketAddr,
            ) -> io::Result<()> {
                socket.bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0))?;
                self.0.lock().unwrap().take();
                Ok(())
            }
        }
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (authority, permit) = authority(listener.local_addr().unwrap(), WAIT);
        let binder = RevokingBinder(Mutex::new(Some(authority)));
        assert!(matches!(
            permit.run_tcp(&binder, WAIT, |_| async { Ok(()) }).await,
            Err(HostError::Revoked)
        ));
        assert!(timeout(Duration::from_millis(50), listener.accept())
            .await
            .is_err());
    }

    #[tokio::test]
    async fn active_owner_is_cancelled_and_tcp_closes_on_revocation() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (mut authority, permit) = authority(listener.local_addr().unwrap(), WAIT);
        let binder = Binder::new(false);
        let (started, entered) = oneshot::channel();
        let runner = permit.run_tcp(&binder, WAIT, |mut stream| async move {
            stream.write_all(&[1]).await?;
            started.send(()).unwrap();
            let mut byte = [0];
            // The target does not reply; the owner future must be dropped.
            stream.read_exact(&mut byte).await?;
            Ok(byte)
        });
        let peer = async {
            let (mut peer, _) = listener.accept().await.unwrap();
            let mut byte = [0];
            peer.read_exact(&mut byte).await.unwrap();
            assert_eq!(byte, [1]);
            entered.await.unwrap();
            authority.revoke();
            assert_eq!(peer.read(&mut byte).await.unwrap(), 0);
        };
        let (result, _) = timeout(WAIT, async { tokio::join!(runner, peer) })
            .await
            .unwrap();
        assert!(matches!(result, Err(HostError::Revoked)));
        assert!(!permit.is_current());
    }

    #[tokio::test]
    async fn active_owner_is_cancelled_on_deadline_without_polling() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let (_authority, permit) =
            authority(listener.local_addr().unwrap(), Duration::from_millis(500));
        let binder = Binder::new(false);
        let runner = permit.run_tcp(&binder, WAIT, |mut stream| async move {
            stream.write_all(&[7]).await?;
            let mut byte = [0];
            stream.read_exact(&mut byte).await?;
            Ok(byte)
        });
        let peer = async {
            let (mut peer, _) = listener.accept().await.unwrap();
            let mut byte = [0];
            peer.read_exact(&mut byte).await.unwrap();
            assert_eq!(byte, [7]);
            assert_eq!(peer.read(&mut byte).await.unwrap(), 0);
        };
        let (result, _) = timeout(WAIT, async { tokio::join!(runner, peer) })
            .await
            .unwrap();
        assert!(matches!(result, Err(HostError::Revoked)));
        assert!(!permit.is_current());
    }

    #[tokio::test]
    async fn expired_or_dropped_authority_cannot_be_reused() {
        let endpoint = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 443);
        let (authority, permit) = authority(endpoint, Duration::from_millis(10));
        let binder = Binder::new(false);
        permit.invalidated().await;
        assert!(!permit.is_current());
        assert!(matches!(
            permit.run_tcp(&binder, WAIT, |_| async { Ok(()) }).await,
            Err(HostError::Revoked)
        ));
        assert_eq!(binder.calls.load(Ordering::SeqCst), 0);
        drop(authority);
        let (authority, permit) =
            RouteAuthority::issue(NonZeroU64::new(17).unwrap(), endpoint, WAIT).unwrap();
        let clone = permit.clone();
        drop(authority);
        assert!(!clone.is_current());
        assert!(matches!(
            clone.run_tcp(&binder, WAIT, |_| async { Ok(()) }).await,
            Err(HostError::Revoked)
        ));
    }
}
