package com.blackoutkit.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BaneNetworkBindingPolicyTest {
    private val wifi =
        BaneNetworkFacts(
            internet = true,
            notVpn = true,
            notRestricted = true,
            vpnTransport = false,
            physicalTransports = setOf(BanePhysicalTransport.WIFI),
            unmetered = true,
        )

    @Test
    fun exactUnmeteredPhysicalWifiAdmittedButUnknownAndVpnRejected() {
        val policy = BaneNetworkBindingPolicy(BanePhysicalTransport.WIFI)
        assertTrue(policy.admits(wifi))
        assertFalse(policy.admits(null))
        assertFalse(policy.admits(wifi.copy(internet = false)))
        assertFalse(policy.admits(wifi.copy(notVpn = false)))
        assertFalse(policy.admits(wifi.copy(notRestricted = false)))
        assertFalse(policy.admits(wifi.copy(vpnTransport = true)))
        assertFalse(policy.admits(wifi.copy(physicalTransports = emptySet())))
    }

    @Test
    fun unexpectedAndAmbiguousPhysicalTransportRejected() {
        val policy = BaneNetworkBindingPolicy(BanePhysicalTransport.WIFI, allowCellular = true, allowMetered = true)
        assertFalse(policy.admits(wifi.copy(physicalTransports = setOf(BanePhysicalTransport.ETHERNET))))
        assertFalse(
            policy.admits(
                wifi.copy(physicalTransports = setOf(BanePhysicalTransport.WIFI, BanePhysicalTransport.CELLULAR)),
            ),
        )
    }

    @Test
    fun cellularAlwaysRequiresBothConsentFlagsEvenIfReportedUnmetered() {
        val cellular = wifi.copy(physicalTransports = setOf(BanePhysicalTransport.CELLULAR))
        for (unmetered in listOf(true, false)) {
            val facts = cellular.copy(unmetered = unmetered)
            assertFalse(BaneNetworkBindingPolicy(BanePhysicalTransport.CELLULAR).admits(facts))
            assertFalse(BaneNetworkBindingPolicy(BanePhysicalTransport.CELLULAR, allowCellular = true).admits(facts))
            assertFalse(BaneNetworkBindingPolicy(BanePhysicalTransport.CELLULAR, allowMetered = true).admits(facts))
            assertTrue(
                BaneNetworkBindingPolicy(BanePhysicalTransport.CELLULAR, allowCellular = true, allowMetered = true)
                    .admits(facts),
            )
        }
    }

    @Test
    fun meteredWifiAndEthernetRequireMeteredPermission() {
        val meteredWifi = wifi.copy(unmetered = false)
        assertFalse(BaneNetworkBindingPolicy(BanePhysicalTransport.WIFI).admits(meteredWifi))
        assertTrue(BaneNetworkBindingPolicy(BanePhysicalTransport.WIFI, allowMetered = true).admits(meteredWifi))
        val ethernet = wifi.copy(physicalTransports = setOf(BanePhysicalTransport.ETHERNET))
        assertTrue(BaneNetworkBindingPolicy(BanePhysicalTransport.ETHERNET).admits(ethernet))
        assertFalse(BaneNetworkBindingPolicy(BanePhysicalTransport.ETHERNET).admits(ethernet.copy(unmetered = false)))
    }
}
