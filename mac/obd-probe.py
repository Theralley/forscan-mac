#!/usr/bin/env python3
"""Identify a USB OBD adapter on macOS and find the baud rate it actually talks at.

Why this exists: ELMconfig-style adapters (bbfly VINT-TT55502 and friends) run
their USB-serial link at 500000 baud, which is NOT a standard POSIX rate. macOS
happens to use literal speed_t values so plain termios usually takes it, but when
it doesn't we fall back to the IOKit IOSSIOSPEED ioctl. This script tries both and
tells you which baud produces a real ELM327 banner.

    ./mac/obd-probe.py                    # auto-detect device, probe all bauds
    ./mac/obd-probe.py /dev/cu.usbserial-A5XK3RJT
    ./mac/obd-probe.py --list             # just enumerate candidate devices

Stdlib only - no pip install required.
"""
import argparse
import fcntl
import glob
import os
import re
import select
import struct
import subprocess
import sys
import termios
import time

# 38400 first: that is the measured rate of a real bbfly VINT-TT55502, despite
# listings advertising "500 kbit/s" (which is the CAN bus speed, not the serial
# link). 500000 is kept in the list because some adapters genuinely do use it.
CANDIDATE_BAUDS = [38400, 115200, 500000, 9600, 230400, 57600, 2000000, 1000000]

# Noise on /dev/cu.* that is never an OBD adapter.
NOISE = re.compile(r"Bluetooth|debug-console|wlan-debug|JBL|AirPods|Elite", re.I)


def _iow(group, num, size):
    """Rebuild BSD _IOW(). Verified against <IOKit/serial/ioss.h> on macOS 26:
    IOSSIOSPEED == 0x80085402 with sizeof(speed_t) == 8."""
    return 0x80000000 | ((size & 0x1FFF) << 16) | (ord(group) << 8) | num


IOSSIOSPEED = _iow("T", 2, 8)


def usb_serial_devices():
    return [d for d in sorted(glob.glob("/dev/cu.*")) if not NOISE.search(d)]


def identify(dev):
    """Best-effort chipset identification from ioreg, so we can explain what we found."""
    name = os.path.basename(dev)
    try:
        out = subprocess.run(
            ["ioreg", "-r", "-c", "IOSerialBSDClient", "-l", "-w0"],
            capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return "unknown"
    block, found = [], False
    for line in out.splitlines():
        block.append(line)
        if name in line:
            found = True
        if found and line.strip() == "}":
            break
    ctx = "\n".join(block[-400:]).lower()
    if "ftdi" in ctx or "ft232" in ctx:
        return "FTDI (FT232R) - AppleUSBFTDI, no driver install needed"
    if "ch34" in ctx or "wch" in ctx or "1a86" in ctx:
        return "WCH CH340 - AppleUSBCHCOM, no driver install needed"
    if "usbmodem" in name:
        return "USB CDC-ACM"
    return "unknown"


def open_at(dev, baud):
    """Open dev in raw mode at `baud`, using IOSSIOSPEED if termios refuses."""
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        attrs = termios.tcgetattr(fd)
        cc = list(attrs[6])
        cc[termios.VMIN] = 0
        cc[termios.VTIME] = 0
        cflag = termios.CS8 | termios.CREAD | termios.CLOCAL
        raw = [0, 0, cflag, 0, baud, baud, cc]
        try:
            # macOS speed_t is literal, so a non-standard rate often just works.
            termios.tcsetattr(fd, termios.TCSANOW, raw)
        except Exception:
            raw[4] = raw[5] = termios.B9600
            termios.tcsetattr(fd, termios.TCSANOW, raw)
            fcntl.ioctl(fd, IOSSIOSPEED, struct.pack("L", baud))
        return fd
    except Exception:
        os.close(fd)
        raise


def talk(fd, cmd, wait=2.0):
    """Send an AT command, collect until the ELM '>' prompt or timeout."""
    termios.tcflush(fd, termios.TCIOFLUSH)
    os.write(fd, cmd)
    buf, deadline = b"", time.time() + wait
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 512)
            except OSError:
                break
            if chunk:
                buf += chunk
                if b">" in buf:
                    break
    return buf


def probe(dev, bauds):
    print(f"device : {dev}")
    print(f"chipset: {identify(dev)}")
    print()
    hits = []
    for baud in bauds:
        try:
            fd = open_at(dev, baud)
        except Exception as e:
            print(f"  {baud:>7} baud  open failed: {e}")
            continue
        try:
            # Deliberately two statements. `a and b` short-circuits: when the
            # wake-up CR draws no reply - exactly the silent-adapter case the CR
            # exists to clear - ATI was never sent at all, and the probe fell
            # through to ATZ, which needlessly RESETS the adapter.
            talk(fd, b"\r")
            resp = talk(fd, b"ATI\r")
            if not resp.strip():
                resp = talk(fd, b"ATZ\r", wait=3.0)
        finally:
            os.close(fd)
        text = resp.decode("ascii", "replace").strip()
        flat = " ".join(text.split())
        if re.search(r"ELM\s*327|OBD|v\d\.\d", text, re.I):
            print(f"  {baud:>7} baud  *** ELM327 RESPONSE ***  {flat[:60]!r}")
            hits.append(baud)
        elif flat:
            print(f"  {baud:>7} baud  noise: {flat[:50]!r}")
        else:
            print(f"  {baud:>7} baud  silence")
    print()
    if hits:
        print(f"WORKING BAUD: {hits[0]}")
        # Remember it so obd-bridge.sh defaults to the rate that actually works,
        # instead of making you retype it every session.
        try:
            repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
            with open(os.path.join(repo, ".obd-baud"), "w") as fh:
                fh.write(str(hits[0]) + "\n")
            print("Saved to .obd-baud - ./mac/obd-bridge.sh will use it by default.")
        except OSError:
            pass
        print(f"Start the bridge with:  ./mac/obd-bridge.sh {dev} --baud {hits[0]}")
        return 0
    print("No ELM327 response at any baud rate.")
    print("Checks: adapter plugged into the car AND the USB port; ignition on;")
    print("        try the other position of the HS-CAN/MS-CAN switch.")
    return 1


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("device", nargs="?", help="serial device (default: auto-detect)")
    ap.add_argument("--list", action="store_true", help="list candidate devices and exit")
    ap.add_argument("--bauds", help="comma-separated baud rates to try")
    args = ap.parse_args()

    devices = usb_serial_devices()
    if args.list:
        if not devices:
            print("No candidate USB serial devices found.")
            return 1
        for d in devices:
            print(f"{d}  [{identify(d)}]")
        return 0

    dev = args.device
    if not dev:
        if not devices:
            print("No USB serial adapter found under /dev/cu.*", file=sys.stderr)
            print("Plug the adapter in and re-run.", file=sys.stderr)
            return 1
        if len(devices) > 1:
            print("Multiple candidates - name one explicitly:", file=sys.stderr)
            for d in devices:
                print(f"  {d}  [{identify(d)}]", file=sys.stderr)
            return 1
        dev = devices[0]

    if not os.path.exists(dev):
        print(f"{dev} does not exist", file=sys.stderr)
        return 1

    bauds = [int(b) for b in args.bauds.split(",")] if args.bauds else CANDIDATE_BAUDS
    return probe(dev, bauds)


if __name__ == "__main__":
    sys.exit(main())
