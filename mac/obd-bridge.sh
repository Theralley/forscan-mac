#!/bin/bash
# Host-side (macOS) half of the OBD link.
#
# Docker Desktop on macOS has NO USB passthrough, so the container cannot open
# /dev/cu.*. This exposes the adapter's serial port as a localhost TCP service
# that the container connects back to via host.docker.internal.
#
#   ./mac/obd-bridge.sh                             # auto-detect device + baud
#   ./mac/obd-bridge.sh /dev/cu.usbserial-XXXX
#   ./mac/obd-bridge.sh --baud 115200
#   ./mac/obd-bridge.sh --port 7800
#   ./mac/obd-bridge.sh --no-reattach               # stop instead of waiting on replug
#
# The adapter is found by USB vendor/product ID, not by device path - macOS
# renames a CH340 port every time it moves to a different USB socket or gains a
# USB-C hub, so the path is not an identity. Unplug the adapter mid-session and
# this waits for it and reconnects, even if it comes back on another port.
#
# Not sure of the baud rate? Run ./mac/obd-probe.py first - it finds the rate
# that produces a real ELM327 banner.
#
# Leave this running in its own terminal while FORScan is up.
set -euo pipefail

# Resolved further down: --baud > $OBD_BAUD > .obd-baud (obd-probe.py) > 38400.
BAUD="${OBD_BAUD:-}"
# NOT 7000: macOS ControlCenter (AirPlay Receiver) already listens there, and a
# naive "is the port open?" check will happily bridge FORScan to AirPlay.
PORT="${OBD_PORT:-7799}"
DEV=""
# Wait for the adapter and reconnect when it is unplugged or moved to another
# port. On by default: a re-plugged CH340 comes back under a DIFFERENT path, so
# without this the bridge is left serving a device node that no longer exists
# and every FORScan connection fails with no explanation.
REATTACH=1
REATTACH_OFF=""          # why, when it is off - so the exit message is honest
# 0 = wait forever. Seconds otherwise.
REATTACH_TIMEOUT="${OBD_REATTACH_TIMEOUT:-0}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Overridable so tests do not collide with a live bridge in the working tree.
STATE_DIR="${FSMAC_STATE_DIR:-$REPO_DIR}"
STATE="$STATE_DIR/.obd-bridge.state"
PROBE="$REPO_DIR/mac/obd-probe.py"

while [ $# -gt 0 ]; do
  case "$1" in
    --baud) BAUD="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --no-reattach) REATTACH=0; REATTACH_OFF="--no-reattach was given"; shift ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown flag: $1" >&2; exit 1 ;;
    *)  if [ -z "$DEV" ]; then DEV="$1"; else PORT="$1"; fi; shift ;;
  esac
done

case "$REATTACH_TIMEOUT" in
  ''|*[!0-9]*) echo "OBD_REATTACH_TIMEOUT must be a number: $REATTACH_TIMEOUT" >&2; exit 1 ;;
esac

# Validate BEFORE anything is interpolated into a socat address or the state
# file. fsmac re-reads that file and turns BRIDGE_PORT into a `docker run -e`
# value, so an unvalidated `--port '7799 --privileged'` would travel from here
# straight into a container flag. Reject at the boundary instead.
case "$PORT" in
  ''|*[!0-9]*) echo "--port must be a number: $PORT" >&2; exit 1 ;;
esac
[ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] \
  || { echo "--port must be 1024-65535: $PORT" >&2; exit 1; }
case "$BAUD" in
  '') ;;                                                   # unset; resolved below
  *[!0-9]*) echo "--baud must be a number: $BAUD" >&2; exit 1 ;;
esac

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

# Ask obd-probe.py which port is the adapter. It matches on USB vendor/product
# ID, which the old name-glob here could not: an ESP32 dev board enumerates as
# /dev/cu.usbmodem*, matched the glob, and turned auto-detection into "Multiple
# candidates found - pass one explicitly" the moment one was plugged in.
#
# Prints the path on stdout and nothing else, so this is safe to capture.
# There is deliberately no name-glob fallback when python3 is missing. Guessing
# from the path is precisely the bug being fixed here, and a quiet degraded mode
# would reintroduce it on exactly the machines nobody tests on. python3 is
# already required by the rest of this setup, so say so and stop.
# With "pinned", resolves ONLY the adapter whose USB identity was pinned when
# this bridge started. That distinction is the difference between a reconnect
# and a silent substitution: after a replug, "some other device that also looks
# like an adapter" must never be accepted, because reattaching is unattended and
# the far end is a live vehicle bus.
detect_device() {
  command -v python3 >/dev/null 2>&1 \
    || { echo "python3 not found - install it with: xcode-select --install" >&2
         echo "(or name the device: ./mac/obd-bridge.sh /dev/cu.usbserial-XXXX)" >&2
         return 1; }
  [ -f "$PROBE" ] || { echo "$PROBE missing" >&2; return 1; }
  # STATE_DIR passed explicitly: FSMAC_STATE_DIR is not necessarily exported by
  # whoever invoked us, and the probe must read the same pinned adapter and
  # .obd-baud that this script does.
  if [ "${1:-}" = "pinned" ]; then
    FSMAC_STATE_DIR="$STATE_DIR" python3 "$PROBE" --detect --pinned-only
  else
    FSMAC_STATE_DIR="$STATE_DIR" python3 "$PROBE" --detect
  fi
}

if [ -z "$DEV" ]; then
  DEV=$(detect_device) || exit 1
  [ -n "$DEV" ] || { echo "No OBD adapter found." >&2; exit 1; }
  echo "auto-detected $DEV"
fi

# Same reasoning as the port check: the device path lands in a socat address and
# in the state file. Restrict it to a plausible device path with no comma
# (socat's option separator), quote, or whitespace.
#
# A function, not a straight-line block, because the reattach path picks a NEW
# path after a replug and it has to clear exactly the same bar. That path comes
# out of ioreg rather than from the command line, but "it came from the system"
# is not a reason to interpolate it into a socat address unchecked.
validate_device() {
  local d="$1"
  [ -e "$d" ] || { echo "Device $d does not exist" >&2; return 1; }
  case "$d" in
    /dev/*) ;;
    *) echo "Device must be under /dev/: $d" >&2; return 1 ;;
  esac
  case "$d" in
    *[!A-Za-z0-9./_-]*) echo "Device path has unexpected characters: $d" >&2; return 1 ;;
  esac
  [ -c "$d" ] || { echo "Not a character device: $d" >&2; return 1; }
  return 0
}

validate_device "$DEV" || exit 1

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
  [ -n "${STATE_TMP:-}" ] && rm -f "$STATE_TMP"
  # Kill the forked children too, not just the listener. TCP-LISTEN:...,fork
  # spawns a child per connection, each holding /dev/cu.* open. Killing only the
  # listener orphans them; a restart then passes the port check and writes a
  # fresh state file, but every new connection fails to open the exclusive
  # device (EBUSY) - a bridge that reports "up" while being completely dead.
  # Ctrl-C only appeared to work because the terminal signals the process group.
  #
  # Both kills carry `|| true` for a reason worth keeping. pkill exits non-zero
  # when socat has no forked children, which is the NORMAL state of an idle
  # bridge - and under `set -e`, a bare `[ ... ] && { pkill; kill; }` aborted
  # cleanup right there, before the kill that actually stops socat. The bridge
  # then exited, removed its state file, and left socat holding the tty. That
  # was invisible for as long as the only way to stop the bridge was Ctrl-C in
  # its own terminal, which signals the whole process group and killed socat
  # independently of any of this.
  if [ -n "${SOCAT_PID:-}" ]; then
    pkill -P "$SOCAT_PID" 2>/dev/null || true
    kill "$SOCAT_PID" 2>/dev/null || true
  fi
  SOCAT_PID=""
  return 0
}
# HUP included: bash does not run the EXIT trap on an untrapped fatal signal, so
# closing the terminal window used to leave a stale state file behind.
#
# The signal handlers exit EXPLICITLY. A trap that merely returns hands control
# back to the line after the interrupted command, which - now that the bridge
# supervises socat in a loop - meant Ctrl-C killed socat and the loop cheerfully
# started a new one. Only the EXIT trap may fall through. cleanup is idempotent,
# so the EXIT trap running again after these is harmless.
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

# Pin this adapter's USB identity, so a reattach after a replug finds THIS unit
# and not whatever else happens to be plugged in.
#
# If it cannot be pinned there is nothing to recognise the unit BY, so reattach
# is switched off rather than left to guess. A Bluetooth dongle or a virtual
# port has no USB id; so does a device the scorer rejects.
PINNED=0
if command -v python3 >/dev/null 2>&1 && [ -f "$PROBE" ] \
   && FSMAC_STATE_DIR="$STATE_DIR" python3 "$PROBE" --remember "$DEV" >/dev/null 2>&1; then
  PINNED=1
fi
if [ "$REATTACH" -eq 1 ] && [ "$PINNED" -eq 0 ]; then
  echo "note: $DEV has no pinnable USB identity, so it cannot be recognised" >&2
  echo "      again after a replug - reconnecting is disabled for this session." >&2
  REATTACH=0
  REATTACH_OFF="$DEV has no USB identity to recognise it by"
fi

echo "OBD bridge: $DEV @ ${BAUD} baud  <-->  tcp://127.0.0.1:$PORT"
echo "Container reaches this as host.docker.internal:$PORT"
echo "Press Ctrl-C to stop."
echo

# ispeed=/ospeed= rather than the b<rate> shorthand: macOS has no B500000
# constant, so socat rejects `b500000` outright, but takes the explicit form
# because BSD speed_t values are the literal baud number.
# raw + echo=0 so no line discipline mangles the ELM327 byte stream.
# Bound to 127.0.0.1 so the car bus is never exposed to the LAN.
# max-children=1 matters more than it looks. `fork` spawns a child per
# connection and each one opens the SAME tty, so two clients would interleave
# bytes on a live CAN bus - the adapter would see a spliced command stream.
# With the cap, a second connection waits in the listen backlog instead.
start_socat() {
  socat -d \
    "TCP-LISTEN:${PORT},bind=127.0.0.1,reuseaddr,fork,max-children=1,nodelay" \
    "FILE:${DEV},raw,echo=0,nonblock,cs8,clocal=1,cread=1,ispeed=${BAUD},ospeed=${BAUD}" &
  SOCAT_PID=$!
}

# fsmac reads this to decide whether COM1 is real. Written via mktemp+mv at 0600
# so no reader ever sees a half-written file and no other user can forge one.
write_state() {
  umask 077
  STATE_TMP=$(mktemp "${STATE}.XXXXXX")
  cat > "$STATE_TMP" <<EOF
BRIDGE_PID=$SOCAT_PID
BRIDGE_PORT=$PORT
BRIDGE_DEV=$DEV
BRIDGE_BAUD=$BAUD
EOF
  mv -f "$STATE_TMP" "$STATE"
  STATE_TMP=""
}

stop_socat() {
  [ -n "${SOCAT_PID:-}" ] || return 0
  pkill -P "$SOCAT_PID" 2>/dev/null || true
  kill "$SOCAT_PID" 2>/dev/null || true
  wait "$SOCAT_PID" 2>/dev/null || true
  SOCAT_PID=""
}

# Block until the pinned adapter is back, wherever it now is. Only the resolved
# path goes to stdout; progress goes to stderr so the capture stays clean.
wait_for_adapter() {
  local waited=0 found=""
  while :; do
    found=$(detect_device pinned 2>/dev/null) || found=""
    if [ -n "$found" ] && validate_device "$found" 2>/dev/null; then
      printf '%s\n' "$found"
      return 0
    fi
    if [ "$REATTACH_TIMEOUT" -gt 0 ] && [ "$waited" -ge "$REATTACH_TIMEOUT" ]; then
      echo "no adapter came back within ${REATTACH_TIMEOUT}s - giving up" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

while :; do
  start_socat
  write_state

  # Watch both: socat dying, and the device node vanishing under it. socat with
  # `fork` opens the tty per CONNECTION, not at startup, so an unplugged adapter
  # leaves it happily accepting while every child dies - the bridge looks up and
  # is completely dead. Polling the node is what turns that into a reconnect.
  while kill -0 "$SOCAT_PID" 2>/dev/null && [ -c "$DEV" ]; do
    sleep 1
  done

  if [ -c "$DEV" ]; then
    # The device is still there, so socat exited on its own - a real error.
    # Report its status rather than looping on a broken configuration.
    RC=0; wait "$SOCAT_PID" 2>/dev/null || RC=$?
    SOCAT_PID=""
    exit "$RC"
  fi

  echo
  echo "adapter gone from $DEV (unplugged, or moved to another USB port)"
  stop_socat
  rm -f "$STATE"
  [ "$REATTACH" -eq 1 ] \
    || { echo "not reconnecting (${REATTACH_OFF:-reconnecting is off}) - stopping." >&2
         exit 1; }
  echo "waiting for it to come back..."
  DEV=$(wait_for_adapter) || exit 1
  echo "adapter back at $DEV - reconnecting"
done
