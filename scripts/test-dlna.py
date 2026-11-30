#!/usr/bin/env python3
"""Exercise shared Apple DLNA playback against a real HTTP/SOAP renderer fixture."""
import json
import socket
import subprocess
import tempfile
import threading
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from version import ROOT


def main():
    with tempfile.TemporaryDirectory(prefix="resona-dlna-tests-") as tmp:
        folder = Path(tmp)
        audio = folder / "song.mp3"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo",
                        "-t", "60", "-c:a", "libmp3lame", str(audio)], check=True)
        data = audio.read_bytes()
        cover = b"test-cover"
        state = {"transport": "STOPPED", "position": "0:00:00", "duration": "0:01:00", "uri": "", "actions": [], "ticket_mode": "direct", "redirect_stream": False}
        lock = threading.Lock()

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def respond(self, value, status=200, content_type="application/json", headers=None):
                payload = value if isinstance(value, bytes) else json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(payload)))
                for name, value in (headers or {}).items():
                    self.send_header(name, value)
                self.end_headers()
                if self.command != "HEAD":
                    try:
                        self.wfile.write(payload)
                    except (BrokenPipeError, ConnectionResetError):
                        pass  # Media probes deliberately stop reading after the first byte.

            def do_HEAD(self):
                self.do_GET()

            def do_GET(self):
                if self.path == "/desc.xml":
                    self.respond(b'''<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
                    <friendlyName>Fixture &amp; Speaker</friendlyName><UDN>uuid:fixture-speaker</UDN>
                    <serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:2</serviceType>
                    <controlURL>/transport</controlURL></service><service>
                    <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
                    <controlURL>/rendering</controlURL></service></serviceList></device></root>''', content_type="text/xml")
                elif self.path == "/music/api/v1/dlna/devices?refresh=1":
                    if self.headers.get("Authorization") != "Bearer fixture-token":
                        return self.respond({}, status=401)
                    location = f"http://127.0.0.1:{self.server.server_port}/desc.xml"
                    self.respond({"items": [{"location": location}]})
                elif self.path == "/stats":
                    with lock:
                        self.respond(state)
                elif self.path.startswith("/music/api/v1/dlna/media/"):
                    mode = state["ticket_mode"]
                    if mode == "redirect":
                        self.respond(b"", status=302, headers={"Location": "/cdn/audio"})
                    elif mode == "html":
                        self.respond(b"<html>not audio</html>", content_type="text/html")
                    elif mode == "denied":
                        self.respond({}, status=403)
                    elif mode == "empty":
                        self.respond(b"", content_type="audio/mpeg")
                    else:
                        self.respond(data, content_type="audio/mpeg")
                elif self.path == "/cdn/audio":
                    assert self.headers.get("Authorization") is None, "Account tokens must not reach redirected media hosts"
                    assert self.headers.get("Cookie") is None, "Cookies must not reach redirected media hosts"
                    raw_range = self.headers.get("Range")
                    if raw_range in ("bytes=4-10", "bytes=0-0"):
                        start, end = (4, 10) if raw_range == "bytes=4-10" else (0, 0)
                        self.respond(data[start:end + 1], status=206, content_type="audio/mpeg",
                                     headers={"Content-Range": f"bytes {start}-{end}/{len(data)}"})
                    else:
                        self.respond(data, content_type="audio/mpeg")
                elif self.path.startswith("/music/api/v1/tracks/"):
                    if self.headers.get("Authorization") != "Bearer fixture-token":
                        return self.respond({}, status=401)
                    if self.path.endswith("/stream") and state["redirect_stream"]:
                        return self.respond(b"", status=302, headers={"Location": "/cdn/audio"})
                    payload = cover if self.path.endswith("/cover") else data
                    content_type = "image/jpeg" if self.path.endswith("/cover") else "audio/mpeg"
                    raw_range = self.headers.get("Range")
                    if raw_range == "bytes=4-10":
                        self.respond(payload[4:11], status=206, content_type=content_type,
                                     headers={"Content-Range": f"bytes 4-10/{len(payload)}"})
                    else:
                        self.respond(payload, content_type=content_type)
                else:
                    self.respond({}, status=404)

            def do_POST(self):
                if self.path.startswith("/ticket-mode/"):
                    mode = self.path.rsplit("/", 1)[-1]
                    assert mode in ("direct", "redirect", "html", "denied", "empty")
                    with lock:
                        state["ticket_mode"] = mode
                    return self.respond({})
                if self.path in ("/redirect-stream-on", "/redirect-stream-off"):
                    with lock:
                        state["redirect_stream"] = self.path.endswith("-on")
                    return self.respond({})
                if self.path == "/music/api/v1/dlna/ticket":
                    if self.headers.get("Authorization") != "Bearer fixture-token":
                        return self.respond({}, status=401)
                    return self.respond({"media_path": "/api/v1/dlna/media/ticket/song%20%26%20live.mp3", "cover_path": "/api/v1/dlna/cover/ticket"})
                if self.path == "/complete":
                    with lock:
                        state.update(transport="STOPPED", position="0:00:00")
                    return self.respond({})
                if self.path == "/near-end":
                    with lock:
                        state.update(transport="PLAYING", position="0:00:59")
                    return self.respond({})
                if self.path == "/reset-actions":
                    with lock:
                        state["actions"] = []
                    return self.respond({})
                root = ET.fromstring(self.rfile.read(int(self.headers["Content-Length"])))
                action_node = list(list(root)[0])[0]
                action = action_node.tag.rsplit("}", 1)[-1]
                args = {node.tag: node.text or "" for node in action_node}
                service, header_action = self.headers["SOAPAction"].strip('"').split("#")
                assert action == header_action
                assert service.endswith(":2" if self.path == "/transport" else ":1")
                with lock:
                    state["actions"].append(action)
                    inner = ""
                    if action == "SetAVTransportURI":
                        state.update(uri=args["CurrentURI"], transport="STOPPED", position="0:00:00")
                        ET.fromstring(args["CurrentURIMetaData"])
                    elif action == "Play":
                        assert args["Speed"] == "1"
                        state["transport"] = "PLAYING"
                    elif action == "Pause":
                        state["transport"] = "PAUSED_PLAYBACK"
                    elif action == "Stop":
                        state["transport"] = "STOPPED"
                    elif action == "Seek":
                        state["position"] = args["Target"]
                    elif action == "SetVolume":
                        state["volume"] = int(args["DesiredVolume"])
                    elif action == "GetTransportInfo":
                        inner = f'<CurrentTransportState>{state["transport"]}</CurrentTransportState>'
                    elif action == "GetPositionInfo":
                        inner = f'<RelTime>{state["position"]}</RelTime><TrackDuration>{state["duration"]}</TrackDuration>'
                self.respond(f'<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
                             f'<u:{action}Response xmlns:u="{service}">{inner}</u:{action}Response>'
                             '</s:Body></s:Envelope>'.encode(), content_type="text/xml")

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        ssdp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        ssdp.bind(("127.0.0.1", 0))
        ssdp.settimeout(0.2)
        stopping = threading.Event()
        searches = set()

        def respond_ssdp():
            while not stopping.is_set():
                try:
                    packet, sender = ssdp.recvfrom(8192)
                except socket.timeout:
                    continue
                except OSError:
                    return
                text = packet.decode()
                assert text.startswith("M-SEARCH * HTTP/1.1\r\n")
                searches.add(next(line[4:] for line in text.split("\r\n") if line.startswith("ST: ")))
                response = (f"HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:{server.server_port}/desc.xml\r\n\r\n").encode()
                ssdp.sendto(response, sender)

        thread = threading.Thread(target=respond_ssdp, daemon=True)
        thread.start()
        try:
            names = ("API.swift", "Player.swift", "Lyrics.swift", "Offline.swift", "TrackSelection.swift", "DLNA.swift", "DLNAMediaRelay.swift", "RAOPOutput.swift")
            executable = folder / "dlna-tests"
            subprocess.run(["swiftc", "-swift-version", "5", *[str(ROOT / "ios/Resona" / name) for name in names],
                            str(ROOT / "ios/Tests/DLNATests.swift"), "-o", str(executable)], check=True)
            subprocess.run([str(executable), str(audio), f"http://127.0.0.1:{server.server_port}", str(ssdp.getsockname()[1])], check=True, timeout=120)
            assert "ssdp:all" in searches and len(searches) == 3, searches
        finally:
            stopping.set()
            thread.join(timeout=2)
            ssdp.close()
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    main()
