#!/usr/bin/env python3
"""End-to-end test: a stand-in phone against the real Mac code and the real Mac clipboard."""
import os, subprocess, sys, time, struct, zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from clip_peer import Phone

binary, folder = sys.argv[1], sys.argv[2]
os.makedirs(folder, exist_ok=True)
log = open(os.path.join(folder, "mac.log"), "w+")
mac = subprocess.Popen([binary, folder], stdout=log, stderr=subprocess.STDOUT)


def output(): return open(log.name).read()


def wait(what, check, seconds=20):
    end = time.time() + seconds
    while time.time() < end:
        try:
            r = check()
            if r: return r
        except (ConnectionError, OSError, PermissionError): pass
        time.sleep(0.2)
    raise SystemExit(f"FAILED waiting for {what}\n--- Mac log ---\n{output()}")


def copy(text): subprocess.run(["pbcopy"], input=text.encode(), check=True, env={**os.environ, "LANG": "en_US.UTF-8"})
def paste(): return subprocess.run(["pbpaste"], capture_output=True, env={**os.environ, "LANG": "en_US.UTF-8"}).stdout.decode()


def next_clip(w):
    while True:
        h, p = w.recv()
        if h["t"] == "clip":
            w.send({"t": "ack", "id": h["id"]})
            return h, p


def quiet(w, seconds):
    """Nothing but pongs may arrive."""
    w.sock.settimeout(seconds)
    try:
        h, _ = w.recv()
        raise SystemExit(f"FAILED: unexpected {h}")
    except TimeoutError: pass
    finally: w.sock.settimeout(15)


def png(size):
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    rows = b"".join(b"\0" + os.urandom(3 * size) for _ in range(size))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + \
        chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


try:
    phone, codes = Phone(), []
    copy("copied before pairing")
    wait("pairing", lambda: phone.pair(codes.append) or phone.key)
    wait("the code on the Mac", lambda: f"CODE {codes[-1]}" in output())
    print("ok  both sides show the same code")

    try: Phone().connect(key=bytes(32)); raise SystemExit("FAILED: a stranger got in")
    except PermissionError: print("ok  an unpaired phone is refused")
    try: Phone().pair(); raise SystemExit("FAILED: pairing stayed open")
    except PermissionError: print("ok  pairing closes after one phone")
    try:
        w = phone.connect(key=bytes(32)); raise SystemExit("FAILED: wrong key accepted")
    except Exception as e: print("ok  the right id with a wrong key gets nothing:", type(e).__name__)

    w = phone.connect()
    time.sleep(3)  # let the stand-in draw its picture
    copy("Hallo telefoon 👋 €")
    h, p = next_clip(w)
    assert p.decode() == "Hallo telefoon 👋 €", p
    print("ok  text copied on the Mac reaches the phone")

    w.send({"t": "clip", "id": "a", "kind": "text", "mime": "text/plain", "age": 0}, "Hoi Mac ☕".encode())
    wait("phone text on the Mac clipboard", lambda: paste() == "Hoi Mac ☕")
    assert w.recv()[0]["t"] == "ack"
    print("ok  text copied on the phone lands on the Mac clipboard")
    quiet(w, 2)
    print("ok  it isn't echoed back")

    picture = png(900)  # about 2.4 MB
    w.send({"t": "clip", "id": "b", "kind": "image", "mime": "image/png", "age": 0}, picture)
    assert w.recv()[0]["t"] == "ack"
    info = lambda: subprocess.run(["osascript", "-e", "clipboard info"], capture_output=True, text=True).stdout
    wait("a picture on the Mac clipboard", lambda: "PNG" in info())
    print("ok  a picture from the phone lands on the Mac clipboard")
    quiet(w, 2)

    path = os.path.join(os.path.abspath(folder), "copy.png")
    open(path, "wb").write(picture)
    subprocess.run(["osascript", "-e", f'set the clipboard to (read (POSIX file "{path}") as «class PNGf»)'], check=True)
    h, p = next_clip(w)
    assert h["kind"] == "image" and p == picture
    print("ok  a picture copied on the Mac reaches the phone")

    subprocess.run(["osascript", "-l", "JavaScript", "-e", """
        ObjC.import('AppKit'); const p = $.NSPasteboard.generalPasteboard; p.clearContents;
        p.setStringForType('hunter2', 'public.utf8-plain-text'); p.setStringForType('', 'org.nspasteboard.ConcealedType');"""], check=True)
    quiet(w, 2)
    print("ok  a password manager's clip stays on the Mac")

    w.sock.close()
    time.sleep(1)
    copy("while you were away")
    time.sleep(1)
    w = phone.connect()
    assert next_clip(w)[1].decode() == "while you were away"
    w.sock.close(); time.sleep(0.5)
    w = phone.connect(); quiet(w, 2)
    print("ok  a returning phone catches up, once")
    print("ALL PASSED")
finally:
    mac.terminate()
    print("--- Mac log ---\n" + output())
