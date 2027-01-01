package com.blackoutkit.vpn

import java.io.Closeable
import java.util.concurrent.atomic.AtomicBoolean

internal interface ShiftOwnedRoute : Closeable {
    fun nativeHandle(): Long?
}

/**
 * One service-session route slot. Open and close execute on the serialized
 * VPN session worker. A platform loss callback can invalidate the exact
 * lease immediately, then queue cleanup on that same worker.
 * No connection, discovery, network request, or default-route fallback.
 */
internal class ShiftServiceRouteOwner<N : Any, C : Any> : Closeable {
    private class Lease<N : Any, C : Any>(
        val network: N,
        val current: () -> Boolean,
        val eventEligible: (C) -> Boolean,
        val enqueue: (() -> Unit) -> Unit,
    ) {
        val invalid = AtomicBoolean(false)
        var route: ShiftOwnedRoute? = null

        fun admitted(): Boolean = !invalid.get() && current()
    }

    @Volatile
    private var active: Lease<N, C>? = null

    /** The caller must be on the service session's serialized owner worker. */
    fun open(
        network: N,
        current: () -> Boolean,
        eventEligible: (C) -> Boolean,
        enqueue: (() -> Unit) -> Unit,
        create: (current: () -> Boolean) -> ShiftOwnedRoute?,
    ): Long? {
        if (active != null || !current()) return null
        val lease = Lease(network, current, eventEligible, enqueue)
        active = lease
        var admitted = false
        return try {
            lease.route = create(lease::admitted)
            val handle = lease.route?.nativeHandle()
            admitted = handle != null && handle > 0 && lease.admitted()
            handle.takeIf { admitted }
        } finally {
            if (!admitted) closeLease(lease)
        }
    }

    /** Called by the passive platform callback, never closes on its thread. */
    fun networkLost(network: N) {
        val lease = active ?: return
        if (lease.network == network) invalidate(lease)
    }

    /** Recheck the same selected network when its capabilities change. */
    fun networkChanged(
        network: N,
        capabilities: C,
    ) {
        val lease = active ?: return
        if (lease.network == network && !lease.eventEligible(capabilities)) invalidate(lease)
    }

    private fun invalidate(lease: Lease<N, C>) {
        if (lease.invalid.compareAndSet(false, true)) {
            lease.enqueue { closeLease(lease) }
        }
    }

    private fun closeLease(lease: Lease<N, C>) {
        // A queued old-network callback must not close a replacement.
        if (active !== lease) return
        lease.invalid.set(true)
        // Retain the closed-to-admission slot if native cleanup fails. A
        // subsequent teardown retries rather than opening a second route.
        lease.route?.close()
        active = null
    }

    /** Called on the serialized worker before releasing the TUN. */
    override fun close() {
        active?.let(::closeLease)
    }
}
