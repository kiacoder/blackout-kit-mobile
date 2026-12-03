"""Local synthetic SOCKS5 upstream. Never connects to requested destinations."""
import os
import socket
import socketserver
import struct
import threading

PORT = 11940
ECHO = "192.0.2.80"
DNS = "192.0.2.53"
ECHO6 = "2001:db8::80"
DNS6 = "2001:db8::53"

# Fixed counters only, opt-in for lifecycle diagnosis. Throughput fixtures
# retain their previous logging and workload.
DIAGNOSTIC = os.environ.get("BLACKOUT_FIXTURE_DIAGNOSTIC") == "1"


def diagnostic(marker):
    if DIAGNOSTIC:
        print(marker, flush=True)

def exact(sock, size):
    data = b""
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data

class Client(socketserver.BaseRequestHandler):
    def handle(self):
        sock = self.request
        sock.settimeout(10)
        try:
            diagnostic("FIXTURE_TCP_ACCEPTED")
            prefix = exact(sock, 2)
            if prefix == b"BK":
                if exact(sock, 6) == b"CHECK!":
                    sock.sendall(b"BK-OUTSIDE")
                    print("DIRECT_SENTINEL_PASS", flush=True)
                return
            version, count = prefix
            if version != 5:
                diagnostic("FIXTURE_PREFIX_REFUSED")
                return
            if 0 not in exact(sock, count):
                sock.sendall(b"\x05\xff")
                print("FIXTURE_AUTH_REFUSED", flush=True)
                return
            sock.sendall(b"\x05\x00")
            diagnostic("FIXTURE_AUTH_ACCEPTED")
            version, cmd, reserved, atyp = exact(sock, 4)
            if version != 5 or reserved != 0:
                print("FIXTURE_INVALID_HEADER", flush=True)
                return
            if atyp not in (1, 4):
                sock.sendall(b"\x05\x08\x00\x01" + bytes(6))
                print("FIXTURE_ADDRESS_TYPE_REFUSED", flush=True)
                return
            family = socket.AF_INET if atyp == 1 else socket.AF_INET6
            ip = socket.inet_ntop(family, exact(sock, 4 if atyp == 1 else 16))
            port = struct.unpack("!H", exact(sock, 2))[0]
            if cmd == 1 and ip in (ECHO, ECHO6) and port == 41004:
                diagnostic("FIXTURE_ECHO_TARGET_ACCEPTED")
                sock.sendall(b"\x05\x00\x00\x01" + socket.inet_aton("0.0.0.0") + b"\x00\x00")
                payload = exact(sock, len(b"mihomo-android-fixture-echo"))
                if payload == b"mihomo-android-fixture-echo":
                    diagnostic("FIXTURE_ECHO_PAYLOAD_RECEIVED")
                    sock.sendall(payload)
                    print("TCP6_FIXTURE_PASS" if ip == ECHO6 else "TCP_FIXTURE_PASS", flush=True)
                else:
                    diagnostic("FIXTURE_ECHO_PAYLOAD_MISMATCH")
            elif cmd == 1 and ip in (ECHO, ECHO6) and port in (41006, 41007):
                # Fixed, bounded synthetic echo workloads. Never forward.
                long_run = port == 41007
                sock.sendall(b"\x05\x00\x00\x01" + bytes(6))
                chunk = bytes(range(256)) * 64
                for _ in range(512 if long_run else 64):
                    if exact(sock, len(chunk)) != chunk:
                        print("BULK_FIXTURE_MISMATCH", flush=True)
                        return
                    sock.sendall(chunk)
                print("LONG_FIXTURE_PASS" if long_run else "BULK_FIXTURE_PASS", flush=True)
            elif cmd == 3:
                sock.sendall(b"\x05\x00\x00\x01" + socket.inet_aton("10.0.2.2") + struct.pack("!H", PORT))
                try:
                    while sock.recv(128):
                        pass
                except socket.timeout:
                    # An idle association is normal. Do not conflate it
                    # with a timeout during negotiation or TCP payload echo.
                    print("FIXTURE_UDP_ASSOC_IDLE", flush=True)
            else:
                sock.sendall(b"\x05\x02\x00\x01" + bytes(6))
                print("FIXTURE_TARGET_REFUSED", flush=True)
        except EOFError:
            print("FIXTURE_TCP_EOF", flush=True)
        except socket.timeout:
            print("FIXTURE_TCP_TIMEOUT", flush=True)
        except OSError:
            print("FIXTURE_TCP_IO_ERROR", flush=True)

class TCP(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

class UDP(socketserver.UDPServer):
    allow_reuse_address = True

def dns_response(query):
    # Accept only the synthetic question, with one IN A/AAAA record.
    # Never resolve arbitrary names or forward a query.
    question = b"\x07fixture\x04test\x00"
    if len(query) != 12 + len(question) + 4 or query[12:-4] != question:
        return None
    flags, qd, an, ns, ar = struct.unpack("!HHHHH", query[2:12])
    qtype, qclass = struct.unpack("!HH", query[-4:])
    if flags & 0xf800 or (qd, an, ns, ar) != (1, 0, 0, 0) or qclass != 1:
        return None
    if qtype == 1:
        answer = socket.inet_aton(ECHO)
    elif qtype == 28:
        answer = socket.inet_pton(socket.AF_INET6, ECHO6)
    else:
        return None
    return (query[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
            + query[12:] + b"\xc0\x0c"
            + struct.pack("!HHIH", qtype, 1, 0, len(answer)) + answer)


class Datagram(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        if len(data) < 10 or data[:3] != b"\x00\x00\x00" or data[3] not in (1, 4):
            return
        end = 8 if data[3] == 1 else 20
        if len(data) < end + 2:
            return
        family = socket.AF_INET if data[3] == 1 else socket.AF_INET6
        dest = socket.inet_ntop(family, data[4:end])
        port = struct.unpack("!H", data[end:end+2])[0]
        payload = data[end+2:]
        if dest in (ECHO, ECHO6) and port == 41002 and payload == b"mihomo-android-fixture-echo":
            response = payload
            print("UDP6_FIXTURE_PASS" if dest == ECHO6 else "UDP_FIXTURE_PASS", flush=True)
        elif dest in (DNS, DNS6) and port == 53:
            response = dns_response(payload)
            if response is None:
                return
            if payload[-4:-2] == b"\x00\x1c":
                print("AAAA6_FIXTURE_PASS" if dest == DNS6 else "AAAA_FIXTURE_PASS", flush=True)
            else:
                print("DNS6_FIXTURE_PASS" if dest == DNS6 else "DNS_FIXTURE_PASS", flush=True)
        else:
            return
        sock.sendto(data[:end+2] + response, self.client_address)

if __name__ == "__main__":
    with TCP(("0.0.0.0", PORT), Client) as tcp, UDP(("0.0.0.0", PORT), Datagram) as udp:
        threading.Thread(target=udp.serve_forever, daemon=True).start()
        print("MIHOMO_FIXTURE_READY", flush=True)
        tcp.serve_forever()
