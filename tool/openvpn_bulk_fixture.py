'''Fixed synthetic TCP echo workloads for the private OpenVPN lab.

The runner must publish the direct port to host loopback only, with
container forwarding disabled. No destination selection or relaying.
'''
import socket
import socketserver
import threading
import time

CHUNK = bytes(range(256)) * 64
CHUNKS = 512


def exact(sock, size):
    result = bytearray()
    while len(result) < size:
        chunk = sock.recv(size - len(result))
        if not chunk:
            raise EOFError
        result.extend(chunk)
    return bytes(result)


def echo_workload(sock):
    sock.settimeout(5)
    deadline = time.monotonic() + 45
    for _ in range(CHUNKS):
        if time.monotonic() >= deadline or exact(sock, len(CHUNK)) != CHUNK:
            raise ValueError("Invalid synthetic payload")
        sock.sendall(CHUNK)
        if time.monotonic() >= deadline:
            raise ValueError("Synthetic deadline exceeded")


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            echo_workload(self.request)
        except (OSError, EOFError, ValueError):
            print("OPENVPN_BULK_FIXTURE_FAIL", flush=True)
        else:
            print("OPENVPN_BULK_FIXTURE_PASS mode=" + self.server.mode, flush=True)


class EchoServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, address, mode):
        self.mode = mode
        super().__init__(address, Handler)


def main():
    with (EchoServer(("10.77.0.1", 41007), "tunnel") as tunnel,
          EchoServer(("0.0.0.0", 41008), "direct") as direct):
        thread = threading.Thread(target=direct.serve_forever, daemon=True)
        thread.start()
        print("OPENVPN_BULK_FIXTURE_READY", flush=True)
        try:
            tunnel.serve_forever()
        finally:
            direct.shutdown()
            thread.join(5)


if __name__ == "__main__":
    main()
