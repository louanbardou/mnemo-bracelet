#!/usr/bin/env python3
"""Local end-to-end test with real Opus frames; checks the .ogg with ffmpeg."""
import ctypes as C, hashlib, json, os, shutil, struct, subprocess, sys, tempfile, time, urllib.request, urllib.error
from ctypes.util import find_library
import numpy as np

lib = C.CDLL(find_library("opus") or "/opt/homebrew/lib/libopus.dylib")
lib.opus_encoder_create.restype = C.c_void_p
lib.opus_encode.argtypes = [C.c_void_p, C.c_char_p, C.c_int, C.c_char_p, C.c_int32]
err = C.c_int(); enc = lib.opus_encoder_create(16000, 1, 2048, C.byref(err))
seg = b"BRAS" + bytes([1, 21, 0, 0]) + struct.pack("<Q", 1795900000000)
for i in range(250):
    pcm = (np.sin(2 * np.pi * 440 * np.arange(i * 320, (i + 1) * 320) / 16000) * 8000).astype("<i2").tobytes()
    out = C.create_string_buffer(160)
    n = lib.opus_encode(enc, pcm, 320, out, 160)
    seg += struct.pack("<BHI", 1, n, i * 20) + out.raw[:n]
tmp = tempfile.mkdtemp(); open(tmp + "/token", "w").write("t" * 43)
p = subprocess.Popen([sys.executable, "server.py"], env={**os.environ, "DATA": tmp, "PORT": "3999", "MIN_FREE": "0"})
base = "http://127.0.0.1:3999/bracelet/api/segments"
name = "rec_20261128_160000_000.bseg"
def call(method="GET", url=base, data=None, token="t" * 43, sha=None):
    h = {"Authorization": "Bearer " + token}
    if data is not None:
        h["X-SHA256"] = sha or hashlib.sha256(data).hexdigest()
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data, h, method=method), timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
try:
    for _ in range(50):
        try: call(); break
        except Exception: time.sleep(0.1)
    assert call(token="x")[0] == 401
    assert call("PUT", f"{base}/{name}", seg, token="x")[0] == 401
    assert call("PUT", f"{base}/{name}", seg, sha="0" * 64)[0] == 422
    assert call("PUT", f"{base}/../token", seg)[0] == 404
    assert call("PUT", f"{base}/{name}", b"x" * 100)[0] == 400
    code, body = call("PUT", f"{base}/{name}", seg); ack = json.loads(body)
    assert code == 200 and ack["frames"] == 250 and ack["sha256"] == hashlib.sha256(seg).hexdigest()
    assert call("PUT", f"{base}/{name}", seg)[0] == 200 and json.loads(call()[1])["count"] == 1
    other = seg[:-1] + bytes([seg[-1] ^ 1])
    assert call("PUT", f"{base}/{name}", other)[0] == 200 and json.loads(call()[1])["count"] == 2
    assert open(f"{tmp}/segments/20261128/{name}", "rb").read() == seg
    ogg = f"{tmp}/segments/20261128/{name[:-5]}.ogg"
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", ogg, "-f", "s16le", "-ar", "16000", "-"], capture_output=True)
    x = np.frombuffer(r.stdout, "<i2").astype(float)
    peak = np.argmax(np.abs(np.fft.rfft(x))) * 16000 / len(x)
    assert not r.stderr and abs(len(x) / 16000 - 5.0) < 0.05 and abs(peak - 440) < 2, (r.stderr, len(x), peak)
    now = int(time.time())
    lurl = "http://127.0.0.1:3999/bracelet/api/listening"
    rep = lambda frames, session=now - 100: json.dumps({"sessions": [{"session": session, "frames": frames}]}).encode()
    assert call("PUT", lurl, rep(500), token="x")[0] == 401
    assert call("PUT", lurl, rep(500))[0] == 200 and call("PUT", lurl, rep(200))[0] == 200
    assert call("PUT", lurl, rep(1, session=5))[0] == 400 and call("PUT", lurl, b'{"sessions": 3}')[0] == 400
    import sqlite3
    assert sqlite3.connect(tmp + "/bracelet.db").execute("SELECT frames FROM listening").fetchall() == [(500,)]
    print("OK : auth, controle SHA, noms, idempotence, pas d'ecrasement, Ogg relu par ffmpeg (440 Hz, 5 s)")
finally:
    p.terminate(); shutil.rmtree(tmp)
