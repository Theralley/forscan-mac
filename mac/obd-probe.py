#!/usr/bin/env python3
"""Identify a USB OBD adapter on macOS and find the baud rate it actually talks at.

Why this exists: nothing on the adapter or its packaging tells you the serial
rate, and the ELMconfig-style listings actively mislead - "constant 500 kbit/s"
is the CAN bus speed, not the USB-serial link. A real bbfly VINT-TT55502
measured 38400. Guessing wrong just gets you silence, which looks identical to
a dead adapter.

Some adapters do use non-standard rates that are not POSIX B* constants. macOS
speed_t values are literal, so plain termios usually takes them; when it does
not, this falls back to the IOKit IOSSIOSPEED ioctl.

Adapters are found by USB vendor/product ID, never by device path: macOS names
a CH340 port after the USB socket it is in, so the path changes every time the
adapter moves port or gains a USB-C hub. Probing one successfully pins its USB
identity, after which auto-detection finds it wherever it is plugged in.

    ./mac/obd-probe.py                    # auto-detect device, probe all bauds
    ./mac/obd-probe.py /dev/cu.usbserial-A5XK3RJT
    ./mac/obd-probe.py --list             # enumerate ports and how each is judged
    ./mac/obd-probe.py --detect           # print the adapter's path, nothing else
    ./mac/obd-probe.py --remember DEV     # pin DEV's USB identity as the adapter
    ./mac/obd-probe.py --forget           # unpin it
    ./mac/obd-probe.py --no-reset         # never send ATZ (see below)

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

# Shape check for a path the user names explicitly. Allowlist, not denylist: a
# denylist of known-noisy names ("Bluetooth", "JBL", ...) fails open, and a typo
# would send AT commands at eight baud rates to whatever it landed on.
# usbserial covers FTDI/CH340 (incl. wchusbserial) and CP210x; usbmodem is CDC.
#
# This is NOT how auto-detection picks a device - see the identity notes below.
ADAPTER = re.compile(r"/dev/cu\.(usbserial|usbmodem|SLAB|OBDLink)", re.I)


# ---------------------------------------------------------------------------
# Adapter identity
#
# macOS names a USB serial port after the chip's serial number when it has one,
# and after the port's USB *location* when it does not. A CH340 - the chip in
# most cheap ELM327 clones - has no serial number, so /dev/cu.usbserial-1140
# becomes /dev/cu.usbserial-202310 the moment the adapter moves to a different
# socket or gains a USB-C hub in front of it. The path is not an identity, and
# matching on one is why "it worked yesterday" turns into "no adapter found".
#
# The USB vendor/product ID is stable across all of that, so that is the key
# everything below matches on. Names are only ever a tie-breaker.
#
# The second half of the problem is that the old name-glob could not tell an
# OBD adapter from anything else that enumerates as a serial port. An ESP32 dev
# board presents /dev/cu.usbmodemXXXXXXX, matched *usbmodem*, and turned
# auto-detection into "Multiple candidates found - pass one explicitly". VID/PID
# separates them cleanly: one is a USB-serial bridge chip, the other is a JTAG
# debug unit.
# ---------------------------------------------------------------------------

# The chips that USB OBD adapters are actually built on.
SERIAL_BRIDGE_CHIPS = {
    (0x0403, 0x6001): "FTDI FT232R",
    (0x0403, 0x6010): "FTDI FT2232",
    (0x0403, 0x6015): "FTDI FT231X",
    (0x1A86, 0x7523): "WCH CH340",
    (0x1A86, 0x5523): "WCH CH341",
    (0x1A86, 0x55D4): "WCH CH9102",
    (0x10C4, 0xEA60): "Silicon Labs CP2102",
    (0x10C4, 0xEA70): "Silicon Labs CP2105",
    (0x067B, 0x2303): "Prolific PL2303",
}
SERIAL_BRIDGE_VENDORS = {
    0x0403: "FTDI",
    0x1A86: "WCH",
    0x10C4: "Silicon Labs",
    0x067B: "Prolific",
}

# Serial ports that are definitely not a car adapter. These enumerate exactly
# like one, so leaving them merely un-preferred is not enough - an ESP32 next to
# a real adapter has to lose outright, not create a tie.
DEV_BOARD_VENDORS = {
    0x303A: "Espressif dev board",
    0x2E8A: "Raspberry Pi (Pico)",
    0x0483: "STMicroelectronics (ST-Link)",
    0x1366: "SEGGER J-Link",
    0x239A: "Adafruit board",
    0x2341: "Arduino",
    0x1B4F: "SparkFun board",
    0x0D28: "ARM mbed / DAPLink",
    0x05AC: "Apple",
}

OBD_NAME = re.compile(
    r"obd|elm\s*-?327|obdlink|scantool|vgate|vlinker|viecar|veepeak|bafx"
    r"|konnwei|autel|forscan|bbfly|vint-tt|vpecker|panlong", re.I)
DEV_BOARD_NAME = re.compile(
    r"jtag|debug|st-?link|j-?link|cmsis-dap|picoprobe|bootloader|dfu", re.I)

# Scores. The gap between LIKELY and POSSIBLE is what lets a known bridge chip
# beat a bare CDC port without either of them beating an explicit OBD name.
SCORE_NAMED_OBD = 100
SCORE_BRIDGE_CHIP = 50
SCORE_UNKNOWN_CDC = 10
SCORE_DEV_BOARD = -100
LIKELY = SCORE_BRIDGE_CHIP


def state_dir():
    """Where .obd-baud / .obd-adapter / .obd-bridge.state live.

    Honours FSMAC_STATE_DIR like fsmac and obd-bridge.sh do, so a test run does
    not read or clobber the state of a live bridge in the working tree.
    """
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return os.environ.get("FSMAC_STATE_DIR", repo)


_PROP = re.compile(r'^"([^"]+)"\s*=\s*(.*)$')
_NODE = re.compile(r"^\+-o (.*?)\s+<class ([^,>]+)")
# Read off the USB device node, never merged across nodes - see the warning in
# parse_ioreg about which node these belong to.
_IDENTITY = ("idVendor", "idProduct", "USB Vendor Name",
             "USB Product Name", "USB Serial Number", "locationID")
# The IOKit class of a whole USB device, as opposed to one of its interfaces or
# the driver bound to them.
_USB_DEVICE_CLASS = "IOUSBHostDevice"


def _unquote(v):
    v = v.strip()
    return v[1:-1] if len(v) >= 2 and v.startswith('"') and v.endswith('"') else v


def usb_serial_ports():
    """Every /dev/cu.* hanging off a USB device, with that device's identity.

    Parses `ioreg -l` TEXT rather than the `-a` plist on purpose. plistlib
    imports pyexpat, and a Homebrew python built against a different libexpat
    cannot even import the module - python 3.14.6 from brew fails outright on
    macOS 26 with "Symbol not found: _XML_SetAllocTrackerActivationThreshold".
    `plutil -convert json` is no escape either: ioreg emits <data> values, which
    have no JSON form. Text is the format that always parses.

    The format is regular: a node line "<prefix>+-o Name  <class ...>" followed
    by its property block, then its children indented two columns further. Depth
    is the column the "+-o" sits at.
    """
    # A failure here is NOT the same as "nothing is plugged in". Reporting it as
    # such sends someone off to re-seat hardware that is already seated.
    # returncode is checked as well as the exception: a non-zero exit is not an
    # exception, it is a successful run with empty output, which parses as zero
    # devices and reads exactly like an empty USB bus.
    try:
        proc = subprocess.run(
            ["ioreg", "-p", "IOService", "-r", "-c", "IOUSBHostDevice", "-l", "-w0"],
            capture_output=True, text=True, timeout=15)
    except Exception as e:
        raise IoregUnavailable("could not run ioreg (%s)" % e)
    if proc.returncode != 0:
        raise IoregUnavailable("ioreg exited %d: %s" % (
            proc.returncode, " ".join((proc.stderr or "").split())[:120]))
    return parse_ioreg(proc.stdout)


class IoregUnavailable(Exception):
    """ioreg could not be run at all - distinct from it finding no devices."""


def parse_ioreg(out):
    """Split out from usb_serial_ports() so tests can feed it a captured tree.

    Identity comes from the nearest enclosing IOUSBHostDevice and from NOTHING
    else. An earlier version inherited properties down the whole tree, which
    quietly attributed the parent HUB's identity to the adapter: a CH340
    publishes no vendor-name descriptor, so /dev/cu.usbserial-1140 came back as
    vendor "GenesysLogic" - the USB-C hub it was plugged into. Two ways that
    bites. A hub that reports a serial number donates it to the adapter, so the
    pinned identity is really the hub's and stops matching the moment the
    adapter is moved to a different hub - defeating the one thing the pin is
    for. And the hub's NAME reaches classify(), where a dock with "debug" in its
    product string would score a perfectly good adapter as a dev board.

    Interface and driver nodes repeat idVendor/idProduct but carry no serial
    number, so anchoring on the device node is also what makes the serial
    readable at all.
    """
    ports = []
    stack = []                    # [(column of "+-o", class name, own props)]
    for line in out.splitlines():
        marker = line.find("+-o ")
        # The tree prefix is only "|" and spaces; anything else means "+-o "
        # appeared inside a value rather than starting a node.
        if marker >= 0 and not line[:marker].strip(" |"):
            while stack and stack[-1][0] >= marker:
                stack.pop()
            node = _NODE.match(line[marker:])
            stack.append((marker, node.group(2) if node else "", {}))
            continue
        if not stack:
            continue
        # Anchored at the start of the property, so the keys inside an inline
        # dict value - "IOMatchedPersonality" = {"idVendor"=6790,...} - cannot
        # be mistaken for the node's own idVendor.
        m = _PROP.match(line.lstrip(" |"))
        if not m:
            continue
        key, raw = m.group(1), m.group(2)
        if key in _IDENTITY:
            stack[-1][2][key] = _unquote(raw)
        elif key == "IOCalloutDevice":
            props = _nearest_usb_device(stack)
            ports.append({
                "dev": _unquote(raw),
                "vid": _as_int(props.get("idVendor")),
                "pid": _as_int(props.get("idProduct")),
                "vendor": props.get("USB Vendor Name", ""),
                "product": props.get("USB Product Name", ""),
                "serial": props.get("USB Serial Number", ""),
                "location": props.get("locationID", ""),
            })
    return ports


def _nearest_usb_device(stack):
    """Properties of the closest IOUSBHostDevice ancestor, or {} if there is none."""
    for _, cls, props in reversed(stack):
        if cls == _USB_DEVICE_CLASS:
            return props
    return {}


def _as_int(v):
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def classify(port):
    """Score a port as an OBD adapter, with a human-readable reason."""
    vid, pid = port.get("vid"), port.get("pid")
    names = "%s %s %s" % (port.get("vendor", ""), port.get("product", ""),
                          os.path.basename(port.get("dev", "")))

    if OBD_NAME.search(names):
        return SCORE_NAMED_OBD, "identifies itself as an OBD adapter"
    if vid in DEV_BOARD_VENDORS:
        return SCORE_DEV_BOARD, "%s, not a car adapter" % DEV_BOARD_VENDORS[vid]
    if DEV_BOARD_NAME.search(names):
        return SCORE_DEV_BOARD, "looks like a debug/dev-board port"
    if (vid, pid) in SERIAL_BRIDGE_CHIPS:
        return SCORE_BRIDGE_CHIP, SERIAL_BRIDGE_CHIPS[(vid, pid)]
    if vid in SERIAL_BRIDGE_VENDORS:
        return SCORE_BRIDGE_CHIP, "%s USB-serial bridge" % SERIAL_BRIDGE_VENDORS[vid]
    if vid is None:
        return SCORE_UNKNOWN_CDC, "serial port with no USB identity"
    return SCORE_UNKNOWN_CDC, "unrecognised USB serial device"


def non_usb_obd_ports():
    """Bluetooth ELM327 dongles pair as an RFCOMM port with no USB parent.

    They are worth finding - a paired dongle shows up as something like
    /dev/cu.OBDII-SPPDev - but ONLY when the name says OBD. Everything else
    without a USB parent (JBL speakers, Bluetooth-Incoming-Port, wlan-debug) is
    noise that must never be probed.
    """
    seen = set()
    out = []
    for d in sorted(glob.glob("/dev/cu.*")):
        if d in seen or not OBD_NAME.search(os.path.basename(d)):
            continue
        seen.add(d)
        out.append({"dev": d, "vid": None, "pid": None, "vendor": "",
                    "product": "", "serial": "", "location": ""})
    return out


def candidates():
    """Every serial port that could be the adapter, best first."""
    usb = usb_serial_ports()
    known = {p["dev"] for p in usb}
    ports = usb + [p for p in non_usb_obd_ports() if p["dev"] not in known]
    for p in ports:
        p["score"], p["reason"] = classify(p)
        p["chip"] = p["reason"]
    # Stable order: best score first, then by path so output does not shuffle
    # between runs for equally-ranked devices.
    ports.sort(key=lambda p: (-p["score"], p["dev"]))
    return ports


# --- remembered adapter ----------------------------------------------------
#
# Auto-detection above is enough when exactly one plausible adapter is plugged
# in. Pinning the identity covers the rest: two CH340 devices on the same Mac,
# or an adapter whose chip is not in the table and only ever scores "possible".
# It records WHICH unit, never which port - that is the entire point.

ADAPTER_STATE = ".obd-adapter"
_ADAPTER_KEYS = ("ADAPTER_VID", "ADAPTER_PID", "ADAPTER_SERIAL", "ADAPTER_LABEL")


def remembered_adapter():
    """Parsed, never sourced - same reasoning as fsmac's .obd-bridge.state."""
    path = os.path.join(state_dir(), ADAPTER_STATE)
    kv = {}
    try:
        with open(path) as fh:
            for line in fh:
                line = line.strip()
                if not line or "=" not in line:
                    continue
                key, val = line.split("=", 1)
                if key not in _ADAPTER_KEYS:
                    return {}                  # unknown key: reject the lot
                kv[key] = val
    except OSError:
        return {}
    if not kv.get("ADAPTER_VID") or not kv.get("ADAPTER_PID"):
        return {}
    return kv


def remember_adapter(port):
    path = os.path.join(state_dir(), ADAPTER_STATE)
    label = (port.get("product") or port.get("chip") or "").replace("\n", " ")
    body = "".join("%s=%s\n" % (k, v) for k, v in (
        ("ADAPTER_VID", port.get("vid") if port.get("vid") is not None else ""),
        ("ADAPTER_PID", port.get("pid") if port.get("pid") is not None else ""),
        ("ADAPTER_SERIAL", port.get("serial", "")),
        ("ADAPTER_LABEL", label),
    ))
    try:
        with open(path, "w") as fh:
            fh.write(body)
        return True
    except OSError:
        return False


def forget_adapter():
    try:
        os.remove(os.path.join(state_dir(), ADAPTER_STATE))
        return True
    except OSError:
        return False


def matches_remembered(port, kv):
    if not kv:
        return False
    if str(port.get("vid")) != kv.get("ADAPTER_VID"):
        return False
    if str(port.get("pid")) != kv.get("ADAPTER_PID"):
        return False
    # Only compare serials when the remembered unit HAD one. A CH340 reports
    # none, so requiring a match would make every remembered CH340 unfindable.
    want = kv.get("ADAPTER_SERIAL", "")
    return not want or want == port.get("serial", "")


class NoAdapter(Exception):
    """Raised with a ready-to-print explanation - never a bare 'not found'."""


def resolve_device(ports=None, pinned_only=False):
    """Pick the one adapter, or explain precisely why it cannot be picked.

    pinned_only is for RECONNECTING to an adapter that was already in use, and
    it removes the fall-back-to-scoring behaviour below. The bridge reattaches
    unattended after a replug, so "the unit I was serving is gone, here is a
    different one that also looks like an adapter" is not an acceptable answer:
    it would resume writing AT commands to hardware nobody selected, on a live
    vehicle bus. Refusing and saying so is the only safe result.
    """
    # Sorted here as well as in candidates(): the "best" checks below index
    # position 0, and a caller passing an unordered list would silently get the
    # wrong device rather than an error.
    ports = candidates() if ports is None else sorted(
        ports, key=lambda p: (-p["score"], p["dev"]))
    kv = remembered_adapter()

    if kv:
        # score > 0 even for a pinned unit. A CH340 reports no serial number, so
        # a pin is really just "some 1a86:7523" - and the next 1a86:7523 to be
        # plugged in might be an Arduino clone or an RS485 dongle. The pin
        # decides BETWEEN plausible adapters; it does not promote something the
        # scorer has already ruled out into one.
        pinned = [p for p in ports if p["score"] > 0 and matches_remembered(p, kv)]
        if len(pinned) == 1:
            return pinned[0], "remembered adapter (%s)" % (
                kv.get("ADAPTER_LABEL") or _vidpid(pinned[0]))
        if len(pinned) > 1:
            raise NoAdapter(
                "Two devices match the remembered adapter %s:\n%s\n"
                "Name one explicitly, or run --forget to drop the pin."
                % (_vidpid(pinned[0]), _table(pinned)))
        if pinned_only:
            raise NoAdapter(
                "The adapter that was in use (%s) is not plugged in."
                % (kv.get("ADAPTER_LABEL") or "%s:%s"
                   % (kv.get("ADAPTER_VID"), kv.get("ADAPTER_PID"))))
        # Remembered but absent: fall through to scoring rather than failing.
        # The usual cause is simply a different adapter being plugged in today.
    elif pinned_only:
        raise NoAdapter(
            "No adapter identity was pinned, so there is nothing to reconnect to.")

    usable = [p for p in ports if p["score"] > 0]
    if not usable:
        raise NoAdapter(
            "No OBD adapter found.\n"
            + (("Serial ports that were rejected:\n" + _table(ports))
               if ports else "No USB serial ports are plugged in at all.")
            + "\nPlug the adapter in and re-run, or name its path explicitly.")

    best = usable[0]["score"]
    tied = [p for p in usable if p["score"] == best]
    if len(tied) > 1:
        raise NoAdapter(
            "More than one device could be the adapter - name one explicitly:\n"
            + _table(tied)
            + "\nOnce it is probed successfully the choice is remembered, and\n"
              "moving it to another USB port will not need naming again.")
    return usable[0], usable[0]["reason"]


def _vidpid(p):
    if p.get("vid") is None:
        return "no USB id"
    return "%04x:%04x" % (p["vid"], p["pid"] or 0)


def _table(ports):
    return "".join("  %-28s %-11s %s\n" % (p["dev"], _vidpid(p), p.get("reason", ""))
                   for p in ports)


def identify(dev):
    """Human-readable chipset for a device path, for the probe header."""
    try:
        ports = candidates()
    except IoregUnavailable:
        return "unknown"          # cosmetic here; the probe itself still runs
    for p in ports:
        if p["dev"] == dev:
            return "%s [%s]" % (p["reason"], _vidpid(p))
    return "unknown"


def _iow(group, num, size):
    """Rebuild BSD _IOW(). Verified against <IOKit/serial/ioss.h> on macOS 26:
    IOSSIOSPEED == 0x80085402 with sizeof(speed_t) == 8."""
    return 0x80000000 | ((size & 0x1FFF) << 16) | (ord(group) << 8) | num


IOSSIOSPEED = _iow("T", 2, 8)


def bridge_owns_device(dev):
    """True if a live obd-bridge.sh is serving `dev`.

    Probing behind a running bridge means two processes writing AT commands to
    the same adapter, which on a live CAN bus produces one spliced command
    stream. The symptom is intermittent garbage, not an obvious error, so this
    is checked up front rather than left to fail loudly later.
    """
    state = os.path.join(state_dir(), ".obd-bridge.state")
    try:
        with open(state) as fh:
            kv = dict(
                line.strip().split("=", 1)
                for line in fh
                if "=" in line
            )
    except OSError:
        return False
    if kv.get("BRIDGE_DEV") != dev:
        return False
    try:
        os.kill(int(kv.get("BRIDGE_PID", "0")), 0)     # signal 0 = liveness only
    except (ValueError, OSError):
        return False                                    # stale file, not a live bridge
    return True


def open_at(dev, baud):
    """Open dev in raw mode at `baud`, using IOSSIOSPEED if termios refuses."""
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        # Keep anyone else OUT for the duration of the probe. Note what this
        # does not do: on macOS TIOCEXCL succeeds even when another process
        # already has the device open (verified - socat holding it does not
        # make this fail), so it cannot be used to detect a running bridge.
        # That check lives in bridge_owns_device() and happens before we get
        # here.
        try:
            fcntl.ioctl(fd, termios.TIOCEXCL)
        except OSError:
            pass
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


def probe(dev, bauds, allow_reset=True):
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
            # ATZ is a full adapter reset. It is on by default because it is
            # what actually detected the bbfly here (ATI alone stayed silent),
            # but --no-reset exists for anyone probing next to a live session
            # they would rather not drop.
            if not resp.strip() and allow_reset:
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
        # instead of making you retype it every session. state_dir() rather than
        # the repo root: obd-bridge.sh reads it from FSMAC_STATE_DIR, and the two
        # used to disagree whenever that was set.
        try:
            with open(os.path.join(state_dir(), ".obd-baud"), "w") as fh:
                fh.write(str(hits[0]) + "\n")
            print("Saved to .obd-baud - ./mac/obd-bridge.sh will use it by default.")
        except OSError:
            pass
        # An ELM327 answered on this device, so it is the adapter - pin the USB
        # identity. This is what survives moving it to another port: the path
        # will be different next time, the vendor/product ID will not.
        port = next((p for p in candidates() if p["dev"] == dev), None)
        if port and port.get("vid") is not None and remember_adapter(port):
            print(f"Remembered adapter {_vidpid(port)} - auto-detection will find "
                  "it on any USB port from now on.")
        print(f"Start the bridge with:  ./mac/obd-bridge.sh --baud {hits[0]}")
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
    ap.add_argument("--detect", action="store_true",
                    help="print just the adapter's current path and exit (for scripts)")
    ap.add_argument("--pinned-only", action="store_true",
                    help="with --detect, resolve ONLY the pinned adapter and never "
                         "settle for a different one (used when reconnecting)")
    ap.add_argument("--remember", metavar="DEV",
                    help="pin DEV's USB identity as the adapter and exit")
    ap.add_argument("--forget", action="store_true",
                    help="drop the pinned adapter identity and exit")
    ap.add_argument("--bauds", help="comma-separated baud rates to try")
    ap.add_argument("--no-reset", action="store_true",
                    help="never send ATZ (does not reset the adapter mid-session)")
    ap.add_argument("--force", action="store_true",
                    help="probe even while ./mac/obd-bridge.sh is serving the device")
    args = ap.parse_args()

    # Validated before device resolution so a typo in --bauds is reported as a
    # typo, not masked by whatever the device search happens to complain about.
    if args.bauds:
        try:
            bauds = [int(b) for b in args.bauds.split(",") if b.strip()]
        except ValueError:
            print(f"--bauds must be comma-separated numbers: {args.bauds}", file=sys.stderr)
            return 1
        if not bauds or any(b <= 0 for b in bauds):
            print("--bauds must be positive numbers", file=sys.stderr)
            return 1
    else:
        bauds = CANDIDATE_BAUDS

    if args.forget:
        print("Forgot the pinned adapter." if forget_adapter()
              else "No adapter was pinned.")
        return 0

    try:
        ports = candidates()
    except IoregUnavailable as e:
        # Never let this read as "nothing is plugged in" - see usb_serial_ports.
        print(str(e), file=sys.stderr)
        print("Adapters cannot be identified until that works. Name the device "
              "explicitly to carry on.", file=sys.stderr)
        return 1

    if args.remember:
        port = next((p for p in ports if p["dev"] == args.remember), None)
        if port is None:
            print(f"{args.remember} is not a serial port on this Mac.", file=sys.stderr)
            return 1
        if port.get("vid") is None:
            print(f"{args.remember} has no USB identity to pin (Bluetooth or "
                  "virtual port) - it has to be named explicitly each time.",
                  file=sys.stderr)
            return 1
        if not remember_adapter(port):
            print(f"Could not write {ADAPTER_STATE}.", file=sys.stderr)
            return 1
        print(f"Pinned {port['dev']} ({_vidpid(port)}) as the adapter.")
        return 0

    if args.list:
        if not ports:
            print("No serial ports found.")
            return 1
        kv = remembered_adapter()
        for p in ports:
            mark = "*" if matches_remembered(p, kv) else \
                   "+" if p["score"] >= LIKELY else \
                   "?" if p["score"] > 0 else "-"
            print(f"{mark} {p['dev']:<28} {_vidpid(p):<11} {p['reason']}")
        print("\n* pinned   + likely adapter   ? possible   - ignored")
        if kv and not any(matches_remembered(p, kv) for p in ports):
            print(f"(pinned adapter {kv['ADAPTER_VID']}:{kv['ADAPTER_PID']} "
                  "is not plugged in)")
        return 0

    dev = args.device
    if not dev:
        try:
            port, why = resolve_device(ports, pinned_only=args.pinned_only)
        except NoAdapter as e:
            print(str(e), file=sys.stderr)
            return 1
        dev = port["dev"]
        if args.detect:
            print(dev)              # the ONLY thing on stdout, so `$(...)` works
            return 0
        print(f"auto-detected {dev} - {why}")
    elif args.detect:
        print(dev)
        return 0

    if not os.path.exists(dev):
        print(f"{dev} does not exist", file=sys.stderr)
        return 1
    # An explicitly named device skips detection, so check it here instead -
    # probing writes AT commands, and a mistyped path should not send them to a
    # random file or a terminal. Either the path looks like a USB serial port,
    # or detection already recognised it (which is how a Bluetooth dongle named
    # /dev/cu.OBDII-SPPDev gets through).
    if not ADAPTER.match(dev) and not any(
            p["dev"] == dev and p["score"] > 0 for p in ports):
        print(f"{dev} does not look like a USB serial adapter "
              "(expected /dev/cu.usbserial*, usbmodem*, SLAB*, OBDLink*)", file=sys.stderr)
        return 1

    if bridge_owns_device(dev) and not args.force:
        print(f"./mac/obd-bridge.sh is already serving {dev}.", file=sys.stderr)
        print("Probing now would put two writers on one adapter. Stop the bridge "
              "(Ctrl-C in its terminal) and re-run, or pass --force.", file=sys.stderr)
        return 1

    return probe(dev, bauds, allow_reset=not args.no_reset)


if __name__ == "__main__":
    sys.exit(main())
