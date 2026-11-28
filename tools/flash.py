#!/usr/bin/env python3
"""flash.py IMAGE.uf2 "USB product name": reboot to UF2 disk (if needed), copy, wait."""
import os, subprocess, sys, time
img, name = sys.argv[1], sys.argv[2]
disk = "/Volumes/XIAO-SENSE"
if not os.path.exists(disk + "/INFO_UF2.TXT"):
    subprocess.run([sys.executable, os.path.join(os.path.dirname(__file__), "to_bootloader.py")], check=True)
time.sleep(0.5)
subprocess.run(["cp", "-X", img, disk + "/"], capture_output=True)  # I/O error at reboot is expected
for _ in range(80):
    if name in subprocess.run(["ioreg", "-p", "IOUSB", "-l", "-w0"], capture_output=True, text=True).stdout:
        time.sleep(1.5); print("flashed:", name); sys.exit(0)
    time.sleep(0.25)
sys.exit("board did not come back as " + name)
