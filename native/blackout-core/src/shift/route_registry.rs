//! Bounded native route-owner registry. Handles are positive monotonic
//! opaque values, never raw pointers; removing an authority permanently
//! revokes every acquired permit. No network I/O while a registry is locked.
use super::host::{HostError, RouteAuthority, RoutePermit};
use std::{net::SocketAddr, num::NonZeroU64, sync::Arc, time::Duration};

const MAX_ROUTES: usize = 8;

struct Entry<B> {
    handle: i64,
    authority: RouteAuthority,
    permit: RoutePermit,
    binder: Arc<B>,
}

pub(crate) struct RouteRegistry<B> {
    next: i64,
    entries: Vec<Entry<B>>,
}

impl<B> RouteRegistry<B> {
    pub(crate) fn new() -> Self {
        Self {
            next: 1,
            entries: Vec::with_capacity(MAX_ROUTES),
        }
    }

    pub(crate) fn register(
        &mut self,
        generation: NonZeroU64,
        endpoint: SocketAddr,
        lifetime: Duration,
        binder: B,
    ) -> Result<i64, HostError> {
        self.entries.retain(|entry| entry.permit.is_current());
        if self.entries.len() == MAX_ROUTES
            || self
                .entries
                .iter()
                .any(|entry| entry.permit.route_id() == generation)
        {
            return Err(HostError::Policy);
        }
        let handle = self.next;
        self.next = handle.checked_add(1).ok_or(HostError::Policy)?;
        let (authority, permit) = RouteAuthority::issue(generation, endpoint, lifetime)?;
        self.entries.push(Entry {
            handle,
            authority,
            permit,
            binder: Arc::new(binder),
        });
        Ok(handle)
    }

    pub(crate) fn acquire(&self, handle: i64) -> Option<(RoutePermit, Arc<B>)> {
        let entry = self
            .entries
            .iter()
            .find(|entry| entry.handle == handle && entry.permit.is_current())?;
        Some((entry.permit.clone(), entry.binder.clone()))
    }

    pub(crate) fn revoke(&mut self, handle: i64) -> bool {
        let Some(index) = self.entries.iter().position(|entry| entry.handle == handle) else {
            return false;
        };
        let mut entry = self.entries.swap_remove(index);
        entry.authority.revoke();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn register(registry: &mut RouteRegistry<u32>, generation: u64) -> Result<i64, HostError> {
        registry.register(
            NonZeroU64::new(generation).unwrap(),
            "127.0.0.1:443".parse().unwrap(),
            Duration::from_secs(5),
            7,
        )
    }

    #[test]
    fn handles_are_unique_revocation_invalidates_every_acquired_permit() {
        let mut registry = RouteRegistry::new();
        let first = register(&mut registry, 1).unwrap();
        let (a, binder) = registry.acquire(first).unwrap();
        let (b, _) = registry.acquire(first).unwrap();
        assert_eq!(*binder, 7);
        assert_eq!(a.route_id().get(), 1);
        assert!(register(&mut registry, 1).is_err());
        assert!(registry.revoke(first));
        assert!(!a.is_current());
        assert!(!b.is_current());
        assert!(registry.acquire(first).is_none());
        assert!(!registry.revoke(first));
        let second = register(&mut registry, 1).unwrap();
        assert_ne!(second, first);
        assert!(registry.acquire(first).is_none());
        assert!(registry.acquire(second).unwrap().0.is_current());
        assert!(!a.is_current());
    }

    #[test]
    fn bounded_admission_and_foreign_handles_do_not_disturb_live_routes() {
        let mut registry = RouteRegistry::new();
        let mut handles = Vec::new();
        for generation in 1..=MAX_ROUTES as u64 {
            handles.push(register(&mut registry, generation).unwrap());
        }
        assert!(register(&mut registry, 30).is_err());
        assert!(registry.acquire(-1).is_none());
        assert!(!registry.revoke(999));
        for handle in &handles {
            assert!(registry.acquire(*handle).unwrap().0.is_current());
        }
        assert!(registry.revoke(handles[0]));
        assert!(register(&mut registry, 30).is_ok());
        assert!(registry.acquire(handles[0]).is_none());
    }

    #[tokio::test]
    async fn expired_registry_entries_cannot_be_acquired_and_release_capacity() {
        let mut registry = RouteRegistry::new();
        let expired = registry
            .register(
                NonZeroU64::new(9).unwrap(),
                "127.0.0.1:443".parse().unwrap(),
                Duration::from_millis(100),
                7,
            )
            .unwrap();
        let permit = registry.acquire(expired).unwrap().0;
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(!permit.is_current());
        assert!(registry.acquire(expired).is_none());
        let next = register(&mut registry, 9).unwrap();
        assert_ne!(expired, next);
        assert!(!registry.revoke(expired));
        assert!(registry.acquire(next).is_some());
    }

    #[test]
    fn exhausted_handle_counter_never_wraps() {
        let mut registry = RouteRegistry::new();
        registry.next = i64::MAX;
        assert!(register(&mut registry, 1).is_err());
        assert!(register(&mut registry, 2).is_err());
        assert!(registry.entries.is_empty());
    }
}
