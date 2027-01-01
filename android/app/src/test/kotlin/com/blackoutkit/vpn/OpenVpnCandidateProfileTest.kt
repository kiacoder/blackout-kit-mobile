package com.blackoutkit.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenVpnCandidateProfileTest {
    private val profile =
        "client\ndev tun\nproto udp\nremote fixture.test 1194\nremote-cert-tls server\n" +
            "verify-x509-name fixture name\n" +
            "<ca>\nfixture\n</ca>\n<cert>\nfixture\n</cert>\n<key>\nfixture\n</key>\n"

    @Test
    fun allowsGeneratedStaticKeyCommentsWithoutCountingThemAsKeyMaterial() {
        for (block in listOf("tls-auth", "tls-crypt", "tls-crypt-v2")) {
            assertTrue(OpenVpnCandidateProfile.admits(profile + "<$block>\n# OpenVPN static key\nfixture\n</$block>"))
            assertFalse(OpenVpnCandidateProfile.admits(profile + "<$block>\n# comment only\n</$block>"))
        }
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("<ca>\nfixture", "<ca>\n# comment\nfixture")))
    }

    @Test
    fun admitsSelfContainedCertificateProfile() {
        assertTrue(OpenVpnCandidateProfile.admits(profile))
        assertTrue(OpenVpnCandidateProfile.admits(profile.replace("\n", "\r\n")))
    }

    @Test
    fun rejectsUnsafeOrUnsupportedDirectives() {
        for (extra in listOf(
            "up /tmp/fixture",
            "ca /tmp/fixture",
            "auth-user-pass credentials.txt",
            "plugin foo",
            "dev tap",
            "remote-cert-tls client",
            "verify-x509-name other name",
            "verify-x509-name fixture name-prefix",
            "remote fixture.test \\",
            "<connection>",
            "setenv foo bar",
            "<ca>\nother\n</ca>",
            "remote \"fixture.test\" 1194",
        )) {
            assertFalse(OpenVpnCandidateProfile.admits(profile + extra))
        }
    }

    @Test
    fun admitsInteractiveWithOrWithoutClientCertificate() {
        assertTrue(OpenVpnCandidateProfile.admits(profile + "auth-user-pass"))
        val passwordOnly = profile.substringBefore("<cert>") + "auth-user-pass"
        assertTrue(OpenVpnCandidateProfile.admits(passwordOnly))
        assertFalse(OpenVpnCandidateProfile.admits(passwordOnly + "\nauth-user-pass"))
        assertFalse(OpenVpnCandidateProfile.admits(passwordOnly + "\n<cert>\nfixture\n</cert>"))
    }

    @Test
    fun validatesEveryRemoteAndDefaultPort() {
        assertTrue(
            OpenVpnCandidateProfile.admits(
                profile + "remote 2001:db8::1 443 tcp-client\nremote backup.example 65535 udp\nrport 1194\n",
            ),
        )
        for (extra in listOf(
            "remote backup.example 0",
            "remote backup.example 65536",
            "remote backup.example 0x443",
            "remote backup.example +443",
            "remote backup.example nope",
            "remote /tmp/fixture 443",
            "remote backup.example 999999999999",
            "port 0",
            "rport 65536",
            "port 443 extra",
        )) {
            assertFalse(extra, OpenVpnCandidateProfile.admits(profile + extra))
        }
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("\n", "\r")))
    }

    @Test
    fun boundUpstreamRequiresAllRemotesToBeCanonicalIpv4Literals() {
        val literal = profile.replace("fixture.test", "192.0.2.10")
        assertTrue(OpenVpnCandidateProfile.admits(literal, boundUpstream = true))
        assertTrue(
            OpenVpnCandidateProfile.admits(literal + "remote 198.51.100.20 443 tcp-client\n", boundUpstream = true),
        )
        assertTrue(OpenVpnCandidateProfile.admits(profile))
        assertFalse(OpenVpnCandidateProfile.admits(profile, boundUpstream = true))
        for (remote in listOf(
            "backup.example",
            "2001:db8::1",
            "127.1",
            "0x7f000001",
            "192.000.2.10",
            "192.0.2.256",
            "0.0.0.0",
            "255.255.255.255",
        )) {
            assertFalse(OpenVpnCandidateProfile.admits(literal + "remote $remote 443\n", boundUpstream = true))
        }
    }

    @Test
    fun boundUpstreamDoesNotRelaxCertificateIdentityOrPermitFloatingEndpoint() {
        val literal = profile.replace("fixture.test", "192.0.2.10")
        assertFalse(
            OpenVpnCandidateProfile.admits(
                literal.replace("verify-x509-name fixture name\n", ""),
                boundUpstream = true,
            ),
        )
        assertFalse(OpenVpnCandidateProfile.admits(literal + "float\n", boundUpstream = true))
        assertTrue(OpenVpnCandidateProfile.admits(literal + "float\n"))
    }

    @Test
    fun rejectsMissingVerificationAndMalformedBlocks() {
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("remote-cert-tls server\n", "")))
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("verify-x509-name fixture name\n", "")))
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("fixture name", "fixture name-prefix")))
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("</key>", "")))
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("<key>\nfixture", "<key>")))
        assertFalse(OpenVpnCandidateProfile.admits(profile.replace("remote fixture.test 1194\n", "")))
    }
}
