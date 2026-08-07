#!/bin/bash
# Host-side (macOS) half of the OBD link.
#
# Docker Desktop on macOS has NO USB passthrough, so the container cannot open
# /dev/cu.*. This exposes the adapter's serial port as a localhost TCP service
# that the container connects back to via host.docker.internal.
#
#   ./mac/obd-bridge.sh                             # auto-detect, 500000 baud
#   ./mac/obd-bridge.sh /dev/cu.usbserial-XXXX
#   ./mac/obd-bridge.sh --baud 115200
#   ./mac/obd-bridge.sh --port 7800
#
# Not sure of the baud rate? Run ./mac/obd-probe.py first - it finds the rate
# that produces a real ELM327 banner.
#
# Leave this running in its own terminal while FORScan is up.
set -euo pipefail

# ELMconfig-style adapters (bbfly VINT-TT55502 and relatives) run their
# USB-serial link at 500000. Standard ELM327 clones are usually 38400 or 115200.
BAUD="${OBD_BAUD:-}"
# NOT 7000: macOS ControlCenter (AirPlay Receiver) already listens there, and a
# naive "is the port open?" check will happily bridge FORScan to AirPlay.
PORT="${OBD_PORT:-7799}"
DEV=""

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Overridable so tests do not collide with a live bridge in the working tree.
STATE_DIR="${FSMAC_STATE_DIR:-$REPO_DIR}"
STATE="$STATE_DIR/.obd-bridge.state"

while [ $# -gt 0 ]; do
  case "$1" in
    --baud) BAUD="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown flag: $1" >&2; exit 1 ;;
    *)  if [ -z "$DEV" ]; then DEV="$1"; else PORT="$1"; fi; shift ;;
  esac
done

# Baud precedence: --baud > $OBD_BAUD > whatever obd-probe.py discovered > 38400.
#
# 38400 is the measured rate of a real bbfly VINT-TT55502. Note that the product
# listings advertise "constant 500 kbit/s" - that is the CAN bus speed, NOT the
# USB-serial baud rate, and using it gets you silence. Always trust obd-probe.py
# over the marketing copy.
if [ -z "$BAUD" ] && [ -f "$STATE_DIR/.obd-baud" ]; then
  BAUD=$(tr -dc '0-9' < "$STATE_DIR/.obd-baud")
  [ -n "$BAUD" ] && echo "using ${BAUD} baud (remembered by obd-probe.py)"
fi
BAUD="${BAUD:-38400}"

if ! command -v socat >/dev/null 2>&1; then
  echo "socat not found. Install it with:  brew install socat" >&2
  exit 1
fi

if [ -z "$DEV" ]; then
  # OBD adapters enumerate as usbserial (FTDI/CH340/CP210x) or usbmodem (CDC).
  # NB: kept POSIX-ish - macOS still ships bash 3.2, so no mapfile/readarray.
  CANDIDATES=""
  COUNT=0
  for d in /dev/cu.*; do
    [ -e "$d" ] || continue
    case "$d" in
      *Bluetooth*|*debug-console*|*wlan-debug*|*JBL*|*AirPods*|*Elite*) continue ;;
      # NB: *usbserial* already covers wchusbserial (CH340)
      *usbserial*|*usbmodem*|*SLAB*|*OBDLink*)
        CANDIDATES="${CANDIDATES}${d}
"
        COUNT=$((COUNT + 1)) ;;
    esac
  done
  CANDIDATES=$(printf '%s' "$CANDIDATES")   # drop the trailing newline

  if [ "$COUNT" -eq 0 ]; then
    echo "No USB serial adapter found under /dev/cu.*" >&2
    echo "Plug the OBD adapter in and re-run. Currently visible:" >&2
    ls /dev/cu.* 2>/dev/null | sed 's/^/  /' >&2
    exit 1
  elif [ "$COUNT" -gt 1 ]; then
    echo "Multiple candidates found - pass one explicitly:" >&2
    printf '%s\n' "$CANDIDATES" | sed 's/^/  /' >&2
    echo "(./mac/obd-probe.py --list identifies the chipsets)" >&2
    exit 1
  fi
  DEV=$(printf '%s\n' "$CANDIDATES" | head -1)
fi

[ -e "$DEV" ] || { echo "Device $DEV does not exist" >&2; exit 1; }

# Refuse to share a port with an unrelated service - see the AirPlay note above.
if nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1; then
  echo "Port $PORT is already in use:" >&2
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | sed 's/^/  /' >&2
  echo >&2
  echo "Use another port:  ./mac/obd-bridge.sh $DEV --port 7800" >&2
  exit 1
fi

cleanup() {
  rm -f "$STATE"
  # Kill the forked children too, not just the listener. TCP-LISTEN:...,fork
  # spawns a child per connection, each holding /dev/cu.* open. Killing only the
  # listener orphans them; a restart then passes the port check and writes a
  # fresh state file, but every new connection fails to open the exclusive
  # device (EBUSY) - a bridge that reports "up" while being completely dead.
  # Ctrl-C only appeared to work because the terminal signals the process group.
  [ -n "${SOCAT_PID:-}" ] && { pkill -P "$SOCAT_PID" 2>/dev/null; kill "$SOCAT_PID" 2>/dev/null; }
  return 0
}
# HUP included: bash does not run the EXIT trap on an untrapped fatal signal, so
# closing the terminal window used to leave a stale state file behind.
trap cleanup EXIT INT TERM HUP

echo "OBD bridge: $DEV @ ${BAUD} baud  <-->  tcp://127.0.0.1:$PORT"
echo "Container reaches this as host.docker.internal:$PORT"
echo "Press Ctrl-C to stop."
echo

# ispeed=/ospeed= rather than the b<rate> shorthand: macOS has no B500000
# constant, so socat rejects `b500000` outright, but takes the explicit form
# because BSD speed_t values are the literal baud number.
# raw + echo=0 so no line discipline mangles the ELM327 byte stream.
# Bound to 127.0.0.1 so the car bus is never exposed to the LAN.
socat -d \
  "TCP-LISTEN:${PORT},bind=127.0.0.1,reuseaddr,fork,nodelay" \
  "FILE:${DEV},raw,echo=0,nonblock,cs8,clocal=1,cread=1,ispeed=${BAUD},ospeed=${BAUD}" &
SOCAT_PID=$!

# fsmac reads this to decide whether COM1 is real.
cat > "$STATE" <<EOF
BRIDGE_PID=$SOCAT_PID
BRIDGE_PORT=$PORT
BRIDGE_DEV=$DEV
BRIDGE_BAUD=$BAUD
EOF

wait "$SOCAT_PID"
