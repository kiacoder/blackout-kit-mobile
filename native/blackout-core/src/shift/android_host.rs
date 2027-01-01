//! Android-only, opt-in Shift host socket binder. The JNI callback is a
//! trusted service-owned BANE gate. Native owns the original unconnected
//! descriptor throughout the call; Kotlin duplicates and closes only its dup.
//! Registration/revocation only; nothing starts a tunnel or network session.
use super::{
    host::{RoutePermit, SocketBinder},
    route_registry::RouteRegistry,
};
use jni::{
    objects::{GlobalRef, JByteArray, JObject, JValue},
    sys::{jboolean, jint, jlong, JNI_FALSE, JNI_TRUE},
    JNIEnv, JavaVM,
};
use std::{
    io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    num::NonZeroU64,
    os::fd::AsRawFd,
    sync::{Arc, Mutex, OnceLock},
    time::Duration,
};
use tokio::net::TcpSocket;

const CALLBACK: &str = "protectAndBind";
const SIGNATURE: &str = "(IJ[BI)Z";

pub struct AndroidSocketBinder {
    vm: JavaVM,
    callback: GlobalRef,
    generation: NonZeroU64,
    endpoint: SocketAddr,
}

fn refused() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "Android BANE socket binding refused",
    )
}

fn clear_pending(env: &mut JNIEnv<'_>) -> bool {
    match env.exception_check() {
        Ok(false) => true,
        Ok(true) => {
            let _ = env.exception_clear();
            false
        }
        Err(_) => false,
    }
}

impl SocketBinder for AndroidSocketBinder {
    fn protect_and_bind(
        &self,
        socket: &TcpSocket,
        route_id: NonZeroU64,
        endpoint: SocketAddr,
    ) -> io::Result<()> {
        if route_id != self.generation || endpoint != self.endpoint {
            return Err(refused());
        }
        let fd = socket.as_raw_fd();
        if fd < 0 {
            return Err(refused());
        }
        let mut env = self.vm.attach_current_thread().map_err(|_| refused())?;
        if !clear_pending(&mut env) {
            return Err(refused());
        }
        let bind: jni::errors::Result<bool> = env.with_local_frame(8, |env| {
            let bytes = match endpoint.ip() {
                IpAddr::V4(ip) => env.byte_array_from_slice(&ip.octets())?,
                IpAddr::V6(ip) => env.byte_array_from_slice(&ip.octets())?,
            };
            let address = JObject::from(bytes);
            env.call_method(
                self.callback.as_obj(),
                CALLBACK,
                SIGNATURE,
                &[
                    JValue::Int(fd),
                    JValue::Long(route_id.get() as jlong),
                    JValue::Object(&address),
                    JValue::Int(i32::from(endpoint.port())),
                ],
            )?
            .z()
        });
        // A Java exception can never imply platform protection success.
        if !clear_pending(&mut env) || !matches!(bind, Ok(true)) {
            return Err(refused());
        }
        Ok(())
    }
}

static ROUTES: OnceLock<Mutex<RouteRegistry<AndroidSocketBinder>>> = OnceLock::new();

fn registry() -> &'static Mutex<RouteRegistry<AndroidSocketBinder>> {
    ROUTES.get_or_init(|| Mutex::new(RouteRegistry::new()))
}

/// Future native host obtains a revocable permit and its exact binder.
/// No JNI path acquires or dials yet. Registry lock is never held over
/// callback, network I/O or owner execution.
pub struct AndroidRouteLease {
    pub permit: RoutePermit,
    pub binder: Arc<AndroidSocketBinder>,
}

pub fn acquire_route(handle: i64) -> Option<AndroidRouteLease> {
    let (permit, binder) = registry().lock().ok()?.acquire(handle)?;
    Some(AndroidRouteLease { permit, binder })
}

fn register(
    env: &mut JNIEnv<'_>,
    callback: JObject<'_>,
    generation: jlong,
    address: JByteArray<'_>,
    port: jint,
    expires_ms: jlong,
) -> Option<i64> {
    if generation <= 0
        || !(1..=65535).contains(&port)
        || !(1..=300_000).contains(&expires_ms)
        || callback.is_null()
        || address.is_null()
    {
        return None;
    }
    let size = env.get_array_length(&address).ok()?;
    if size != 4 && size != 16 {
        return None;
    }
    let bytes = env.convert_byte_array(&address).ok()?;
    let ip = if size == 4 {
        IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(bytes).ok()?))
    } else {
        IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(bytes).ok()?))
    };
    let endpoint = SocketAddr::new(ip, port as u16);
    let generation = NonZeroU64::new(generation as u64)?;
    // Validate ABI before registering the callback. Never hold a registry
    // lock in JVM operations; callback cannot be invoked from register.
    let class = env.get_object_class(&callback).ok()?;
    env.get_method_id(class, CALLBACK, SIGNATURE).ok()?;
    let binder = AndroidSocketBinder {
        vm: env.get_java_vm().ok()?,
        callback: env.new_global_ref(callback).ok()?,
        generation,
        endpoint,
    };
    registry()
        .lock()
        .ok()?
        .register(
            generation,
            endpoint,
            Duration::from_millis(expires_ms as u64),
            binder,
        )
        .ok()
}

/// Returns a positive opaque route handle, zero on refusal. Inputs come
/// from the trusted service-owned callback, never wire data or Flutter UI.
#[no_mangle]
pub extern "system" fn Java_com_blackoutkit_vpn_ShiftRouteNative_registerRoute(
    mut env: JNIEnv<'_>,
    _object: JObject<'_>,
    callback: JObject<'_>,
    generation: jlong,
    address: JByteArray<'_>,
    port: jint,
    expires_ms: jlong,
) -> jlong {
    let result = register(&mut env, callback, generation, address, port, expires_ms);
    if !clear_pending(&mut env) {
        if let Some(handle) = result {
            if let Ok(mut registry) = registry().lock() {
                registry.revoke(handle);
            }
        }
        return 0;
    }
    result.unwrap_or(0)
}

/// Revocation removes the single owner and closes its watch sender; active
/// native scopes acquired earlier wake and cancel. Old handles never revive.
#[no_mangle]
pub extern "system" fn Java_com_blackoutkit_vpn_ShiftRouteNative_revokeRoute(
    _env: JNIEnv<'_>,
    _object: JObject<'_>,
    handle: jlong,
) -> jboolean {
    if handle > 0
        && registry().lock().is_ok_and(|mut registry| {
            // Missing/expired handle already has no live owner.
            registry.revoke(handle);
            true
        })
    {
        JNI_TRUE
    } else {
        JNI_FALSE
    }
}

/// Isolated instrumentation-only probe. Creates an actual unconnected
/// Android TCP socket, calls the registered binder, checks the original is
/// still open, then drops it. NO connect, DNS, traffic or TUN. A simulated
/// callback success is not proof of VpnService protection.
#[cfg(feature = "shift-private-probe")]
#[no_mangle]
pub extern "system" fn Java_com_blackoutkit_vpn_ShiftRouteNative_probeBinding(
    _env: JNIEnv<'_>,
    _object: JObject<'_>,
    handle: jlong,
) -> jint {
    let Some(route) = acquire_route(handle) else {
        return -1;
    };
    let endpoint = route.permit.endpoint();
    let socket = if endpoint.is_ipv4() {
        TcpSocket::new_v4()
    } else {
        TcpSocket::new_v6()
    };
    let Ok(socket) = socket else {
        return -3;
    };
    if !route.permit.is_current() {
        return -1;
    }
    let bound = route
        .binder
        .protect_and_bind(&socket, route.permit.route_id(), endpoint);
    if !route.permit.is_current() {
        return -1;
    }
    if bound.is_err() {
        return -2;
    }
    // The callback must never close the original Rust socket.
    if socket.local_addr().is_err() {
        return -3;
    }
    0
}
