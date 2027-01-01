//! Native Engine Session Runner & Outbound Dispatcher
//! Manages active tunnel loop, TUN read/write routines, and protocol outbound switching.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::sync::oneshot;

use crate::config::EngineConfig;
use crate::netstack::TunDevice;
use crate::EngineStats;

pub struct EngineSession {
    pub tun_device: TunDevice,
    pub config: EngineConfig,
    pub stats: Arc<EngineStats>,
    pub is_running: Arc<AtomicBool>,
}

impl EngineSession {
    pub fn new(
        tun_device: TunDevice,
        config: EngineConfig,
        stats: Arc<EngineStats>,
        is_running: Arc<AtomicBool>,
    ) -> Self {
        Self {
            tun_device,
            config,
            stats,
            is_running,
        }
    }

    /// Spawns the async tunnel loop.
    pub async fn run(self, shutdown_rx: oneshot::Receiver<()>) {
        tracing::info!("Engine session loop starting");

        // Build the outbound dispatcher from the config. Flows are routed
        // through it; unsupported protocols are refused (RST), never leaked.
        let outbound = crate::outbound::build_outbound(&self.config.outbound);

        // Spawn the TUN netstack. The core owns the egress channel; its
        // writer task injects every response packet back into the TUN fd.
        let tun_device = Arc::new(self.tun_device);

        // The driver handles the shutdown signal itself so it can cancel
        // and join its children before the owning session returns.
        crate::netstack::run_tun_netstack(
            tun_device,
            self.stats,
            self.is_running.clone(),
            outbound,
            shutdown_rx,
        )
        .await;

        self.is_running.store(false, Ordering::SeqCst);
        tracing::info!("Engine session loop shut down cleanly");
    }
}
