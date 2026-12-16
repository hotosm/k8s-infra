"""Test backend: one port per fake service. Usage: server.py SERVICES_TXT

It describes the request it got as JSON. The query string can ask for something else:
  delay=N           wait N seconds first
  size=N&type=T     N bytes of repetitive text as content type T
  cors=1            add the backend's own CORS headers
  sse=N             N server-sent events, 0.5 s apart
  etag=1            add ETag "lab-etag"; If-None-Match with it gets 304
  range=1           honour a single Range: bytes=a-b with 206, Content-Range and Accept-Ranges
  pre=gzip          the body is already gzip-compressed, with Content-Encoding: gzip, whatever Accept-Encoding says
  gz=1              compress the body with gzip only if the request's Accept-Encoding asks for gzip (an app that compresses itself,
                    like stac-fastapi's middleware); adds Content-Encoding: gzip and Vary: Accept-Encoding. Otherwise plain
  seen_ae=1         add X-Seen-AE: the Accept-Encoding header this request carried (or "none")
  hang=1            log "HANG METHOD PATH" to stdout, then never answer (for counting retries)
  trickle=N         send the body (size=B, default 2600 bytes) in pieces 3 s apart over N seconds, as a size=B body
A websocket upgrade gets an echo service. Nothing is compressed unless pre=gzip or gz=1.
"""
import base64
import gzip
import hashlib
import json
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_request(self):
        # Not self.path: http.server collapses a leading // there.
        path, _, query = self.requestline.split()[1].partition("?")
        ask = {name: values[0] for name, values in parse_qs(query).items()}
        if self.headers.get("Upgrade", "").lower() == "websocket":
            return self.websocket()
        size, digest = self.read_body()
        time.sleep(float(ask.get("delay", 0)))
        if "hang" in ask:
            print("HANG", self.command, path, flush=True)
            time.sleep(100000)
        if "sse" in ask:
            return self.events(int(ask["sse"]))
        if "size" in ask or "trickle" in ask:
            ask.setdefault("size", "2600")
            body = (b'{"lab": "hot222", "filler": "some repetitive text"}\n' * (int(ask["size"]) // 50 + 1))[: int(ask["size"])]
            content_type = ask.get("type", "application/json")
        else:
            body = json.dumps({
                "service": self.server.service, "method": self.command, "path": path, "query": query,
                "headers": self.headers.items(), "body_bytes": size, "body_sha256": digest,
            }).encode()
            content_type = "application/json"
        status, extra = 200, []
        digest_header = hashlib.sha256(body).hexdigest()
        if ask.get("pre") == "gzip":
            body = gzip.compress(body, mtime=0)
            extra.append(("Content-Encoding", "gzip"))
        if "gz" in ask:
            extra.append(("Vary", "Accept-Encoding"))
            wanted = [p.strip().split(";") for p in self.headers.get("Accept-Encoding", "").split(",")]
            if any(p[0].strip().lower() in ("gzip", "*") and not any(q.strip() in ("q=0", "q=0.0") for q in p[1:]) for p in wanted):
                body = gzip.compress(body, mtime=0)
                extra.append(("Content-Encoding", "gzip"))
        if "etag" in ask:
            extra.append(("ETag", '"lab-etag"'))
            if self.headers.get("If-None-Match") == '"lab-etag"':
                status, body = 304, b""
        if "range" in ask:
            extra.append(("Accept-Ranges", "bytes"))
            spec = self.headers.get("Range", "")
            if spec.startswith("bytes=") and status == 200:
                first, _, last = spec[6:].partition("-")
                first, last = int(first), min(int(last or len(body) - 1), len(body) - 1)
                extra.append(("Content-Range", f"bytes {first}-{last}/{len(body)}"))
                status, body = 206, body[first:last + 1]
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Body-Sha256", digest_header)
        if "seen_ae" in ask:
            extra.append(("X-Seen-AE", self.headers.get("Accept-Encoding", "none")))
        for name, value in extra:
            self.send_header(name, value)
        if "cors" in ask:
            self.send_header("Access-Control-Allow-Origin", "https://backend.example")
            self.send_header("Access-Control-Allow-Credentials", "true")
        self.end_headers()
        pieces = int(float(ask.get("trickle", 0)) // 3) + 1
        step = max(1, -(-len(body) // pieces))
        for start in range(0, len(body), step):
            if start:
                time.sleep(3)
            self.wfile.write(body[start:start + step])

    do_GET = do_POST = do_PUT = do_DELETE = do_OPTIONS = handle_request

    def read_body(self):
        digest, size = hashlib.sha256(), 0
        chunked = "chunked" in self.headers.get("Transfer-Encoding", "").lower()
        left = 0 if chunked else int(self.headers.get("Content-Length", 0))
        while True:
            if chunked and not left:
                left = int(self.rfile.readline().split(b";")[0], 16)
                if not left:
                    while self.rfile.readline().strip():
                        pass  # trailers
                    break
            if not left:
                break
            data = self.rfile.read(min(left, 65536))
            if not data:
                break
            digest.update(data)
            size += len(data)
            left -= len(data)
            if chunked and not left:
                self.rfile.readline()
        return size, digest.hexdigest()

    def events(self, count):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        for n in range(count):
            if n:
                time.sleep(0.5)
            self.wfile.write(f"data: event {n}\n\n".encode())

    def websocket(self):
        accept = base64.b64encode(hashlib.sha1((self.headers["Sec-WebSocket-Key"] + WS_GUID).encode()).digest()).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        self.close_connection = True
        while True:
            head = self.rfile.read(2)
            if len(head) < 2:
                return
            opcode, length = head[0] & 15, head[1] & 127
            if length > 125:
                return  # the tests only send short messages
            mask = self.rfile.read(4)
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(length)))
            if opcode == 8:
                self.wfile.write(b"\x88\x00")
                return
            if opcode == 1:
                self.wfile.write(struct.pack("!BB", 0x81, length) + data)

    def log_message(self, *args):
        pass


def main():
    servers = []
    for line in open(sys.argv[1]):
        if line.strip() and not line.startswith("#"):
            _, service, _, _, port = line.split()
            server = ThreadingHTTPServer(("", int(port)), Handler)
            server.service = service
            servers.append(server)
    for server in servers:
        threading.Thread(target=server.serve_forever).start()
    print(f"listening on {len(servers)} ports", flush=True)


main()
