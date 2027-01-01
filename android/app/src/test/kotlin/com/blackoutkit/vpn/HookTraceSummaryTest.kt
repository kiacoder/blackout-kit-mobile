package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HookTraceSummaryTest {
    @Test
    fun acceptsOnlyFixedBoundedCounters() {
        assertEquals(
            "events=6 capped=false entered=1 control=1 dial_failed=0 unix_connected=1 " +
                "transport_failed=0 write_failed=0 sent=1 ack_failed=0 acknowledged=1 control_failed=0",
            HookTraceSummary.parse("IECUSA".toByteArray()),
        )
        assertTrue(HookTraceSummary.parse("I".toByteArray())!!.contains("entered=0"))
        assertTrue(HookTraceSummary.parse(("I" + "E".repeat(255)).toByteArray())!!.contains("capped=true"))
        for (invalid in listOf("", "E", "II", "IEsecret", "I" + "E".repeat(256))) {
            assertNull(HookTraceSummary.parse(invalid.toByteArray()))
        }
    }
}
