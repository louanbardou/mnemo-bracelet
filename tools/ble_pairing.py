#!/usr/bin/env python3
"""Over USB: 'open' a 2-minute pairing window, or 'erase' all paired devices."""
import glob, sys, time, serial
baud = {"open": 4800, "erase": 2400}.get(sys.argv[1] if len(sys.argv) > 1 else "")
ports = sorted(glob.glob("/dev/cu.usbmodem*"))
if not baud or not ports:
    sys.exit("usage: ble_pairing.py open|erase (carte branchee en USB)")
for p in ports:
    try:
        s = serial.Serial(p, baud, timeout=0.2); time.sleep(0.8); s.close()
    except (OSError, serial.SerialException):
        pass
print("fenetre d'appairage ouverte pour 2 minutes" if baud == 4800 else "appareils appaires effaces, carte redemarree")
