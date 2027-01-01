package com.blackoutkit.vpn

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.ParcelFileDescriptor

internal enum class BanePhysicalTransport(
    val capability: Int,
) {
    WIFI(NetworkCapabilities.TRANSPORT_WIFI),
    CELLULAR(NetworkCapabilities.TRANSPORT_CELLULAR),
    ETHERNET(NetworkCapabilities.TRANSPORT_ETHERNET),
}

/** Snapshot of platform capability facts, never a traffic verification. */
internal data class BaneNetworkFacts(
    val internet: Boolean,
    val notVpn: Boolean,
    val notRestricted: Boolean,
    val vpnTransport: Boolean,
    val physicalTransports: Set<BanePhysicalTransport>,
    val unmetered: Boolean,
)

/** User/host-approved network kind and cost policy, not inferred from SSID/IP. */
internal data class BaneNetworkBindingPolicy(
    val transport: BanePhysicalTransport,
    val allowCellular: Boolean = false,
    val allowMetered: Boolean = false,
) {
    fun admits(facts: BaneNetworkFacts?): Boolean {
        if (facts == null) return false
        val physical = facts.internet && facts.notVpn && facts.notRestricted && !facts.vpnTransport
        val matchingTransport = facts.physicalTransports.size == 1 && transport in facts.physicalTransports
        val cellular = transport == BanePhysicalTransport.CELLULAR
        val metered = cellular || !facts.unmetered
        // Do not require OS VALIDATED: it is neither a tunnel proof nor an
        // appropriate universal reachability gate on restricted networks.
        return physical && matchingTransport && (!cellular || allowCellular) && (!metered || allowMetered)
    }
}

internal object BaneAndroidSocketBinding {
    /**
     * Host-only candidate boundary. [network] is fixed for this gate. The
     * caller's [current] must check the actual session ticket, explicit trust,
     * consent, expiry and byte/thermal budget every time. No production
     * caller constructs this gate until the full DNS/socket path is qualified.
     */
    fun forNetwork(
        service: VpnService,
        manager: ConnectivityManager,
        network: Network,
        policy: BaneNetworkBindingPolicy,
        current: () -> Boolean,
    ): BaneSocketBindingGate =
        BaneSocketBindingGate(
            current = current,
            eligible = { isEligible(manager, network, policy) },
            duplicate = { fd -> AndroidBorrowedSocket(service, network, ParcelFileDescriptor.fromFd(fd)) },
        )

    fun isEligible(
        manager: ConnectivityManager,
        network: Network,
        policy: BaneNetworkBindingPolicy,
    ): Boolean =
        try {
            policy.admits(manager.getNetworkCapabilities(network)?.toBaneFacts())
        } catch (_: SecurityException) {
            false
        }

    fun admits(
        policy: BaneNetworkBindingPolicy,
        capabilities: NetworkCapabilities,
    ): Boolean = policy.admits(capabilities.toBaneFacts())

    private fun NetworkCapabilities.toBaneFacts(): BaneNetworkFacts =
        BaneNetworkFacts(
            internet = hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
            notVpn = hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN),
            notRestricted = hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED),
            vpnTransport = hasTransport(NetworkCapabilities.TRANSPORT_VPN),
            physicalTransports = BanePhysicalTransport.entries.filter { hasTransport(it.capability) }.toSet(),
            unmetered = hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
        )

    private class AndroidBorrowedSocket(
        private val service: VpnService,
        private val network: Network,
        private val duplicate: ParcelFileDescriptor,
    ) : BaneBorrowedSocket {
        override fun protect(): Boolean = service.protect(duplicate.fd)

        override fun bind(): Boolean {
            // API 23+: must be unconnected. Binding applies to the socket,
            // including the original descriptor that references it.
            network.bindSocket(duplicate.fileDescriptor)
            return true
        }

        override fun close() = duplicate.close()
    }
}
