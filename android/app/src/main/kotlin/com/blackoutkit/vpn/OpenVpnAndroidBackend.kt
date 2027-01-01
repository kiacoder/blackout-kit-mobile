package com.blackoutkit.vpn

import android.net.VpnService

/** Keeps native handles and secret bytes inside the candidate service lifetime. */
internal class OpenVpnAndroidBackend(
    private val handle: Long,
    private val payload: OpenVpnStartPayload,
    service: VpnService,
    current: () -> Boolean,
    policy: OpenVpnAppPolicy,
    private val upstreamBinding: BaneSocketBindingGate? = null,
) : OpenVpnSession.Backend {
    private var report: (Boolean) -> Unit = {}
    val callbacks = OpenVpnTunCallbacks(service, current, policy, upstreamBinding) { report(it) }

    override fun run(report: (Boolean) -> Unit) {
        this.report = report
        val credentials = payload.credentials
        try {
            // A selected upstream must not silently use the default resolver.
            // Narrow candidate only: canonical literal remotes with the same
            // exact certificate verification as normal admission.
            check(
                upstreamBinding == null ||
                    OpenVpnCandidateProfile.admits(payload.profile.toString(Charsets.UTF_8), boundUpstream = true),
            ) { "Bound OpenVPN requires a literal remote and exact server identity" }
            OpenVpnNativeBridge.nativeRunV3(
                handle,
                callbacks,
                payload.profile,
                arrayOf(
                    credentials?.username ?: ByteArray(0),
                    credentials?.password ?: ByteArray(0),
                    credentials?.keyPassword ?: ByteArray(0),
                ),
            )
        } finally {
            upstreamBinding?.close()
            payload.clear()
            this.report = {}
        }
    }

    override fun reconnect(): Boolean = OpenVpnNativeBridge.nativeReconnect(handle)

    override fun cancel() {
        upstreamBinding?.close()
        OpenVpnNativeBridge.nativeCancel(handle)
    }

    override fun release() {
        payload.clear()
        check(OpenVpnNativeBridge.nativeRelease(handle)) { "OpenVPN native ownership not released" }
    }
}
