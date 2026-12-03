package com.blackoutkit.vpn;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.VpnService;
import android.os.Bundle;
import android.os.SystemClock;
import java.io.DataInputStream;
import java.io.File;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Disposable-emulator test: engine service UID and traffic probe UID are distinct. */
public final class MihomoEmulatorAcceptance extends Instrumentation {
    private static final String ENGINE_PACKAGE = "com.blackoutkit.vpn.mihomotest";
    private static final String PROBE_PACKAGE = "com.blackoutkit.vpn.openvpntest";
    private static final String READY = "mihomo-fixture-ready";
    private static final String STOP = "mihomo-fixture-stop";
    private static final String CONFIG = "{\"socks-port\":10808,\"allow-lan\":false,"
        + "\"bind-address\":\"127.0.0.1\",\"mode\":\"rule\",\"log-level\":\"warning\","
        + "\"geo-auto-update\":false,\"tun\":{\"enable\":false},"
        + "\"proxies\":[{\"name\":\"fixture\",\"type\":\"socks5\",\"server\":\"10.0.2.2\","
        + "\"port\":11940,\"udp\":true}],"
        + "\"proxy-groups\":[{\"name\":\"selected\",\"type\":\"select\",\"proxies\":[\"fixture\"]}],"
        + "\"rules\":[\"MATCH,selected\"]}";
    private String phase = "start";
    private boolean holdTest;
    private boolean handoverTest;
    private boolean brokerTest;
    private boolean performanceTest;
    private boolean lifecycleTest;
    private String lifecycleCycles;
    private int lifecycleCycle;
    private String ownUidFailureEvidence = "";

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        holdTest = args != null && "hold".equals(args.getString("mode"));
        handoverTest = args != null && "handover".equals(args.getString("mode"));
        brokerTest = args != null && "broker".equals(args.getString("mode"));
        performanceTest = args != null && "performance".equals(args.getString("mode"));
        lifecycleTest = args != null && "lifecycle".equals(args.getString("mode"));
        lifecycleCycles = args == null ? null : args.getString("cycles");
        start();
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            if (brokerTest) {
                require(ENGINE_PACKAGE.equals(getTargetContext().getPackageName()));
                require(BuildConfig.ENABLE_MIHOMO_DIRECT_TUN);
                MihomoBrokerAcceptance.run();
                result.putString("stream", "\nMIHOMO_BROKER_NEGATIVE_PASS\n");
            } else if (lifecycleTest) {
                require(BuildConfig.ENABLE_MIHOMO_DIRECT_TUN);
                StringBuilder report = new StringBuilder("\n");
                int cycles = LifecycleTiming.cycles(lifecycleCycles);
                for (int i = 1; i <= cycles; i++) {
                    phase = "lifecycle";
                    lifecycleCycle = i;
                    LifecycleTiming timing = new LifecycleTiming();
                    serve(timing);
                    report.append(timing.sample("mihomo", i));
                }
                result.putString("stream", report.append("BLACKOUT_LIFECYCLE_PASS\n").toString());
            } else {
                serve(null);
                result.putString("stream", "\nMIHOMO_ANDROID_SERVICE_PASS\n");
            }
            finish(Activity.RESULT_OK, result);
        } catch (Exception | LinkageError | AssertionError failure) {
            result.putString("stream", "\nMIHOMO_ANDROID_SERVICE_FAIL phase=" + phase
                + " type=" + failure.getClass().getSimpleName()
                + payloadFailureDetail(failure)
                + (lifecycleCycle > 0 ? " cycle=" + lifecycleCycle : "") + "\n"
                + ownUidFailureEvidence);
            finish(Activity.RESULT_CANCELED, result);
        }
    }

    private void serve(LifecycleTiming timing) throws Exception {
        Context context = getTargetContext();
        require(ENGINE_PACKAGE.equals(context.getPackageName()));
        require(VpnService.prepare(context) == null);
        require(!BlackoutVpnService.Companion.isRunning());
        require(!BlackoutVpnService.Companion.isTunnelHeld());
        require(!BlackoutVpnService.Companion.isTunnelCleanupPending());
        File ready = new File(context.getFilesDir(), READY);
        File stop = new File(context.getFilesDir(), STOP);
        File held = new File(context.getFilesDir(), "mihomo-fixture-held");
        ready.delete();
        stop.delete();
        held.delete();
        File change = new File(context.getFilesDir(), "mihomo-fixture-change");
        File armed = new File(context.getFilesDir(), "mihomo-fixture-armed");
        File recovered = new File(context.getFilesDir(), "mihomo-fixture-recovered");
        change.delete();
        armed.delete();
        recovered.delete();
        File direct = new File(context.getNoBackupFilesDir(), "direct-mihomo");
        File stale = new File(direct, "session-123.json");
        File staleMarker = new File(direct, "session-123.json.tun-ready");
        if (BuildConfig.ENABLE_MIHOMO_DIRECT_TUN) {
            require(direct.isDirectory() || direct.mkdirs());
            try (java.io.FileOutputStream out = new java.io.FileOutputStream(stale)) {
                out.write("synthetic-stale".getBytes(StandardCharsets.US_ASCII));
            }
            require(staleMarker.exists() || staleMarker.createNewFile());
        }
        Intent start = new Intent(context, BlackoutVpnService.class);
        start.setAction(BlackoutVpnService.ACTION_CONNECT);
        start.putExtra(BlackoutVpnService.EXTRA_PROTOCOL, "mihomo");
        start.putExtra(BlackoutVpnService.EXTRA_DISPLAY_NAME, "Synthetic Mihomo fixture");
        start.putExtra(BlackoutVpnService.EXTRA_MIHOMO_CONFIG, CONFIG);
        start.putExtra(BlackoutVpnService.EXTRA_HOLD_ON_ENGINE_FAILURE, true);
        start.putStringArrayListExtra(BlackoutVpnService.EXTRA_ALLOWED_APPS,
                new ArrayList<>(BuildConfig.ENABLE_MIHOMO_DIRECT_TUN ? Arrays.asList(PROBE_PACKAGE, ENGINE_PACKAGE) : Arrays.asList(PROBE_PACKAGE)));
        start.putStringArrayListExtra(BlackoutVpnService.EXTRA_DNS_SERVERS,
                new ArrayList<>(BuildConfig.ENABLE_MIHOMO_DIRECT_TUN
                        ? Arrays.asList("192.0.2.53", "2001:db8::53") : Arrays.asList("192.0.2.53")));
        try {
            if (timing != null) timing.begin();
            context.startForegroundService(start);
            long deadline = SystemClock.elapsedRealtime() + 40000;
            while (!BlackoutVpnService.Companion.isRunning()
                    && SystemClock.elapsedRealtime() < deadline) {
                SystemClock.sleep(100);
            }
            phase = "engine-ready";
            if (!BlackoutVpnService.Companion.isRunning()) {
                String detail = BlackoutVpnService.Companion.getLastError();
                if (detail != null) {
                    if (detail.contains("validation timed out")) phase += "-validation-timeout";
                    else if (detail.contains("rejected the configuration")) phase += "-config-rejected";
                    else if (detail.contains("Inherited TUN startup")) phase += "-native-readiness";
                    else if (detail.contains("cleanup")) phase += "-cleanup";
                    else if (detail.contains("I/O")) phase += "-io";
                    else if (detail.contains("denied")) phase += "-denied";
                    else phase += "-other";
                }
                throw new AssertionError("Engine did not confirm readiness");
            }
            if (timing != null) timing.engineReady();
            if (BuildConfig.ENABLE_MIHOMO_DIRECT_TUN) {
                require(!stale.exists() && !staleMarker.exists());
            }
            if (BuildConfig.ENABLE_MIHOMO_DIRECT_TUN) {
                ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
                long ownDeadline = SystemClock.elapsedRealtime() + 8000;
                boolean ownRouted = false;
                while (SystemClock.elapsedRealtime() < ownDeadline) {
                    Network network = cm.getActiveNetwork();
                    NetworkCapabilities caps = network == null ? null : cm.getNetworkCapabilities(network);
                    ownRouted = caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN);
                    if (ownRouted) break;
                    SystemClock.sleep(100);
                }
                require(ownRouted);
                phase = "own-uid-payloads";
                int before = EngineRunner.INSTANCE.getDirectProtectedSocketCount();
                long beforeHandle = lifecycleTest ? vpnHandle(context) : 0;
                try {
                    payloads();
                    ipv6Payloads();
                } catch (Exception | AssertionError failure) {
                    if (lifecycleTest) {
                        try {
                            int after = EngineRunner.INSTANCE.getDirectProtectedSocketCount();
                            long afterHandle = vpnHandle(context);
                            ownUidFailureEvidence = "MIHOMO_OWN_UID_FAILURE_EVIDENCE"
                                    + " protected_before=" + before + " protected_after=" + after
                                    + " running=" + BlackoutVpnService.Companion.isRunning()
                                    + " held=" + BlackoutVpnService.Companion.isTunnelHeld()
                                    + " vpn_active=" + (afterHandle != 0)
                                    + " network_changed=" + (beforeHandle != afterHandle) + "\n";
                            String broker = EngineRunner.INSTANCE.directProtectionDiagnostics();
                            if (broker != null) {
                                ownUidFailureEvidence += "MIHOMO_BROKER_FAILURE_EVIDENCE " + broker + "\n";
                            }
                            String trace = EngineRunner.INSTANCE.directHookTraceDiagnostics();
                            if (trace != null) {
                                ownUidFailureEvidence += "MIHOMO_HOOK_TRACE_EVIDENCE " + trace + "\n";
                            }
                        } catch (RuntimeException unavailable) {
                            // Never replace the original payload failure.
                        }
                    }
                    throw failure;
                }
                int after = EngineRunner.INSTANCE.getDirectProtectedSocketCount();
                require(after > before);
                if (BuildConfig.ENABLE_MIHOMO_HOOK_TRACE) {
                    phase = "own-uid-hook-trace";
                    String trace = EngineRunner.INSTANCE.directHookTraceDiagnostics();
                    require(trace != null && trace.matches(".* acknowledged=[1-9][0-9]* .*"));
                }
                android.util.Log.i("MihomoAcceptance", "OWN_UID_PROTECTED_PAYLOAD_PASS count=" + after);
                phase = "own-uid-sentinel";
                sentinel(context, false);
            }
            // Lifecycle mode validates both IP families from the service UID
            // and the denial sentinel; independent UID acceptance is separate.
            if (timing != null) {
                timing.trafficReady();
                return;
            }
            require(ready.createNewFile());
            phase = "probe";
            // The performance runner adds a second independent probe and
            // resource samples. Keep the fixture alive for that bounded lab
            // window instead of expiring the tunnel during measurement.
            deadline = SystemClock.elapsedRealtime() +
                    (performanceTest ? 240000 : handoverTest ? 120000 : 75000);
            long priorConnected = 0;
            long priorHandle = 0;
            while (!stop.exists() && SystemClock.elapsedRealtime() < deadline) {
                if (handoverTest) {
                    phase = "handover";
                    if (change.exists() && !armed.exists()) {
                        priorConnected = BlackoutVpnService.Companion.getConnectedAtMs();
                        priorHandle = vpnHandle(context);
                        require(priorConnected > 0 && priorHandle != 0);
                        require(armed.createNewFile());
                    }
                    if (armed.exists() && !recovered.exists() &&
                            BlackoutVpnService.Companion.isRunning() &&
                            BlackoutVpnService.Companion.getConnectedAtMs() > priorConnected) {
                        require(vpnHandle(context) == priorHandle);
                        payloads();
                        ipv6Payloads();
                        sentinel(context, false);
                        require(vpnHandle(context) == priorHandle);
                        require(recovered.createNewFile());
                    }
                } else if (holdTest) {
                    if (BlackoutVpnService.Companion.isTunnelHeld()) {
                        if (!held.exists()) {
                            if (BuildConfig.ENABLE_MIHOMO_DIRECT_TUN) sentinel(context, false);
                            require(held.createNewFile());
                        }
                    }
                } else {
                    require(BlackoutVpnService.Companion.isRunning());
                }
                SystemClock.sleep(100);
            }
            require(stop.exists());
            if (holdTest) require(held.exists());
            if (handoverTest) require(recovered.exists());
        } finally {
            String prior = phase;
            phase = "stop";
            ready.delete();
            stop.delete();
            held.delete();
            change.delete();
            armed.delete();
            recovered.delete();
            CountDownLatch ended = new CountDownLatch(1);
            boolean[] success = {false};
            BlackoutVpnService.Companion.setOnTeardownComplete(ok -> {
                success[0] = ok;
                ended.countDown();
                return kotlin.Unit.INSTANCE;
            });
            Intent disconnect = new Intent(context, BlackoutVpnService.class);
            disconnect.setAction(BlackoutVpnService.ACTION_DISCONNECT);
            if (timing != null) timing.beginStop();
            context.startService(disconnect);
            phase = "stop-callback-timeout";
            require(ended.await(15, TimeUnit.SECONDS));
            phase = "stop-callback-failed";
            require(success[0]);
            phase = "stop-running";
            require(!BlackoutVpnService.Companion.isRunning());
            phase = "stop-held";
            require(!BlackoutVpnService.Companion.isTunnelHeld());
            phase = "stop-cleanup-pending";
            require(!BlackoutVpnService.Companion.isTunnelCleanupPending());
            if (BuildConfig.ENABLE_MIHOMO_DIRECT_TUN) {
                phase = "stop-private-files";
                String[] sessions = direct.list((dir, name) -> name.matches("session--?[0-9]+\\.json(\\.tun-ready|\\.hook-trace)?"));
                require(sessions != null && sessions.length == 0);
            }
            if (timing != null) {
                phase = "stop-resource-inventory";
                timing.stopped();
            }
            phase = prior;
        }
    }

    private static long vpnHandle(Context context) {
        ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
        Network network = cm.getActiveNetwork();
        NetworkCapabilities caps = network == null ? null : cm.getNetworkCapabilities(network);
        return caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ?
            network.getNetworkHandle() : 0;
    }

    static void probe(Context context, boolean directProbe) throws Exception {
        require(PROBE_PACKAGE.equals(context.getPackageName()));
        ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
        long until = SystemClock.elapsedRealtime() + 8000;
        boolean routed = false;
        while (SystemClock.elapsedRealtime() < until) {
            Network network = cm.getActiveNetwork();
            NetworkCapabilities caps = network == null ? null : cm.getNetworkCapabilities(network);
            LinkProperties lp = network == null ? null : cm.getLinkProperties(network);
            routed = caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                && lp != null && lp.getDnsServers().size() == (directProbe ? 2 : 1)
                && lp.getDnsServers().contains(InetAddress.getByName("192.0.2.53"))
                && lp.getRoutes().stream().anyMatch(r -> r.isDefaultRoute()
                    && r.getDestination().getAddress().getAddress().length == 4);
            if (routed && directProbe) {
                routed = lp.getDnsServers().contains(InetAddress.getByName("2001:db8::53"))
                        && lp.getRoutes().stream().anyMatch(r -> r.isDefaultRoute()
                        && r.getDestination().getAddress().getAddress().length == 16);
            }
            if (routed) break;
            SystemClock.sleep(100);
        }
        require(routed);
        // In direct mode there must be no TCP listener at the old SOCKS port.
        // The probe APK uses the OpenVPN BuildConfig, so mode is passed in the
        // instrumentation arguments rather than inferred from its build flag.
        if (directProbe) {
            boolean refused = false;
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", 10808), 1500);
            } catch (java.io.IOException unavailable) {
                refused = true;
            }
            require(refused);
        } else {
            // A different app UID must not negotiate an unauthenticated TCP session.
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", 10808), 3000);
                socket.setSoTimeout(3000);
                socket.getOutputStream().write(new byte[] {5,1,0});
                require(socket.getInputStream().read() == 5);
                // The pinned server requests password auth even if not offered.
                // A strict RFC rejection (255) or challenge (2) is safe only
                // when incorrect credentials cannot complete authentication.
                int method = socket.getInputStream().read();
                require(method == 255 || method == 2);
                if (method == 2) {
                    byte[] invalid = "invalid".getBytes(StandardCharsets.US_ASCII);
                    socket.getOutputStream().write(new byte[] {1,7});
                    socket.getOutputStream().write(invalid);
                    socket.getOutputStream().write(7);
                    socket.getOutputStream().write(invalid);
                    require(socket.getInputStream().read() == 1);
                    require(socket.getInputStream().read() != 0);
                }
            }
        }
        payloads();
        if (directProbe) ipv6Payloads();
    }

    private static void ipv6Payloads() throws Exception {
        payloads("2001:db8::80", "2001:db8::53");
        android.util.Log.i("MihomoAcceptance", "MIHOMO_IPV6_PAYLOAD_PASS");
    }

    static final class PerformanceFailure extends AssertionError {
        final String stage;
        PerformanceFailure(String stage) {
            super(stage);
            this.stage = stage;
        }
    }

    private static void requirePerformance(boolean ok, String stage) {
        if (!ok) throw new PerformanceFailure(stage);
    }

    // Fixed 1 MiB synthetic echo, three matched repeats. The direct baseline
    // uses the same local SOCKS fixture, not an external server.
    static String performanceProbe(Context context, boolean tunneled, boolean pipelined, boolean longRun) throws Exception {
        ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
        long networkDeadline = SystemClock.elapsedRealtime() + 8000;
        boolean matched = false;
        while (SystemClock.elapsedRealtime() < networkDeadline) {
            Network active = cm.getActiveNetwork();
            NetworkCapabilities caps = active == null ? null : cm.getNetworkCapabilities(active);
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == tunneled) {
                matched = true;
                break;
            }
            SystemClock.sleep(100);
        }
        requirePerformance(matched, tunneled ? "vpn-network" : "direct-network");
        byte[] chunk = new byte[16384];
        for (int i = 0; i < chunk.length; i++) chunk[i] = (byte) i;
        byte[] echoed = new byte[chunk.length];
        StringBuilder report = new StringBuilder();
        int port = longRun ? 41007 : 41006;
        int chunks = longRun ? 512 : 64;
        long echoLimit = longRun ? 45000000000L : 15000000000L;
        for (int run = 0; run < 3; run++) {
            try (Socket socket = new Socket()) {
                socket.setSoTimeout(5000);
                socket.setTcpNoDelay(true);
                long started = SystemClock.elapsedRealtimeNanos();
                socket.connect(new InetSocketAddress(tunneled ? "192.0.2.80" : "10.0.2.2",
                        tunneled ? port : 11940), 5000);
                DataInputStream input = new DataInputStream(socket.getInputStream());
                java.io.OutputStream output = socket.getOutputStream();
                if (!tunneled) {
                    output.write(new byte[] {5, 1, 0});
                    requirePerformance(input.readUnsignedByte() == 5 && input.readUnsignedByte() == 0, "socks-auth");
                    output.write(new byte[] {5, 1, 0, 1, (byte)192, 0, 2, 80,
                            (byte)(port >> 8), (byte)port});
                    byte[] response = new byte[10];
                    input.readFully(response);
                    requirePerformance(response[0] == 5 && response[1] == 0 && response[3] == 1, "socks-connect");
                }
                long ready = SystemClock.elapsedRealtimeNanos();
                // Keep the accepted stop-and-wait workload unchanged. The
                // distinct 128 KiB window reduces application round trips
                // while preserving the same bytes and local fixture.
                int window = pipelined || longRun ? 8 : 1;
                for (int i = 0; i < chunks; i += window) {
                    requirePerformance(SystemClock.elapsedRealtimeNanos() - ready < echoLimit, "echo-deadline");
                    for (int j = 0; j < window; j++) output.write(chunk);
                    for (int j = 0; j < window; j++) {
                        input.readFully(echoed);
                        requirePerformance(Arrays.equals(chunk, echoed), "echo-integrity");
                    }
                    requirePerformance(SystemClock.elapsedRealtimeNanos() - ready < echoLimit, "echo-deadline");
                }
                long end = SystemClock.elapsedRealtimeNanos();
                report.append(longRun ? "MIHOMO_LONG_SAMPLE mode="
                        : pipelined ? "MIHOMO_PIPE_SAMPLE mode=" : "MIHOMO_PERF_SAMPLE mode=")
                        .append(tunneled ? "tunnel" : "direct")
                        .append(" bytes=").append(chunks * chunk.length)
                        .append(" connect_ns=").append(ready - started)
                        .append(" echo_ns=").append(end - ready);
                // Device BOOTTIME bounds for validating overlapping CPU windows.
                if (longRun) report.append(" start_ns=").append(ready).append(" end_ns=").append(end);
                report.append('\n');
            }
        }
        return report.toString();
    }

    private static void payloads() throws Exception {
        payloads("192.0.2.80", "192.0.2.53");
    }

    private static void payloads(String target, String resolver) throws Exception {
        byte[] payload = "mihomo-android-fixture-echo".getBytes(StandardCharsets.US_ASCII);
        String family = target.indexOf(':') >= 0 ? "ipv6" : "ipv4";
        String stage = family + "-tcp-connect";
        try {
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress(target, 41004), 5000);
                stage = family + "-tcp-write";
                socket.setSoTimeout(5000);
                socket.getOutputStream().write(payload);
                stage = family + "-tcp-read";
                byte[] returned = new byte[payload.length];
                new DataInputStream(socket.getInputStream()).readFully(returned);
                stage = family + "-tcp-integrity";
                require(Arrays.equals(payload, returned));
            }
            stage = family + "-udp-echo";
            try (DatagramSocket socket = new DatagramSocket()) {
                socket.connect(InetAddress.getByName(target), 41002);
                socket.setSoTimeout(5000);
                socket.send(new DatagramPacket(payload, payload.length));
                DatagramPacket reply = new DatagramPacket(new byte[128], 128);
                socket.receive(reply);
                require(Arrays.equals(payload, Arrays.copyOf(reply.getData(), reply.getLength())));
            }
            // Verify both record types, separately from the DNS transport family.
            stage = family + "-dns-a";
            dnsPayload(resolver, 1, "192.0.2.80");
            stage = family + "-dns-aaaa";
            dnsPayload(resolver, 28, "2001:db8::80");
        } catch (Exception | AssertionError failure) {
            throw new PayloadFailure(stage, failure);
        }
    }

    private static final class PayloadFailure extends AssertionError {
        final String stage;
        final String category;
        final int errno;

        PayloadFailure(String stage, Throwable cause) {
            super(stage, cause);
            this.stage = stage;
            this.category = cause.getClass().getSimpleName();
            int found = -1;
            Throwable current = cause;
            // Do not export arbitrary exception text or endpoint details.
            for (int i = 0; i < 8 && current != null; i++, current = current.getCause()) {
                if (current instanceof android.system.ErrnoException) {
                    found = ((android.system.ErrnoException) current).errno;
                    break;
                }
            }
            this.errno = found;
        }
    }

    static String payloadFailureDetail(Throwable failure) {
        if (!(failure instanceof PayloadFailure)) return "";
        PayloadFailure detail = (PayloadFailure) failure;
        return " stage=" + detail.stage + " category=" + detail.category
                + " errno=" + detail.errno;
    }

    private static void dnsPayload(String resolver, int type, String expected) throws Exception {
        byte[] query = new byte[] {0x12,0x34,1,0,0,1,0,0,0,0,0,0,7,
            'f','i','x','t','u','r','e',4,'t','e','s','t',0,0,(byte) type,0,1};
        byte[] address = InetAddress.getByName(expected).getAddress();
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.connect(InetAddress.getByName(resolver), 53);
            socket.setSoTimeout(5000);
            socket.send(new DatagramPacket(query, query.length));
            DatagramPacket reply = new DatagramPacket(new byte[128], 128);
            socket.receive(reply);
            int n = reply.getLength();
            byte[] data = reply.getData();
            require(n == query.length + 12 + address.length);
            require(data[0] == 0x12 && data[1] == 0x34);
            require((data[2] & 0xff) == 0x81 && (data[3] & 0xff) == 0x80);
            require(data[6] == 0 && data[7] == 1);
            require(Arrays.equals(Arrays.copyOfRange(data, 12, query.length),
                    Arrays.copyOfRange(query, 12, query.length)));
            int answer = query.length;
            require((data[answer] & 0xff) == 0xc0 && data[answer + 1] == 12);
            require(data[answer + 2] == 0 && (data[answer + 3] & 0xff) == type);
            require(data[answer + 4] == 0 && data[answer + 5] == 1);
            require(data[answer + 10] == 0 && data[answer + 11] == address.length);
            require(Arrays.equals(Arrays.copyOfRange(data, n-address.length, n), address));
        }
    }

    static void sentinel(Context context, boolean expected) {
        require(PROBE_PACKAGE.equals(context.getPackageName()) || ENGINE_PACKAGE.equals(context.getPackageName()));
        long until = SystemClock.elapsedRealtime() + (expected ? 8000 : 3000);
        do {
            boolean reachable = false;
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("10.0.2.2", 11940), 1000);
                socket.setSoTimeout(1000);
                socket.getOutputStream().write("BKCHECK!".getBytes(StandardCharsets.US_ASCII));
                byte[] reply = new byte[10];
                new DataInputStream(socket.getInputStream()).readFully(reply);
                reachable = Arrays.equals(reply, "BK-OUTSIDE".getBytes(StandardCharsets.US_ASCII));
            } catch (java.io.IOException unavailable) {
                // Expected in the retained TUN case.
            }
            if (expected && reachable) return;
            require(expected || !reachable);
            SystemClock.sleep(100);
        } while (SystemClock.elapsedRealtime() < until);
        require(!expected);
    }

    private static void require(boolean ok) {
        if (!ok) throw new AssertionError("Mihomo Android fixture contract");
    }
}
