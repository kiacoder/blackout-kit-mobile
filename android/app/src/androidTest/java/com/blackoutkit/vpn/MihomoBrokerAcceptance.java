package com.blackoutkit.vpn;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import java.io.FileDescriptor;
import java.io.IOException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

/** Local descriptor protocol fixture; no outside network or real protection bypass. */
final class MihomoBrokerAcceptance {
    private MihomoBrokerAcceptance() {}

    static void run() throws Exception {
        AtomicInteger calls = new AtomicInteger();
        AtomicBoolean allow = new AtomicBoolean(false);
        MihomoSocketProtector broker = new MihomoSocketProtector(fd -> {
            calls.incrementAndGet();
            return allow.get();
        });
        ParcelFileDescriptor[] pipe = ParcelFileDescriptor.createPipe();
        try {
            FileDescriptor descriptor = pipe[0].getFileDescriptor();
            require(exchange(broker, 1, null) == 0, "missing descriptor");
            require(exchange(broker, 2, new FileDescriptor[]{descriptor}) == 0, "bad request");
            require(exchange(broker, 1, new FileDescriptor[]{descriptor, descriptor}) == 0, "extra descriptor");
            require(calls.get() == 0, "malformed request reached callback");
            require(exchange(broker, 1, new FileDescriptor[]{descriptor}) == 0, "denied callback");
            require(calls.get() == 1 && broker.successfulRequests() == 0, "denial counted");
            try (LocalSocket stalled = connect(broker)) {
                long start = SystemClock.elapsedRealtime();
                require(stalled.getInputStream().read() == -1, "silent peer not closed");
                require(SystemClock.elapsedRealtime() - start < 4500, "silent peer deadline");
            }
            allow.set(true);
            require(exchange(broker, 1, new FileDescriptor[]{descriptor}) == 1, "valid request after denial");
            require(calls.get() == 2 && broker.successfulRequests() == 1, "success count");
            require(broker.diagnosticCounts().equals(
                    "connections=6 peer_rejected=0 malformed=3 denied=1 io_failed=1"
                            + " security_failed=0 accept_failed=0 success=1 running=true alive=true"),
                    "bounded diagnostic counts");
        } finally {
            pipe[0].close();
            pipe[1].close();
            broker.stop();
        }
        boolean refused = false;
        try (LocalSocket ignored = connect(broker)) {
            // A stopped broker must not accept another request.
        } catch (IOException expected) {
            refused = true;
        }
        require(refused, "stopped broker reachable");
    }

    private static LocalSocket connect(MihomoSocketProtector broker) throws IOException {
        LocalSocket socket = new LocalSocket();
        try {
            socket.connect(new LocalSocketAddress(broker.getName()));
            socket.setSoTimeout(5000);
            return socket;
        } catch (IOException failure) {
            socket.close();
            throw failure;
        }
    }

    private static int exchange(MihomoSocketProtector broker, int request, FileDescriptor[] fds)
            throws IOException {
        try (LocalSocket socket = connect(broker)) {
            if (fds != null) socket.setFileDescriptorsForSend(fds);
            socket.getOutputStream().write(request);
            return socket.getInputStream().read();
        }
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
