#!/usr/bin/env python3
"""The Clipboard Sync protocol in Python, for tests: a stand-in phone and a stand-in Mac.

    clip_peer.py mac [--port 8766] [--control 8767]   a Mac that accepts any phone, with an
                                                      HTTP control port for tests
Needs the `cryptography` package. The same file is used in MacClip and DroidDrop.
"""
import argparse, base64, hashlib, http.server, json, os, socket, struct, threading, time, uuid

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


def b64(b): return base64.b64encode(b).decode()
def unb64(s): return base64.b64decode(s)
def sha(*parts): return hashlib.sha256(b"".join(parts)).digest()


def hkdf(key, salt, info):
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info.encode()).derive(key)


def code(pk_p, pk_m, n_p, n_m):
    return "%06d" % (int.from_bytes(sha(b"macclip-sas", pk_p, pk_m, n_p, n_m)[:8], "big") % 1_000_000)


def public_bytes(private):
    return private.public_key().public_bytes(serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)


def pair_key(private, peer, pk_p, pk_m, n_p, n_m):
    shared = private.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), peer))
    return hkdf(shared, sha(pk_p, pk_m, n_p, n_m), "macclip-pair")


class Wire:
    """Length-prefixed frames, plain until `secure` is called."""
    def __init__(self, sock, is_mac):
        self.sock, self.is_mac = sock, is_mac
        self.lock = threading.Lock()

    def _read(self, n):
        out = b""
        while len(out) < n:
            part = self.sock.recv(n - len(out))
            if not part: raise ConnectionError("closed")
            out += part
        return out

    def read_frame(self): return self._read(struct.unpack(">I", self._read(4))[0])
    def write_frame(self, b): self.sock.sendall(struct.pack(">I", len(b)) + b)
    def read_plain(self): return json.loads(self.read_frame())
    def write_plain(self, m): self.write_frame(json.dumps(m).encode())

    def secure(self, key, n_p, n_m):
        m2p, p2m = (AESGCM(hkdf(key, n_p + n_m, i)) for i in ("macclip m2p", "macclip p2m"))
        self.out, self.inn = (m2p, p2m) if self.is_mac else (p2m, m2p)
        self.sent = self.received = 0

    def send(self, header, payload=b""):
        with self.lock:
            j = json.dumps(header).encode()
            plain = struct.pack(">I", len(j)) + j + payload
            self.write_frame(self.out.encrypt(bytes(4) + struct.pack(">Q", self.sent), plain, None))
            self.sent += 1

    def recv(self):
        plain = self.inn.decrypt(bytes(4) + struct.pack(">Q", self.received), self.read_frame(), None)
        self.received += 1
        n = struct.unpack(">I", plain[:4])[0]
        return json.loads(plain[4:4 + n]), plain[4 + n:]


# ---- Stand-in phone ----

class Phone:
    def __init__(self, host="127.0.0.1", port=8766, name="Test Phone"):
        self.host, self.port, self.name = host, port, name
        self.id, self.key = str(uuid.uuid4()), None

    def _connect(self):
        s = socket.create_connection((self.host, self.port), 5)
        s.settimeout(15)
        return Wire(s, False)

    def pair(self, on_code=lambda c: None, accept=True):
        w = self._connect()
        me = ec.generate_private_key(ec.SECP256R1())
        pk_p, n_p = public_bytes(me), os.urandom(16)
        w.write_plain({"t": "pair", "v": 1, "id": self.id, "name": self.name, "c": b64(sha(b"macclip-commit", pk_p, n_p))})
        m = w.read_plain()
        if m["t"] == "error": raise PermissionError(m["code"])
        pk_m, n_m = unb64(m["pk"]), unb64(m["n"])
        w.write_plain({"t": "pair-open", "pk": b64(pk_p), "n": b64(n_p)})
        key = pair_key(me, pk_m, pk_p, pk_m, n_p, n_m)
        w.secure(key, n_p, n_m)
        on_code(code(pk_p, pk_m, n_p, n_m))
        if not accept: w.sock.close(); return
        w.send({"t": "confirm"})
        assert w.recv()[0]["t"] == "confirm"
        w.sock.close()
        self.key = key

    def connect(self, key=None):
        w = self._connect()
        n_p = os.urandom(16)
        w.write_plain({"t": "hello", "v": 1, "id": self.id, "n": b64(n_p)})
        m = w.read_plain()
        if m["t"] == "error": raise PermissionError(m["code"])
        w.secure(key or self.key, n_p, unb64(m["n"]))
        w.send({"t": "ready", "name": self.name})
        assert w.recv()[0]["t"] == "ready"
        return w


# ---- Stand-in Mac ----

class Mac:
    """Accepts every pairing request and remembers what phones send."""
    def __init__(self, port, control):
        self.phones, self.live, self.clips = {}, None, []
        self.code, self.acks = None, []
        srv = socket.create_server(("", port))
        threading.Thread(target=self._serve, args=(srv,), daemon=True).start()
        mac = self

        class Control(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self._reply({"code": mac.code, "online": mac.live is not None, "acks": mac.acks,
                             "clips": [{"kind": h["kind"], "mime": h.get("mime"), "size": len(p),
                                        "text": p.decode() if h["kind"] == "text" else None} for h, p in mac.clips]})

            def do_POST(self):  # /text or /image: copy this on the Mac; /drop: lose the connection
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                if self.path == "/drop":
                    if mac.live: mac.live.sock.shutdown(socket.SHUT_RDWR)
                    return self._reply({"ok": True})
                kind = self.path.strip("/")
                mime = "text/plain" if kind == "text" else "image/png"
                if not mac.live: return self._reply({"ok": False})
                cid = str(uuid.uuid4())
                mac.live.send({"t": "clip", "id": cid, "kind": kind, "mime": mime, "age": 0}, body)
                self._reply({"ok": True, "id": cid})

            def _reply(self, o):
                b = json.dumps(o).encode()
                self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers()
                self.wfile.write(b)

            def log_message(self, *a): pass
        self.control = http.server.ThreadingHTTPServer(("", control), Control)

    def _serve(self, srv):
        while True:
            s, _ = srv.accept()
            threading.Thread(target=self._client, args=(Wire(s, True),), daemon=True).start()

    def _client(self, w):
        try:
            m = w.read_plain()
            if m["t"] == "pair": self._pair(w, m)
            elif m["t"] == "hello": self._session(w, m)
        except Exception as e:
            print("connection ended:", repr(e), flush=True)
        finally:
            if self.live is w: self.live = None
            w.sock.close()

    def _pair(self, w, m):
        me = ec.generate_private_key(ec.SECP256R1())
        pk_m, n_m = public_bytes(me), os.urandom(16)
        w.write_plain({"t": "pair-key", "id": "test-mac", "name": "Test Mac", "pk": b64(pk_m), "n": b64(n_m)})
        o = w.read_plain()
        pk_p, n_p = unb64(o["pk"]), unb64(o["n"])
        assert sha(b"macclip-commit", pk_p, n_p) == unb64(m["c"]), "commitment doesn't match"
        key = pair_key(me, pk_p, pk_p, pk_m, n_p, n_m)
        w.secure(key, n_p, n_m)
        self.code = code(pk_p, pk_m, n_p, n_m)
        print("pairing", m["name"], "code", self.code, flush=True)
        w.send({"t": "confirm"})
        assert w.recv()[0]["t"] == "confirm"
        self.phones[m["id"]] = key
        print("paired", flush=True)

    def _session(self, w, m):
        key = self.phones.get(m["id"])
        if not key: return w.write_plain({"t": "error", "code": "unknown-phone"})
        n_m = os.urandom(16)
        w.write_plain({"t": "hello-ok", "n": b64(n_m)})
        w.secure(key, unb64(m["n"]), n_m)
        w.send({"t": "ready", "name": "Test Mac"})
        assert w.recv()[0]["t"] == "ready"
        self.live = w
        print("phone connected", flush=True)
        while True:
            h, p = w.recv()
            if h["t"] == "ping": w.send({"t": "pong"})
            elif h["t"] == "ack": self.acks.append(h["id"])
            elif h["t"] == "clip":
                self.clips.append((h, p))
                w.send({"t": "ack", "id": h["id"]})
                print("clip", h["kind"], len(p), flush=True)


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("role", choices=["mac"])
    a.add_argument("--port", type=int, default=8766)
    a.add_argument("--control", type=int, default=8767)
    a = a.parse_args()
    print("stand-in Mac on", a.port, flush=True)
    Mac(a.port, a.control).control.serve_forever()
