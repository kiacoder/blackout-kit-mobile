use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, Once};
use tokio::runtime::Runtime;

use crate::config::EngineConfig;
use crate::engine::EngineSession;
use crate::{BlackoutEngine, EngineStats};

pub const BLACKOUT_OK: i32 = 0;
pub const BLACKOUT_ERR_INVALID_PARAM: i32 = -1;
pub const BLACKOUT_ERR_ALREADY_RUNNING: i32 = -2;
pub const BLACKOUT_ERR_NOT_RUNNING: i32 = -3;
pub const BLACKOUT_ERR_CONFIG_PARSE: i32 = -4;
pub const BLACKOUT_ERR_NETSTACK: i32 = -5;
pub const BLACKOUT_ERR_DIAL: i32 = -6;
pub const BLACKOUT_ERR_INTERNAL: i32 = -99;

#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
pub struct BlackoutStats {
    pub tx_bytes: u64,
    pub rx_bytes: u64,
    pub tx_packets: u64,
    pub rx_packets: u64,
    pub active_connections: u32,
}

static INIT_ONCE: Once = Once::new();
static RUNTIME: Mutex<Option<Runtime>> = Mutex::new(None);
static ENGINE: Mutex<Option<Arc<BlackoutEngine>>> = Mutex::new(None);
static LAST_ERROR: Mutex<String> = Mutex::new(String::new());

fn set_last_error(err: &str) {
    if let Ok(mut lock) = LAST_ERROR.lock() {
        *lock = err.to_string();
    }
}

#[no_mangle]
pub extern "C" fn blackout_init(log_level: i32) -> i32 {
    INIT_ONCE.call_once(|| {
        let filter = match log_level {
            0 => "error",
            1 => "warn",
            2 => "info",
            3 => "debug",
            _ => "trace",
        };
        let _ = tracing_subscriber::fmt().with_env_filter(filter).try_init();
    });

    let mut rt_lock = match RUNTIME.lock() {
        Ok(guard) => guard,
        Err(_) => return BLACKOUT_ERR_INTERNAL,
    };

    if rt_lock.is_none() {
        match tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("blackout-core-worker")
            .build()
        {
            Ok(rt) => *rt_lock = Some(rt),
            Err(e) => {
                set_last_error(&format!("Failed to build Tokio runtime: {e}"));
                return BLACKOUT_ERR_INTERNAL;
            }
        }
    }

    BLACKOUT_OK
}

/// Starts a session with a borrowed TUN descriptor and a C JSON string.
/// # Safety
/// A non-null config_json must point to a readable, NUL-terminated string
/// that remains valid for this call. The caller owns the TUN descriptor
/// and must observe the session's lifetime contract.
#[no_mangle]
pub unsafe extern "C" fn blackout_start(tun_fd: i32, config_json: *const c_char) -> i32 {
    if tun_fd < 0 || config_json.is_null() {
        set_last_error("Invalid file descriptor or config pointer");
        return BLACKOUT_ERR_INVALID_PARAM;
    }

    let config_str = unsafe {
        match CStr::from_ptr(config_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                set_last_error("Config string is not valid UTF-8");
                return BLACKOUT_ERR_CONFIG_PARSE;
            }
        }
    };

    let parsed_config: EngineConfig = match serde_json::from_str(config_str) {
        Ok(c) => c,
        Err(_) => {
            set_last_error("Failed to parse JSON config");
            return BLACKOUT_ERR_CONFIG_PARSE;
        }
    };

    let mut engine_lock = match ENGINE.lock() {
        Ok(guard) => guard,
        Err(_) => return BLACKOUT_ERR_INTERNAL,
    };

    if let Some(ref engine) = *engine_lock {
        let worker_pending = match engine.worker.lock() {
            Ok(worker) => worker.as_ref().is_some_and(|task| !task.is_finished()),
            Err(_) => return BLACKOUT_ERR_INTERNAL,
        };
        if engine.is_running() || worker_pending {
            set_last_error("Engine is active or shutdown is still pending");
            return BLACKOUT_ERR_ALREADY_RUNNING;
        }
    }

    let runtime = match RUNTIME.lock() {
        Ok(guard) => match guard.as_ref() {
            Some(runtime) => runtime.handle().clone(),
            None => {
                set_last_error("Native runtime is not initialized; call blackout_init first");
                return BLACKOUT_ERR_INTERNAL;
            }
        },
        Err(_) => {
            set_last_error("Native runtime lock is poisoned");
            return BLACKOUT_ERR_INTERNAL;
        }
    };

    let tun_device = {
        let _entered = runtime.enter();
        match crate::netstack::TunDevice::new(tun_fd) {
            Ok(device) => device,
            Err(_) => {
                set_last_error("Cannot acquire nonblocking TUN descriptor");
                return BLACKOUT_ERR_NETSTACK;
            }
        }
    };
    let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel();
    let engine = Arc::new(BlackoutEngine {
        is_running: Arc::new(std::sync::atomic::AtomicBool::new(true)),
        stats: Arc::new(EngineStats::default()),
        shutdown_tx: Arc::new(Mutex::new(Some(shutdown_tx))),
        worker: Mutex::new(None),
    });

    let session = EngineSession::new(
        tun_device,
        parsed_config,
        engine.stats.clone(),
        engine.is_running.clone(),
    );

    // Spawn on the runtime handle so this succeeds only after runtime init.
    let worker = runtime.spawn(async move {
        session.run(shutdown_rx).await;
    });
    // The engine has not yet been published: this mutex cannot be poisoned.
    *engine.worker.lock().expect("new worker slot") = Some(worker);
    *engine_lock = Some(engine);
    tracing::info!(tun_fd, "Blackout native core started successfully");
    BLACKOUT_OK
}

#[no_mangle]
pub extern "C" fn blackout_stop() -> i32 {
    let mut engine_lock = match ENGINE.lock() {
        Ok(guard) => guard,
        Err(_) => return BLACKOUT_ERR_INTERNAL,
    };

    if let Some(engine) = engine_lock.as_ref() {
        // JNI callers are ordinary threads, not necessarily Tokio workers.
        // Sending a oneshot is synchronous; no ambient runtime is required.
        let mut guard = match engine.shutdown_tx.lock() {
            Ok(guard) => guard,
            Err(_) => return BLACKOUT_ERR_INTERNAL,
        };
        engine.is_running.store(false, Ordering::SeqCst);
        if let Some(tx) = guard.take() {
            let _ = tx.send(());
        }
        drop(guard);
        // Keep ownership until the session future has actually dropped its
        // TUN resources. A timed-out stop is not permission to start again.
        let worker = match engine.worker.lock() {
            Ok(worker) => worker,
            Err(_) => return BLACKOUT_ERR_INTERNAL,
        };
        if let Some(task) = worker.as_ref() {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while !task.is_finished() {
                if std::time::Instant::now() >= deadline {
                    set_last_error("Engine shutdown still pending");
                    return BLACKOUT_ERR_INTERNAL;
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        }
        tracing::info!("Blackout native core session stopped");
    }
    engine_lock.take();

    BLACKOUT_OK
}

#[no_mangle]
pub extern "C" fn blackout_is_running() -> bool {
    if let Ok(guard) = ENGINE.lock() {
        if let Some(ref engine) = *guard {
            return engine.is_running();
        }
    }
    false
}

/// Copies the current statistics (or zeroes when stopped).
/// # Safety
/// A non-null stats_out must be aligned and writable for one BlackoutStats,
/// with exclusive access for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn blackout_get_stats(stats_out: *mut BlackoutStats) -> i32 {
    if stats_out.is_null() {
        return BLACKOUT_ERR_INVALID_PARAM;
    }

    if let Ok(guard) = ENGINE.lock() {
        if let Some(ref engine) = *guard {
            let s = engine.stats();
            unsafe {
                *stats_out = BlackoutStats {
                    tx_bytes: s.tx_bytes.load(Ordering::Relaxed),
                    rx_bytes: s.rx_bytes.load(Ordering::Relaxed),
                    tx_packets: s.tx_packets.load(Ordering::Relaxed),
                    rx_packets: s.rx_packets.load(Ordering::Relaxed),
                    active_connections: 0,
                };
            }
            return BLACKOUT_OK;
        }
    }

    unsafe {
        *stats_out = BlackoutStats::default();
    }
    BLACKOUT_OK
}

/// Copies a bounded NUL-terminated diagnostic message.
/// # Safety
/// A non-null buffer with positive max_len must be writable for max_len
/// bytes and must not alias any storage used by this function.
#[no_mangle]
pub unsafe extern "C" fn blackout_get_last_error(buffer: *mut c_char, max_len: i32) -> i32 {
    if buffer.is_null() || max_len <= 0 {
        return 0;
    }

    let err_str = match LAST_ERROR.lock() {
        Ok(guard) => guard.clone(),
        Err(_) => "Lock poisoned".to_string(),
    };

    let c_str = match CString::new(err_str) {
        Ok(s) => s,
        Err(_) => return 0,
    };

    let bytes = c_str.as_bytes_with_nul();
    let to_copy = std::cmp::min(bytes.len(), max_len as usize);

    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr() as *const c_char, buffer, to_copy);
        if to_copy > 0 {
            *buffer.add(to_copy - 1) = 0;
        }
    }

    to_copy as i32
}

#[no_mangle]
pub extern "C" fn blackout_version() -> *const c_char {
    static VERSION: &[u8] = b"BlackoutCore-Rust-0.1.0\0";
    VERSION.as_ptr() as *const c_char
}

#[cfg(test)]
mod tests {
    use super::*;
    static TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn stop_from_plain_thread_signals_once() {
        let _guard = TEST_LOCK.lock().unwrap();
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        let engine = Arc::new(BlackoutEngine::new());
        engine.is_running.store(true, Ordering::SeqCst);
        *engine.shutdown_tx.lock().unwrap() = Some(tx);
        *ENGINE.lock().unwrap() = Some(engine.clone());
        assert!(tokio::runtime::Handle::try_current().is_err());
        assert_eq!(blackout_stop(), BLACKOUT_OK);
        assert_eq!(rx.try_recv(), Ok(()));
        assert!(!engine.is_running());
        assert!(!blackout_is_running());
        assert_eq!(blackout_stop(), BLACKOUT_OK);
    }

    #[test]
    fn stop_waits_for_session_future_to_release_resources() {
        let _guard = TEST_LOCK.lock().unwrap();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let (tx, rx) = tokio::sync::oneshot::channel();
        let engine = Arc::new(BlackoutEngine::new());
        engine.is_running.store(true, Ordering::SeqCst);
        *engine.shutdown_tx.lock().unwrap() = Some(tx);
        let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = done.clone();
        let task = runtime.spawn(async move {
            let _ = rx.await;
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
            flag.store(true, Ordering::SeqCst);
        });
        *engine.worker.lock().unwrap() = Some(task);
        *ENGINE.lock().unwrap() = Some(engine);
        assert_eq!(blackout_stop(), BLACKOUT_OK);
        assert!(done.load(Ordering::SeqCst));
        assert!(ENGINE.lock().unwrap().is_none());
    }

    #[test]
    fn unfinished_worker_blocks_replacement_even_when_running_flag_is_false() {
        let _guard = TEST_LOCK.lock().unwrap();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        let engine = Arc::new(BlackoutEngine::new());
        *engine.shutdown_tx.lock().unwrap() = Some(tx);
        *engine.worker.lock().unwrap() = Some(runtime.spawn(async move {
            let _ = rx.await;
        }));
        *ENGINE.lock().unwrap() = Some(engine);
        let config = CString::new(r#"{"outbound":{"protocol":"vless","server":"fixture.invalid","server_port":443,"uuid":"11111111-1111-1111-1111-111111111111","security":"none"}}"#).unwrap();
        // Nonnegative dummy descriptor is never touched: the pending worker
        // must cause admission to refuse before descriptor acquisition.
        assert_eq!(
            unsafe { blackout_start(42, config.as_ptr()) },
            BLACKOUT_ERR_ALREADY_RUNNING
        );
        assert_eq!(blackout_stop(), BLACKOUT_OK);
        assert!(ENGINE.lock().unwrap().is_none());
    }

    #[test]
    fn timed_out_stop_retains_session_until_worker_exits() {
        let _guard = TEST_LOCK.lock().unwrap();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .unwrap();
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();
        let engine = Arc::new(BlackoutEngine::new());
        engine.is_running.store(true, Ordering::SeqCst);
        *engine.shutdown_tx.lock().unwrap() = Some(shutdown_tx);
        *engine.worker.lock().unwrap() = Some(runtime.spawn(async move {
            let _ = shutdown_rx.await;
            let _ = release_rx.await;
        }));
        *ENGINE.lock().unwrap() = Some(engine.clone());
        assert_eq!(blackout_stop(), BLACKOUT_ERR_INTERNAL);
        assert!(Arc::ptr_eq(
            ENGINE.lock().unwrap().as_ref().unwrap(),
            &engine
        ));
        assert!(!blackout_is_running());
        release_tx.send(()).unwrap();
        assert_eq!(blackout_stop(), BLACKOUT_OK);
        assert!(ENGINE.lock().unwrap().is_none());
    }

    #[test]
    fn ffi_rejects_null_pointers_without_dereferencing() {
        let _guard = TEST_LOCK.lock().unwrap();
        // SAFETY: null is explicitly supported as a rejected input.
        unsafe {
            assert_eq!(
                blackout_start(-1, std::ptr::null()),
                BLACKOUT_ERR_INVALID_PARAM
            );
            assert_eq!(
                blackout_get_stats(std::ptr::null_mut()),
                BLACKOUT_ERR_INVALID_PARAM
            );
            assert_eq!(blackout_get_last_error(std::ptr::null_mut(), 32), 0);
        }
    }

    #[test]
    fn ffi_error_copy_is_bounded_and_terminated() {
        let _guard = TEST_LOCK.lock().unwrap();
        set_last_error("example diagnostic");
        let mut buffer = [b'X'; 8];
        // SAFETY: the first four bytes are exclusively writable.
        let copied = unsafe { blackout_get_last_error(buffer.as_mut_ptr().cast(), 4) };
        assert_eq!(copied, 4);
        assert_eq!(buffer[3], 0);
        assert_eq!(&buffer[4..], &[b'X'; 4]);
    }
}
