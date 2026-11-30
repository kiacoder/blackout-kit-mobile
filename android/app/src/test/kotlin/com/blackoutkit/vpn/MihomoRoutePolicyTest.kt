package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class MihomoRoutePolicyTest {
    @Test
    fun protectedSocketModeAllowsOwnUidButRejectsExclusion() {
        MihomoRoutePolicy.checkApps("self", listOf("self", "fixture"), emptyList(), true)
        assertThrows(IllegalArgumentException::class.java) {
            MihomoRoutePolicy.checkApps("self", emptyList(), listOf("self"), true)
        }
    }

    @Test
    fun strictResolverValidation() {
        assertEquals(1, MihomoRoutePolicy.dns(listOf("192.0.2.53", "192.0.2.53")).size)
        for (bad in listOf("example.test", "::1", "2001:db8::1", "127.0.0.1", "169.254.1.1", "224.0.0.1", "0.0.0.0")) {
            assertThrows(IllegalArgumentException::class.java) {
                MihomoRoutePolicy.dns(listOf("192.0.2.53", bad))
            }
        }
        assertThrows(IllegalArgumentException::class.java) { MihomoRoutePolicy.dns(emptyList()) }
    }

    @Test
    fun directIpv6AllowsNumericResolversOnly() {
        assertEquals(2, MihomoRoutePolicy.dns(listOf("192.0.2.53", "2001:db8::53"), true).size)
        for (bad in listOf("::", "::1", "fe80::1", "ff02::1", "example.test")) {
            assertThrows(IllegalArgumentException::class.java) {
                MihomoRoutePolicy.dns(listOf(bad), true)
            }
        }
    }

    @Test
    fun refusesMappedAndAmbiguousResolverSpellings() {
        for (bad in listOf("::ffff:c000:235", "001.2.3.4", "0.1.2.3", "240.0.0.1", "255.255.255.255")) {
            for (direct in listOf(false, true)) {
                assertThrows(IllegalArgumentException::class.java) {
                    MihomoRoutePolicy.dns(listOf(bad), direct)
                }
            }
        }
        assertEquals(2, MihomoRoutePolicy.dns(listOf("10.0.0.53", "192.168.1.1")).size)
    }

    @Test
    fun rejectsMixedListsAndRecursiveEngineUid() {
        MihomoRoutePolicy.checkApps("self", listOf("fixture"), emptyList())
        MihomoRoutePolicy.checkApps("self", emptyList(), listOf("fixture"))
        assertThrows(IllegalArgumentException::class.java) {
            MihomoRoutePolicy.checkApps("self", listOf("self"), emptyList())
        }
        assertThrows(IllegalArgumentException::class.java) {
            MihomoRoutePolicy.checkApps("self", listOf("a"), listOf("b"))
        }
    }
}
