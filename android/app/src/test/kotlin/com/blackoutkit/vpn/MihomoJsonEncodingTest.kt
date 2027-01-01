package com.blackoutkit.vpn

import org.junit.Assert.assertEquals
import org.junit.Test

class MihomoJsonEncodingTest {
    @Test
    fun cidrAndUrlSlashEscapesAreNormalized() {
        assertEquals(
            """{"cidr":"fdfe:dcba:9876::1/126","url":"https://example.test/a"}""",
            MihomoJsonEncoding.forNative("""{"cidr":"fdfe:dcba:9876::1\/126","url":"https:\/\/example.test\/a"}"""),
        )
    }

    @Test
    fun preservesBackslashesAndOtherEscapes() {
        assertEquals(
            """{"a":"\\/","b":"\\/","c":"\n\t\"\u1234"}""",
            MihomoJsonEncoding.forNative("""{"a":"\\/","b":"\\\/","c":"\n\t\"\u1234"}"""),
        )
    }

    @Test
    fun quotedEscapePairsDoNotChangeStringBoundaries() {
        assertEquals(
            """{"a":"\"/","b":"https://example.test"}""",
            MihomoJsonEncoding.forNative("""{"a":"\"\/","b":"https:\/\/example.test"}"""),
        )
    }

    @Test
    fun doesNotRepairInvalidEscapesOutsideStrings() {
        val invalid = """{"a":\/}"""
        assertEquals(invalid, MihomoJsonEncoding.forNative(invalid))
    }

    @Test
    fun alreadyCompatibleJsonRemainsIdentical() {
        val input = """{"a":"https://example.test/a","b":"x\\y"}"""
        assertEquals(input, MihomoJsonEncoding.forNative(input))
    }
}
