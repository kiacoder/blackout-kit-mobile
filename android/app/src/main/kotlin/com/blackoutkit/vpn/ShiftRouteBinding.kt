package com.blackoutkit.vpn

import android.net.ConnectivityManager
import android.net.Network
import android.net.VpnService
import androidx.annotation.Keep
import java.io.Closeable
import java.util.concurrent.atomic.AtomicBoolean

/** Private ABI, linked only by the explicit native shift-private-h2 feature.
 * No library loading, connect or device traffic is performed by registration.
 */
@Keep
internal object ShiftRouteNative {
    external fun registerRoute(
        callback: ShiftRouteBinding,
        generation: Long,
        address: ByteArray,
        port: Int,
        expiresMs: Long,
    ): Long

    external fun revokeRoute(handle: Long): Boolean

    // Only the additional shift-private-probe test feature exports this.
    external fun probeBinding(handle: Long): Int
}

internal interface ShiftRouteNativeApi {
    fun register(
        callback: ShiftRouteBinding,
        generation: Long,
        address: ByteArray,
        port: Int,
        expiresMs: Long,
    ): Long

    fun revoke(handle: Long): Boolean
}

private object ShiftRouteJniApi : ShiftRouteNativeApi {
    override fun register(
        callback: ShiftRouteBinding,
        generation: Long,
        address: ByteArray,
        port: Int,
        expiresMs: Long,
    ): Long = ShiftRouteNative.registerRoute(callback, generation, address, port, expiresMs)

    override fun revoke(handle: Long): Boolean = ShiftRouteNative.revokeRoute(handle)
}

/** Immutable host-approved endpoint and generation. */
internal class ShiftRouteSpec(
    val generation: Long,
    address: ByteArray,
    val port: Int,
    val expiresMs: Long,
) {
    private val endpoint = address.copyOf()

    fun addressCopy(): ByteArray = endpoint.copyOf()

    fun isValid(): Boolean =
        generation > 0 &&
            (endpoint.size == IPV4_LENGTH || endpoint.size == IPV6_LENGTH) &&
            port in 1..MAX_PORT &&
            expiresMs in 1L..MAX_LIFETIME_MS

    private companion object {
        const val IPV4_LENGTH = 4
        const val IPV6_LENGTH = 16
        const val MAX_PORT = 65535
        const val MAX_LIFETIME_MS = 300_000L
    }
}

/** Host-approved physical network and session eligibility, owned by service. */
internal class ShiftPhysicalNetwork(
    private val service: VpnService,
    private val manager: ConnectivityManager,
    private val network: Network,
    private val policy: BaneNetworkBindingPolicy,
    private val current: () -> Boolean,
) {
    fun bindingGate(): BaneSocketBindingGate =
        BaneAndroidSocketBinding.forNetwork(service, manager, network, policy, current)
}

/**
 * Service-owned private route callback; exact generation, enrolled literal
 * endpoint and one BANE physical-network binding gate. No app/Flutter entry.
 * Native retains the original unconnected descriptor for this entire call.
 * The BANE gate duplicates/protects/binds and closes only its duplicate.
 */
@Keep
internal class ShiftRouteBinding private constructor(
    private val generation: Long,
    address: ByteArray,
    private val port: Int,
    private val gate: BaneSocketBindingGate,
    private val native: ShiftRouteNativeApi,
) : Closeable {
    private val endpoint = address.copyOf()
    private val closed = AtomicBoolean(false)

    @Volatile
    private var handle = 0L

    /** Stable JNI method signature (IJ[BI)Z; no pointer ownership transfer. */
    @Keep
    fun protectAndBind(
        fd: Int,
        routeGeneration: Long,
        address: ByteArray,
        remotePort: Int,
    ): Boolean =
        !closed.get() &&
            fd >= 0 &&
            routeGeneration == generation &&
            remotePort == port &&
            endpoint.contentEquals(address) &&
            gate.protectAndBind(fd) &&
            !closed.get()

    /** Handle is an opaque registry identity, not a native address. */
    fun nativeHandle(): Long? = handle.takeIf { it > 0 && !closed.get() }

    /** Host must close on network loss, permission withdrawal, expiry, or
     * service teardown; fail closed before asking native to revoke scopes.
     */
    override fun close() {
        closed.set(true)
        try {
            revokeNative()
        } finally {
            // Never hold this binding's monitor while waiting for the gate:
            // an in-flight gate callback may itself be closing the route.
            gate.close()
        }
    }

    @Synchronized
    private fun revokeNative() {
        val previous = handle
        if (previous > 0) {
            // Retain an unconfirmed handle for cleanup retry, but never
            // expose it through nativeHandle or admit another callback.
            check(native.revoke(previous)) { "Shift route revocation unconfirmed" }
            handle = 0L
        }
    }

    private fun register(expiresMs: Long): Boolean {
        if (closed.get()) return false
        val registered =
            try {
                native.register(this, generation, endpoint.copyOf(), port, expiresMs)
            } catch (_: UnsatisfiedLinkError) {
                // Default builds intentionally have no Shift JNI symbols.
                0L
            }
        return if (registered > 0) {
            // Close may have run during native registration. Publish for cleanup
            // but never admit a handle after the callback has been invalidated.
            synchronized(this) { handle = registered }
            val admitted = !closed.get()
            if (!admitted) close()
            admitted
        } else {
            false
        }
    }

    companion object {
        /** The host must already have authorized user consent, selected
         * physical network, endpoint, expiry, metered/thermal limits.
         * No production service caller activates this private seam yet.
         */
        fun forNetwork(
            physical: ShiftPhysicalNetwork,
            spec: ShiftRouteSpec,
        ): ShiftRouteBinding? {
            if (!BlackoutCoreEngine.isLoaded) return null
            return forGate(physical.bindingGate(), spec, ShiftRouteJniApi)
        }

        internal fun forGate(
            gate: BaneSocketBindingGate,
            spec: ShiftRouteSpec,
            native: ShiftRouteNativeApi,
        ): ShiftRouteBinding? {
            if (!spec.isValid()) {
                gate.close()
                return null
            }
            val binding = ShiftRouteBinding(spec.generation, spec.addressCopy(), spec.port, gate, native)
            var admitted = false
            return try {
                admitted = binding.register(spec.expiresMs)
                binding.takeIf { admitted }
            } finally {
                if (!admitted) binding.close()
            }
        }
    }
}
