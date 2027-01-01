"""Offline tests of the synthetic-only DNS fixture."""
import contextlib
import io
import socket
import struct
import threading
import unittest

from tool.mihomo_android_socks_fixture import (
    Client, Datagram, TCP, UDP, DNS, DNS6, ECHO, ECHO6, dns_response, exact,
)


def query(qtype=1, qclass=1, flags=0x0100, count=1):
    return (struct.pack("!HHHHHH", 0x1234, flags, count, 0, 0, 0)
            + b"\x07fixture\x04test\x00" + struct.pack("!HH", qtype, qclass))


class FixtureDnsTests(unittest.TestCase):
    def test_record_types(self):
        for qtype, address in ((1, socket.inet_aton(ECHO)),
                               (28, socket.inet_pton(socket.AF_INET6, ECHO6))):
            with self.subTest(qtype=qtype):
                request = query(qtype)
                reply = dns_response(request)
                self.assertEqual(reply[:12], struct.pack("!HHHHHH", 0x1234, 0x8180, 1, 1, 0, 0))
                self.assertEqual(reply[12:len(request)], request[12:])
                self.assertEqual(reply[len(request):], b"\xc0\x0c"
                                 + struct.pack("!HHIH", qtype, 1, 0, len(address)) + address)

    def test_rejects_malformed_or_unrelated_requests(self):
        for request in (b"", query()[:-1], query()+b"x", query(15), query(qclass=3),
                        query(flags=0x8100), query(flags=0x0900), query(count=2),
                        query().replace(b"fixture", b"another")):
            with self.subTest(request=request):
                self.assertIsNone(dns_response(request))


class FixtureTransportTests(unittest.TestCase):
    def start_server(self, server, handler):
        listener = server(("127.0.0.1", 0), handler)
        worker = threading.Thread(target=listener.serve_forever, kwargs={"poll_interval": 0.05})
        worker.start()

        def cleanup():
            listener.shutdown()
            listener.server_close()
            worker.join(timeout=2)

        self.addCleanup(cleanup)
        return listener.server_address

    def test_socks_tcp_echo_both_target_families(self):
        endpoint = self.start_server(TCP, Client)
        payload = b"mihomo-android-fixture-echo"
        for family, atyp, target in ((socket.AF_INET, 1, ECHO),
                                     (socket.AF_INET6, 4, ECHO6)):
            with self.subTest(target=target), socket.create_connection(endpoint, timeout=2) as sock:
                sock.sendall(b"\x05\x01\x00")
                self.assertEqual(exact(sock, 2), b"\x05\x00")
                sock.sendall(bytes((5, 1, 0, atyp)) + socket.inet_pton(family, target)
                             + struct.pack("!H", 41004))
                self.assertEqual(exact(sock, 10)[:4], b"\x05\x00\x00\x01")
                sock.sendall(payload)
                self.assertEqual(exact(sock, len(payload)), payload)

    def test_socks_refuses_unapproved_target(self):
        endpoint = self.start_server(TCP, Client)
        with socket.create_connection(endpoint, timeout=2) as sock:
            sock.sendall(b"\x05\x01\x00")
            self.assertEqual(exact(sock, 2), b"\x05\x00")
            sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(ECHO)
                         + struct.pack("!H", 41005))
            self.assertEqual(exact(sock, 10)[:4], b"\x05\x02\x00\x01")

    def test_socks_rejects_unsupported_auth(self):
        endpoint = self.start_server(TCP, Client)
        with socket.create_connection(endpoint, timeout=2) as sock:
            sock.sendall(b"\x05\x01\x02")
            self.assertEqual(exact(sock, 2), b"\x05\xff")

    def test_udp_dns_records_over_both_address_types(self):
        endpoint = self.start_server(UDP, Datagram)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(endpoint)
            sock.settimeout(2)
            for family, atyp, resolver in ((socket.AF_INET, 1, DNS),
                                           (socket.AF_INET6, 4, DNS6)):
                header = bytes((0, 0, 0, atyp)) + socket.inet_pton(family, resolver)
                header += struct.pack("!H", 53)
                for qtype in (1, 28):
                    with self.subTest(resolver=resolver, qtype=qtype):
                        request = query(qtype)
                        sock.send(header + request)
                        self.assertEqual(sock.recv(512), header + dns_response(request))

    def test_udp_association_idle_is_not_tcp_failure(self):
        from unittest.mock import Mock
        sock = Mock()
        sock.recv.side_effect = [
            b"\x05\x01", b"\x00", b"\x05\x03\x00\x01",
            bytes(4), bytes(2), socket.timeout(),
        ]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            Client(sock, ("127.0.0.1", 12345), None)
        self.assertEqual(output.getvalue().strip(), "FIXTURE_UDP_ASSOC_IDLE")

    def test_handshake_timeout_remains_failure_diagnostic(self):
        from unittest.mock import Mock
        sock = Mock()
        sock.recv.side_effect = socket.timeout()
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            Client(sock, ("127.0.0.1", 12345), None)
        self.assertEqual(output.getvalue().strip(), "FIXTURE_TCP_TIMEOUT")

    def test_bulk_echo_is_exact_and_bounded(self):
        endpoint = self.start_server(TCP, Client)
        chunk = bytes(range(256)) * 64
        with socket.create_connection(endpoint, timeout=2) as sock:
            sock.sendall(b"\x05\x01\x00")
            self.assertEqual(exact(sock, 2), b"\x05\x00")
            sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(ECHO)
                         + struct.pack("!H", 41006))
            self.assertEqual(exact(sock, 10)[:4], b"\x05\x00\x00\x01")
            for _ in range(64):
                sock.sendall(chunk)
                self.assertEqual(exact(sock, len(chunk)), chunk)
            self.assertEqual(sock.recv(1), b"")

    def test_bulk_echo_supports_eight_chunk_pipeline(self):
        endpoint = self.start_server(TCP, Client)
        chunk = bytes(range(256)) * 64
        with socket.create_connection(endpoint, timeout=2) as sock:
            sock.sendall(bytes((5, 1, 0)))
            self.assertEqual(exact(sock, 2), bytes((5, 0)))
            sock.sendall(bytes((5, 1, 0, 1)) + socket.inet_aton(ECHO)
                         + struct.pack("!H", 41006))
            self.assertEqual(exact(sock, 10)[:4], bytes((5, 0, 0, 1)))
            for _ in range(8):
                for _ in range(8):
                    sock.sendall(chunk)
                for _ in range(8):
                    self.assertEqual(exact(sock, len(chunk)), chunk)
            self.assertEqual(sock.recv(1), b"")

    def test_long_echo_is_exact_and_bounded(self):
        endpoint = self.start_server(TCP, Client)
        chunk = bytes(range(256)) * 64
        with socket.create_connection(endpoint, timeout=3) as sock:
            sock.sendall(bytes((5, 1, 0)))
            self.assertEqual(exact(sock, 2), bytes((5, 0)))
            sock.sendall(bytes((5, 1, 0, 1)) + socket.inet_aton(ECHO)
                         + struct.pack("!H", 41007))
            self.assertEqual(exact(sock, 10)[:4], bytes((5, 0, 0, 1)))
            for _ in range(64):
                for _ in range(8):
                    sock.sendall(chunk)
                for _ in range(8):
                    self.assertEqual(exact(sock, len(chunk)), chunk)
            self.assertEqual(sock.recv(1), b"")

    def test_bulk_echo_refuses_wrong_synthetic_data(self):
        endpoint = self.start_server(TCP, Client)
        with socket.create_connection(endpoint, timeout=2) as sock:
            sock.sendall(b"\x05\x01\x00")
            self.assertEqual(exact(sock, 2), b"\x05\x00")
            sock.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(ECHO)
                         + struct.pack("!H", 41006))
            self.assertEqual(exact(sock, 10)[:4], b"\x05\x00\x00\x01")
            sock.sendall(bytes(16384))
            self.assertEqual(sock.recv(1), b"")

    def test_opt_in_stage_markers_distinguish_accepted_and_echoed(self):
        from unittest.mock import Mock, patch
        sock = Mock()
        sock.recv.side_effect = [
            bytes((5, 1)), bytes((0,)), bytes((5, 1, 0, 1)),
            socket.inet_aton(ECHO), struct.pack("!H", 41004), b"mihomo-android-fixture-echo",
        ]
        output = io.StringIO()
        with (patch("tool.mihomo_android_socks_fixture.DIAGNOSTIC", True),
              contextlib.redirect_stdout(output)):
            Client(sock, ("127.0.0.1", 12345), None)
        self.assertEqual(output.getvalue().splitlines(), [
            "FIXTURE_TCP_ACCEPTED", "FIXTURE_AUTH_ACCEPTED",
            "FIXTURE_ECHO_TARGET_ACCEPTED", "FIXTURE_ECHO_PAYLOAD_RECEIVED", "TCP_FIXTURE_PASS",
        ])
