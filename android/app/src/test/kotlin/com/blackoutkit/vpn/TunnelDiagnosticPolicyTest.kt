package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.StringReader

class TunnelDiagnosticPolicyTest {
    @Test
    fun acceptsOnlyExactDiagnosticEndpoints() {
        assertEquals("api.ipify.org", TunnelDiagnosticPolicy.target("https://api.ipify.org")?.host)
        assertEquals("ipwho.is", TunnelDiagnosticPolicy.target("https://ipwho.is")?.host)
        for (url in listOf(
            "http://ipwho.is",
            "https://ipwho.is.evil.invalid",
            "https://ipwho.is@evil.invalid",
            "https://evil.invalid",
            "https://ipwho.is:8443",
            "https://ipwho.is?extra=1",
            "https://127.0.0.1",
            "",
        )) {
            assertNull(url, TunnelDiagnosticPolicy.target(url))
        }
    }

    @Test
    fun diagnosticAdmissionIsBoundedAndReusable() {
        assertTrue(TunnelDiagnosticPolicy.tryAcquire())
        try {
            assertTrue(TunnelDiagnosticPolicy.tryAcquire())
            try {
                assertFalse(TunnelDiagnosticPolicy.tryAcquire())
            } finally {
                TunnelDiagnosticPolicy.release()
            }
            assertTrue(TunnelDiagnosticPolicy.tryAcquire())
            TunnelDiagnosticPolicy.release()
        } finally {
            TunnelDiagnosticPolicy.release()
        }
    }

    @Test
    fun rejectsStaleStoppedNativeAndDnsOnlySessions() {
        val policy = TunnelDiagnosticPolicy
        assertTrue(policy.sessionMatches(10, 10, true, false, "xray"))
        assertFalse(policy.sessionMatches(10, 11, true, false, "xray"))
        assertFalse(policy.sessionMatches(0, 0, true, false, "xray"))
        assertFalse(policy.sessionMatches(10, 10, false, false, "xray"))
        assertFalse(policy.sessionMatches(10, 10, true, true, "openvpn"))
        assertFalse(policy.sessionMatches(10, 10, true, false, "dns"))
        assertFalse(policy.sessionMatches(10, 10, true, false, null))
    }

    @Test
    fun rejectsOversizedResponsesInsteadOfTruncating() {
        assertEquals("fixture", TunnelDiagnosticPolicy.readBody(StringReader("fixture")))
        val limit = "x".repeat(32 * 1024)
        assertEquals(limit, TunnelDiagnosticPolicy.readBody(StringReader(limit)))
        assertNull(TunnelDiagnosticPolicy.readBody(StringReader(limit + "x")))
    }
}
