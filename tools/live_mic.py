#!/usr/bin/env python3
"""Live view of the ICS-43434 on D4 (mic_test firmware). Nothing is saved. Ctrl-C to quit."""
import argparse, glob, sys, time
import numpy as np, serial
sys.path.insert(0, str(__import__("pathlib").Path(__file__).parent))
from capture_mic import MAGIC, PAYLOAD, parse, decode

def describe(raw):
    words = np.frombuffer(raw, dtype="<u2")
    bits = np.unpackbits(words.byteswap().view(np.uint8))
    bits = bits[: len(bits) // 64 * 64].reshape(-1, 64)
    occ = bits.mean(axis=0)
    if bits.sum() == 0:
        return "RIEN : que des zeros (le micro n'envoie rien)"
    ones = int((occ > 0.98).sum())
    if 30 <= ones <= 34 and int((occ < 0.02).sum()) >= 28:
        return "COPIE DE WS : D4 recopie l'horloge, pas de son"
    value, start, _, outside = decode(raw)
    ac = value - np.median(value)
    rms = np.sqrt(np.mean(ac.astype(float) ** 2))
    db = 20 * np.log10(max(rms, 1) / (1 << 23))
    if len(np.unique(value)) < 16:
        return f"SIGNAL ANORMAL : presque constant (bit {start})"
    bar = "#" * int(np.clip((db + 100) / 2, 0, 40))
    warn = "  (bits parasites : a verifier)" if outside > 0.02 else ""
    return f"SIGNAL {db:6.1f} dBFS |{bar:<40}|{warn}"

ap = argparse.ArgumentParser()
ap.add_argument("--seconds", type=float, default=900)
a = ap.parse_args()
for port in sorted(glob.glob("/dev/cu.usbmodem*"), reverse=True):
    s = serial.Serial(port, 115200, timeout=0.1); s.dtr = True
    first, t = b"", time.time() + 4
    while not first and time.time() < t:
        first += s.read(4096)
    if MAGIC in first:
        break
    s.close()
else:
    sys.exit("pas de donnees : programme micro absent, ou capture non demarree")
print("Parle, claque des doigts. LED verte = capture active. Ctrl-C pour quitter.")
buf, end, shown = bytearray(first), time.time() + a.seconds, 0.0
try:
    while time.time() < end:
        buf += s.read(max(s.in_waiting, 4096))
        if time.time() - shown < 0.2:
            continue
        blocks, _, _ = parse(bytes(buf))
        if len(blocks) < 8:
            continue
        shown = time.time()
        print(f"\r{time.strftime('%H:%M:%S')}  {describe(b''.join(blocks[-16:])):<90}", end="", flush=True)
        buf = buf[-(12 + PAYLOAD):]
except KeyboardInterrupt:
    pass
except (OSError, serial.SerialException):
    print("\ncarte debranchee : rebranche puis relance")
finally:
    try: s.close()
    except Exception: pass
print()
