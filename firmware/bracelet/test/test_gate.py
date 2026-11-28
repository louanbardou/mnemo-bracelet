#!/usr/bin/env python3
"""Synthetic scenarios for the gate. Run after building test/gate_wav."""
import subprocess, sys
import numpy as np
exe = sys.argv[1]; rng = np.random.default_rng(1); R = 16000
def db(x): return 10 ** (x / 20) * 32768
def noise(s, level): return rng.normal(0, db(level), int(s * R))
def bursts(s, level, base):
    """speech-like: 200 ms bursts separated by 100 ms pauses"""
    x = noise(s, base); t = 0
    while t + 0.2 < s:
        i = int(t * R); n = int(0.2 * R)
        x[i:i + n] += np.sin(2 * np.pi * 300 * np.arange(n) / R) * db(level) * 1.41; t += 0.3
    return x
def run(x):
    p = subprocess.run([exe], input=np.clip(x, -32768, 32767).astype("<i2").tobytes(), capture_output=True, check=True)
    return np.array([[int(v) for v in l.split()] for l in p.stdout.decode().splitlines()])
def share(out, a, b): fa, fb = int(a * R / 320), int(b * R / 320); return out[fa:fb, 0].mean()
ok = True
def check(name, value, cond):
    global ok; ok &= bool(cond); print(f"  {'ok ' if cond else 'KO '} {name}: {value:.0%}")
o = run(noise(60, -60)); check("silence stable 60 s, part gardee", share(o, 1, 60), share(o, 1, 60) < 0.01)
x = noise(30, -60); x[:2400] = noise(0.15, -20); o = run(x)
check("bruit d'allumage du micro, part gardee ensuite", share(o, 1.5, 30), share(o, 1.5, 30) < 0.01)
x = np.concatenate([noise(20, -60), bursts(10, -40, -60), noise(20, -60)]); o = run(x)
check("parole simulee, part gardee", share(o, 20, 30), share(o, 20, 30) > 0.999)
check("1 s avant la parole gardee (pre-enregistrement)", share(o, 19.1, 20), share(o, 19.1, 20) > 0.99)
check("retour au silence apres maintien", share(o, 36, 50), share(o, 36, 50) < 0.01)
for name, burst in (("claquement 0,1 s", noise(0.1, -20)), ("bruit de 1,5 s", noise(1.5, -35)), ("deux coups espaces de 1,4 s", np.concatenate([noise(0.2, -25), noise(1.4, -60), noise(0.2, -25)]))):
    x = np.concatenate([noise(20, -60), burst, noise(15, -60)]); o = run(x)
    check(f"{name} : rien d'envoye", share(o, 1, len(x) / R), share(o, 1, len(x) / R) == 0)
x = np.concatenate([noise(20, -60), bursts(1.0, -40, -60), noise(15, -60)]); o = run(x)
check("mot isole d'1 s : ignore aussi (limite assumee)", share(o, 19, 24), share(o, 19, 24) == 0)
x = np.concatenate([noise(20, -60), bursts(3.0, -40, -60), noise(15, -60)]); o = run(x)
check("phrase de 3 s : gardee depuis 1 s avant le debut", share(o, 19.1, 23), share(o, 19.1, 23) > 0.99)
wavy = np.concatenate([noise(0.5, -60 + float(v)) for v in rng.uniform(-2.5, 2.5, 120)]); o = run(wavy)
check("bruit ambiant qui varie de +/-2,5 dB pendant 60 s, part gardee", share(o, 2, 60), share(o, 2, 60) < 0.01)
wavy = np.concatenate([noise(0.5, -60 + float(v)) for v in rng.uniform(-2.5, 2.5, 120)]); o = run(wavy)
check("bruit ambiant qui varie de +/-2,5 dB pendant 60 s, part gardee", share(o, 2, 60), share(o, 2, 60) < 0.01)
x = np.concatenate([noise(20, -60), noise(60, -45)]); o = run(x)
check("nouveau bruit constant absorbe (apres 15 s)", share(o, 35, 80), share(o, 35, 80) < 0.02)
x = np.concatenate([noise(20, -45), bursts(20, -32, -45), noise(10, -45)]); o = run(x)
check("parole au-dessus d'un bruit fort", share(o, 20, 40), share(o, 20, 40) > 0.999)
x = np.concatenate([noise(10, -60), bursts(60, -42, -60)]); o = run(x)
check("parole continue 60 s jamais coupee", share(o, 10, 70), share(o, 10, 70) > 0.999)
x = np.concatenate([noise(10, -60), bursts(6, -40, -60), noise(2.5, -60), bursts(6, -40, -60)]); o = run(x)
check("pause de 2,5 s au milieu d'une conversation gardee", share(o, 16, 18.5), share(o, 16, 18.5) > 0.999)
print("OK" if ok else "ECHEC"); sys.exit(0 if ok else 1)
