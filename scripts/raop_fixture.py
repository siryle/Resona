"""Loopback RAOP receiver for iOS audio-route integration tests; never uses real speakers."""
import socket
import socketserver
import threading


class RAOPFixture:
    def __init__(self):
        self.lock = threading.Lock()
        self.methods = []
        self.audio_packets = 0
        self.nonzero_audio = False
        self.stopping = threading.Event()
        self.udp = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(3)]
        for sock in self.udp:
            sock.bind(("127.0.0.1", 0))
            sock.settimeout(0.2)
        audio_port, control_port, timing_port = [sock.getsockname()[1] for sock in self.udp]
        fixture = self

        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                self.connection.settimeout(15)
                try:
                    while not fixture.stopping.is_set():
                        line = self.rfile.readline(8192)
                        if not line:
                            return
                        method = line.decode().split(" ", 1)[0]
                        headers = {}
                        for _ in range(64):
                            line = self.rfile.readline(8192)
                            if line in (b"\r\n", b""):
                                break
                            name, value = line.decode().split(":", 1)
                            headers[name.lower()] = value.strip()
                        size = int(headers.get("content-length", "0"))
                        assert 0 <= size <= 65536
                        body = self.rfile.read(size)
                        if method == "ANNOUNCE":
                            assert b"L16/44100/2" in body
                        reply = ["RTSP/1.0 200 OK", "CSeq: " + headers.get("cseq", "1"), "Content-Length: 0"]
                        if method == "SETUP":
                            reply += ["Session: fixture", f"Transport: RTP/AVP/UDP;unicast;server_port={audio_port};control_port={control_port};timing_port={timing_port}"]
                        elif method == "RECORD":
                            reply += ["Audio-Latency: 11025"]
                        with fixture.lock:
                            fixture.methods.append(method)
                        self.wfile.write(("\r\n".join(reply) + "\r\n\r\n").encode())
                        self.wfile.flush()
                        if method == "TEARDOWN":
                            return
                except (OSError, ValueError):
                    return

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.threads = [threading.Thread(target=self.server.serve_forever, daemon=True)]
        for index, sock in enumerate(self.udp):
            self.threads.append(threading.Thread(target=self._read_udp, args=(index, sock), daemon=True))
        for thread in self.threads:
            thread.start()

    def _read_udp(self, index, sock):
        while not self.stopping.is_set():
            try:
                data, _ = sock.recvfrom(8192)
            except socket.timeout:
                continue
            except OSError:
                return
            if index == 0 and len(data) > 12:
                with self.lock:
                    self.audio_packets += 1
                    self.nonzero_audio |= any(data[12:])

    def verify(self):
        with self.lock:
            assert self.audio_packets > 10, f"iOS AVPlayer tap did not transmit RTP audio ({self.audio_packets} packets)"
            assert self.nonzero_audio, "Captured audio must contain the test signal, not only silence"
            for method in ("OPTIONS", "ANNOUNCE", "SETUP", "RECORD", "SET_PARAMETER", "FLUSH", "TEARDOWN"):
                assert method in self.methods, f"Missing RAOP command: {method}"
            print(f"PASS: iOS direct AirPlay sent {self.audio_packets} RTP packets with real PCM, volume, flush and teardown", flush=True)

    def close(self):
        self.stopping.set()
        self.server.shutdown()
        self.server.server_close()
        for sock in self.udp:
            sock.close()
        for thread in self.threads:
            thread.join(timeout=2)
