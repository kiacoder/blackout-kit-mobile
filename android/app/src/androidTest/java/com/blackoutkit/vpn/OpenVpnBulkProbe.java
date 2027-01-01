package com.blackoutkit.vpn;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.SystemClock;
import java.io.DataInputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.Arrays;

/** Private synthetic echo benchmark; fixed endpoints, no production profiles. */
final class OpenVpnBulkProbe {
    private static long matchedNetwork(Context context, boolean tunneled) {
        ConnectivityManager manager = context.getSystemService(ConnectivityManager.class);
        Network active = manager.getActiveNetwork();
        NetworkCapabilities caps = active == null ? null : manager.getNetworkCapabilities(active);
        if (caps == null || caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) != tunneled) return 0;
        return active.getNetworkHandle();
    }

    static String measure(Context context, boolean tunneled) throws Exception {
        long network = 0;
        long deadline = SystemClock.elapsedRealtime() + 8000;
        while (network == 0 && SystemClock.elapsedRealtime() < deadline) {
            network = matchedNetwork(context, tunneled);
            if (network == 0) SystemClock.sleep(100);
        }
        if (network == 0) throw new AssertionError("Synthetic route unavailable");
        byte[] chunk = new byte[16384], echoed = new byte[chunk.length];
        for (int i = 0; i < chunk.length; i++) chunk[i] = (byte)i;
        StringBuilder report = new StringBuilder();
        for (int run = 0; run < 3; run++) {
            if (network != matchedNetwork(context, tunneled)) throw new AssertionError("Synthetic route changed");
            try (Socket socket = new Socket()) {
                socket.setSoTimeout(5000);
                socket.setTcpNoDelay(true);
                long started = SystemClock.elapsedRealtimeNanos();
                socket.connect(new InetSocketAddress(tunneled ? "10.77.0.1" : "10.0.2.2",
                        tunneled ? 41007 : 11941), 5000);
                DataInputStream input = new DataInputStream(socket.getInputStream());
                OutputStream output = socket.getOutputStream();
                long ready = SystemClock.elapsedRealtimeNanos();
                for (int i = 0; i < 512; i += 8) {
                    if (SystemClock.elapsedRealtimeNanos() - ready >= 45000000000L) {
                        throw new AssertionError("Synthetic echo deadline");
                    }
                    for (int j = 0; j < 8; j++) output.write(chunk);
                    for (int j = 0; j < 8; j++) {
                        input.readFully(echoed);
                        if (!Arrays.equals(chunk, echoed)) throw new AssertionError("Synthetic echo mismatch");
                    }
                }
                long end = SystemClock.elapsedRealtimeNanos();
                if (end - ready >= 45000000000L || network != matchedNetwork(context, tunneled)) {
                    throw new AssertionError("Synthetic echo deadline or route change");
                }
                report.append("OPENVPN_BULK_SAMPLE mode=").append(tunneled ? "tunnel" : "direct")
                        .append(" bytes=8388608 connect_ns=").append(ready - started)
                        .append(" echo_ns=").append(end - ready)
                        .append(" start_ns=").append(ready).append(" end_ns=").append(end).append("\n");
            }
        }
        return report.toString();
    }
}
