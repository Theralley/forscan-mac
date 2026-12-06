#!/bin/bash
# Container entrypoint for the macOS flavour.
#
# Starts a private X server + VNC inside the container (no XQuartz needed on the
# Mac), optionally bridges a host TCP port to a Windows COM port, then runs the
# requested MODE.
#
#   MODE=install   silent-install FORScan into the persistent wine prefix
#   MODE=run       launch FORScan
#   MODE=winecfg   launch winecfg
#   MODE=shell     drop to bash (debugging)
set -uo pipefail

MODE="${MODE:-run}"
# WxH only - the depth is fixed at 24. Change live from the VNC client, or with
# `./mac/fsmac resize 1920x1080`.
GEOMETRY="${GEOMETRY:-1440x900}"
export WINEARCH=win32
export WINEPREFIX=/home/forscan/.wine
export WINEDEBUG="${WINEDEBUG:--all}"
export DISPLAY=:0

log() { echo "[entrypoint] $*"; }

# ---------------------------------------------------------------- X + VNC ---
# We run as uid 1000, and Xvfb cannot create /tmp/.X11-unix itself without root
# (it prints a scary-looking _XSERVTransmkdir error). /tmp is 1777, so just make
# it ourselves and the warning goes away.
mkdir -p /tmp/.X11-unix 2>/dev/null || true

# Xvnc is both the X server and the VNC server. Unlike Xvfb it implements RandR
# desktop resizing, so a client can change the resolution live (that is what
# noVNC's "Remote Resizing" drives). Binds inside the container only; the host
# publishes it on 127.0.0.1.
log "starting Xvnc on ${DISPLAY} (${GEOMETRY})"
# NB: deliberately NOT -localhost yes. Docker publishes ports to the container's
# IP, so binding to the container's loopback would break `fsmac vnc` entirely.
# Reachability from other containers is handled at the network layer instead -
# fsmac puts this on its own bridge network (see cmd_run).
Xvnc "$DISPLAY" \
  -geometry "$GEOMETRY" -depth 24 \
  -rfbport 5900 -SecurityTypes None -AlwaysShared \
  -desktop "FORScan" -AcceptSetDesktopSize=1 \
  >/tmp/xvnc.log 2>&1 &
XVNC_PID=$!

for _ in $(seq 1 60); do
  xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 && break
  sleep 0.25
done
if ! xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; then
  log "FATAL: Xvnc failed to come up"; tail -20 /tmp/xvnc.log; exit 1
fi
log "Xvnc listening on :5900 (pid $XVNC_PID)"

# Without a window manager FORScan has no titlebar, so it cannot be moved,
# resized or maximised - which makes a bigger desktop useless.
openbox >/tmp/openbox.log 2>&1 &
log "openbox window manager started"

if [ -d /usr/share/novnc ]; then
  # --auth-plugin ExpectOrigin is NOT optional here. Same-origin policy does not
  # apply to WebSockets: the browser will happily send the connection and the
  # server must reject it. Without this, any page in any open tab can do
  #   new WebSocket("ws://127.0.0.1:6081/websockify")
  # and speak raw RFB to a passwordless VNC server driving FORScan - with COM1
  # wired to a vehicle's CAN bus. Verified: a handshake carrying
  # `Origin: http://evil.example.com` was answered with 101 Switching Protocols.
  # Listens on 0.0.0.0 because Docker publishes to the container IP - binding the
  # container's loopback would break the published port. Cross-container reach is
  # handled by putting this on its own network (see fsmac cmd_run).
  #
  # ExpectOrigin does an exact string match against a whitespace-separated list
  # (websockify splits --auth-source), so the list has to name every spelling of
  # "this machine" a browser might send. Miss one and the page loads fine but the
  # WebSocket 403s, which presents as "connecting..." forever rather than as an
  # error anyone can act on. This is not a weakening: localhost and 127.0.0.1 are
  # the same origin to the user, and evil.example.com still matches nothing.
  NOVNC_ORIGIN="${NOVNC_ORIGIN:-http://127.0.0.1:6081 http://localhost:6081 http://[::1]:6081}"
  websockify --web /usr/share/novnc \
    --auth-plugin ExpectOrigin \
    --auth-source "$NOVNC_ORIGIN" \
    6080 127.0.0.1:5900 >/dev/null 2>&1 &
  log "noVNC (browser) on :6080, origin-locked to: $NOVNC_ORIGIN"
fi

# ------------------------------------------------------------ wine prefix ---
# Sentinel written only on SUCCESS. Using system.reg as the marker was unsafe:
# wine creates it early in the boot sequence, so a wineboot killed part-way (it
# takes ~250s on a fresh prefix under emulation, and no TERM trap exists yet)
# leaves a half-built prefix that looks initialised. Every later start would then
# skip re-init and run FORScan against a broken prefix, recoverable only by purge.
# Migration: prefixes built before this sentinel existed are already good. Adopt
# them rather than forcing a pointless re-init. A half-built prefix never gets
# this far, because wineboot only populates system32 late in the boot sequence.
if [ ! -f "$WINEPREFIX/.prefix-ready" ] \
   && [ -f "$WINEPREFIX/system.reg" ] \
   && [ -s "$WINEPREFIX/drive_c/windows/system32/kernel32.dll" ]; then
  touch "$WINEPREFIX/.prefix-ready"
  log "adopted existing wine prefix"
fi

if [ ! -f "$WINEPREFIX/.prefix-ready" ]; then
  log "initialising 32-bit wine prefix (first run, ~4 min under emulation)..."
  if wineboot -u && wineserver -w; then
    touch "$WINEPREFIX/.prefix-ready"
    log "wine prefix ready"
  else
    log "FATAL: wine prefix init failed - run './mac/fsmac purge' and retry"; exit 1
  fi
fi

# --------------------------------------------------------- FORScan log ------
# FORScan's own log is the most useful artefact this stack produces: it records
# which transport it picked, the baud it negotiated, every module probe and every
# failure, timestamped to the millisecond. It answers "why did it not connect?"
# in a way no screenshot can. Buried in the wine volume it costs a `docker exec`
# to read, so point its log directory at the bind mount instead - the file then
# lands on the Mac and plain `tail -f` works with Docker out of the loop.
#
# The DIRECTORY is symlinked, not the file: FORScan drops dump.bin alongside the
# log, and recreates the directory if it finds it missing.
FS_LOGDIR="$WINEPREFIX/drive_c/users/forscan/Application Data/FORScan/log"
HOST_LOGDIR=/home/forscan/FORScan/logs
if mkdir -p "$HOST_LOGDIR" 2>/dev/null; then
  # A real directory means a prefix that predates this. Carry the history over
  # rather than stranding it somewhere only `docker exec` can reach.
  if [ -d "$FS_LOGDIR" ] && [ ! -L "$FS_LOGDIR" ]; then
    find "$FS_LOGDIR" -maxdepth 1 -type f -exec mv -f {} "$HOST_LOGDIR/" \; 2>/dev/null
    rmdir "$FS_LOGDIR" 2>/dev/null
  fi
  if [ ! -e "$FS_LOGDIR" ]; then
    mkdir -p "$(dirname "$FS_LOGDIR")"
    ln -sfn "$HOST_LOGDIR" "$FS_LOGDIR"
  fi
  if [ -L "$FS_LOGDIR" ]; then
    # Only claim it reached the Mac when ./shared is genuinely mounted - the dir
    # exists in the image too, and selftest/install run without the mount.
    if [ "$(stat -c %d /home/forscan/FORScan 2>/dev/null)" \
         != "$(stat -c %d /home/forscan 2>/dev/null)" ]; then
      log "FORScan log -> ./shared/logs/FORScan.log on the host ('./mac/fsmac fslog')"
    else
      log "FORScan log -> $HOST_LOGDIR (container-local; ./shared is not mounted)"
    fi
  else
    log "WARN: could not redirect the FORScan log; it stays inside the wine volume"
  fi
else
  log "WARN: $HOST_LOGDIR not writable - FORScan log stays inside the wine volume"
fi

# ------------------------------------------------- landing-page state --------
# Feeds http://127.0.0.1:6081/ (mac/index.html) so someone who never opens a
# terminal can still copy the Hardware ID and reach forscan.org - the two things
# FORScan's own window cannot do from inside a container.
#
# Only state.json is writable by this user; the rest of the noVNC web root stays
# root-owned, so nothing in here can rewrite the client that serves it.
STATE_JSON=/usr/share/novnc/state.json
FS_LOG_FILE="$HOST_LOGDIR/FORScan.log"

# The log is attacker-adjacent input as far as this page is concerned: it is
# written by a closed-source binary and the result is interpolated into JSON and
# rendered in a browser. Strip control characters, quotes and backslashes so
# nothing can terminate the string early, and cap the length.
json_safe() {
  printf '%s' "$1" | tr -d '\000-\037"\\' | cut -c1-120
}

if [ -w "$STATE_JSON" ]; then
  ( while true; do
      hw=""; adapter=""; vehicle=""
      if [ -f "$FS_LOG_FILE" ]; then
        hw=$(grep -oh 'Hardware Id: .*' "$FS_LOG_FILE" 2>/dev/null \
             | tail -1 | sed 's/^Hardware Id: //' | tr -d '\r')
        adapter=$(grep -ohE 'Adapter found on [^ ]+, [0-9]+ bps|ELM327 detected!|No ELM on [^ ]+' \
                  "$FS_LOG_FILE" 2>/dev/null | tail -1 | tr -d '\r')
        vehicle=$(grep -ohE 'Unable to find PCM|Vehicle is identified[^,]*|VIN: [A-Z0-9]+' \
                  "$FS_LOG_FILE" 2>/dev/null | tail -1 | tr -d '\r')
      fi
      # One printf, so a reader is unlikely to catch a half-written file; the
      # page retries on a parse error anyway.
      printf '{"hwid":"%s","adapter":"%s","vehicle":"%s"}\n' \
        "$(json_safe "$hw")" \
        "$(json_safe "${adapter:-waiting…}")" \
        "$(json_safe "${vehicle:-not connected yet}")" > "$STATE_JSON" 2>/dev/null
      sleep 3
    done ) &
  log "helper page on :6080 - Hardware ID, status and the forscan.org links"
fi

# --------------------------------------------------------- licence drop ------
# "Load license key" opens a Windows file dialog, and the only paths it can see
# are wine drives. Without this, a key file sitting on the Mac is reachable only
# as Z:\home\forscan\FORScan\... - six levels deep, through the drive that maps
# the entire container filesystem. Mapping the drop folder to its own drive
# letter makes it the first thing in the drive list instead.
LICENSE_DIR=/home/forscan/FORScan/license
if mkdir -p "$LICENSE_DIR" 2>/dev/null; then
  ln -sfn "$LICENSE_DIR" "$WINEPREFIX/dosdevices/l:"
  # Belt and braces: the dialog may open in the user's profile rather than at
  # the drive list, so leave a door there too.
  ln -sfn "$LICENSE_DIR" "$WINEPREFIX/drive_c/users/forscan/Desktop/License" 2>/dev/null
  log "licence drop: ./shared/license -> drive L: in FORScan's file dialog"
else
  log "WARN: could not create $LICENSE_DIR - 'Load license key' will not see ./shared/license"
fi

# The Mac folder itself (~/Downloads by default), read-only, as drive D:. Without
# a drive letter a host mount does not exist as far as a Windows file dialog is
# concerned, so this is what makes "Load license key" able to open a file you
# just downloaded without copying it anywhere first.
#
# The bind mount is :ro at the docker level, which is the real guarantee - the
# symlink here only decides where it appears. Absent when fsmac was run with
# FORSCAN_HOST_DIR=none, so this is conditional rather than assumed.
if [ -d /home/forscan/hostdir ]; then
  ln -sfn /home/forscan/hostdir "$WINEPREFIX/dosdevices/d:"
  ln -sfn /home/forscan/hostdir "$WINEPREFIX/drive_c/users/forscan/Desktop/Downloads" 2>/dev/null
  log "host folder -> drive D: (read-only) in FORScan's file dialog"
else
  rm -f "$WINEPREFIX/dosdevices/d:"    # do not leave a dangling drive from a previous run
  log "no host folder mounted (FORSCAN_HOST_DIR=none) - use ./shared/license, drive L:"
fi

# --------------------------------------------------------- OBD serial link --
# Docker Desktop on macOS cannot pass /dev/cu.* through. Instead the Mac runs
# `mac/obd-bridge.sh` (socat, serial <-> TCP) and we pull that TCP stream into a
# PTY here, then expose the PTY to wine as COM1.
if [ -n "${OBD_HOST:-}" ]; then
  # NOT 7000 - that is macOS ControlCenter/AirPlay, the exact trap documented in
  # fsmac and obd-bridge.sh. This fallback only fires if OBD_HOST is set without
  # OBD_PORT (a manual docker run), and it used to default straight into it.
  OBD_PORT="${OBD_PORT:-7799}"
  log "bridging ${OBD_HOST}:${OBD_PORT} -> COM1"
  # Looped, because socat with waitslave exits once the slave side closes. FORScan
  # reopens COM1 whenever you change connection settings or flip the HS-CAN/MS-CAN
  # switch, and a one-shot bridge would silently be gone by then.
  ( while true; do
      socat PTY,link=/home/forscan/com1,raw,echo=0,waitslave \
            "TCP:${OBD_HOST}:${OBD_PORT},nodelay,keepalive" >/dev/null 2>&1
      sleep 0.1   # dead window where /home/forscan/com1 does not exist
    done ) &
  for _ in $(seq 1 40); do
    [ -e /home/forscan/com1 ] && break
    sleep 0.25
  done
  if [ -e /home/forscan/com1 ]; then
    ln -sf /home/forscan/com1 "$WINEPREFIX/dosdevices/com1"

    # The dosdevices symlink alone only lets an app OPEN "COM1" by name. Wine
    # populates HARDWARE\DEVICEMAP\SERIALCOMM - which is what apps enumerate to
    # build a port list - from HKLM\Software\Wine\Ports, and that key starts
    # empty. Without this, FORScan's COM port dropdown has nothing in it.
    # Only when actually missing. The key persists in system.reg inside the named
    # volume, so doing this unconditionally cold-started wine just to rewrite an
    # existing value, then killed the wineserver, forcing FORScan to cold-start
    # the whole service stack a second time. Measured cost: 4.16s -> 0.81s.
    if ! grep -q '"COM1"="/home/forscan/com1"' "$WINEPREFIX/system.reg" 2>/dev/null
    then
      wine reg add 'HKLM\Software\Wine\Ports' /v COM1 /d '/home/forscan/com1' /f \
        >/dev/null 2>&1
      # The key is only read when a wineserver starts, so recycle it. -w waits for
      # the old server to die, otherwise the next wine launch races it.
      wineserver -k >/dev/null 2>&1 || true
      wineserver -w >/dev/null 2>&1 || true
      log "COM1 registered with wine (first time)"
    fi

    log "COM1 -> ${OBD_HOST}:${OBD_PORT} ready"
  else
    log "WARN: serial bridge did not come up; FORScan will see no adapter"
  fi
else
  # Clear any COM1 mapping left in the volume by a previous session, otherwise
  # FORScan sees a dangling port and reports a confusing adapter error. Both
  # halves must go: wine repopulates SERIALCOMM from the Ports key at wineserver
  # start, so deleting only the symlink still leaves FORScan enumerating a COM1
  # that points at nothing.
  rm -f "$WINEPREFIX/dosdevices/com1"
  if grep -q '"COM1"=' "$WINEPREFIX/system.reg" 2>/dev/null; then
    wine reg delete 'HKLM\Software\Wine\Ports' /v COM1 /f >/dev/null 2>&1
    wineserver -k >/dev/null 2>&1 || true
    wineserver -w >/dev/null 2>&1 || true
  fi
  log "no OBD_HOST set - running without an adapter (demo/offline only)"
fi

# ------------------------------------------------------------------- run ----
FORSCAN_EXE="$WINEPREFIX/drive_c/Program Files/FORScan/FORScan.exe"

case "$MODE" in
  install)
    if [ ! -f /home/forscan/forscan_setup.exe ]; then
      log "FATAL: /home/forscan/forscan_setup.exe missing (mount ./cache)"; exit 1
    fi
    log "running FORScan installer (silent, on the virtual display)"
    wine /home/forscan/forscan_setup.exe /suppressmsgboxes /silent
    if [ -f "$FORSCAN_EXE" ]; then
      log "SUCCESS: FORScan installed"
      ls -la "$WINEPREFIX/drive_c/Program Files/FORScan/" | head
    else
      log "FAILED: FORScan.exe not found after install"; exit 1
    fi
    ;;
  run)
    [ -f "$FORSCAN_EXE" ] || { log "FATAL: FORScan not installed - run 'install' first"; exit 1; }
    log "launching FORScan - connect a VNC client to 127.0.0.1:5900"
    # Run in the background and forward SIGTERM, so `docker stop` gives FORScan a
    # chance to write its settings. A hard kill loses the connection config, the
    # licence key and any profiles - they are only flushed on a clean exit.
    wine "$FORSCAN_EXE" &
    WINE_PID=$!
    trap 'log "stopping FORScan cleanly..."; kill -TERM "$WINE_PID" 2>/dev/null; wait "$WINE_PID" 2>/dev/null' TERM INT
    wait "$WINE_PID"
    # `wait` returns when the wine CLIENT dies, but the registry is written by
    # wineserver during its own shutdown - and that is slow under emulation.
    # Without this, PID 1 exits immediately, the container is torn down, and
    # wineserver is SIGKILLed mid-write: connection config, licence key and
    # profiles are lost. This is what makes `docker stop -t 30` mean anything.
    log "waiting for wineserver to flush the registry..."
    wineserver -w >/dev/null 2>&1 || true
    log "FORScan exited - settings saved to the wine volume"
    ;;
  winecfg)
    log "launching winecfg - connect a VNC client to 127.0.0.1:5900"
    winecfg
    wineserver -w >/dev/null 2>&1 || true   # same flush guarantee as `run`
    ;;
  selftest)
    # End-to-end check of the whole chain:
    #   container -> TCP -> host socat -> USB serial -> adapter
    # Talks ELM327 directly over COM1, without involving FORScan at all.
    if [ -z "${OBD_HOST:-}" ]; then
      log "FAIL: no OBD bridge configured (start ./mac/obd-bridge.sh first)"; exit 1
    fi
    if [ ! -e "$WINEPREFIX/dosdevices/com1" ]; then
      log "FAIL: COM1 is not wired up"; exit 1
    fi
    log "sending 'ATI' to COM1 and waiting for an ELM327 banner..."
    # Python rather than socat: the fd must stay open across write-then-read.
    # Piping into socat closes the slave on EOF and races the reply away.
    RESP=$(python3 - <<'PY'
import os, re, select, sys, time

fd = os.open("/home/forscan/com1", os.O_RDWR | os.O_NOCTTY)

def drain(seconds):
    end, got = time.time() + seconds, b""
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 512)
            except OSError:
                break
            if chunk:
                got += chunk
                if b">" in got:
                    break
    return got

def ask(cmd, wait=4.0):
    # A bare CR first: it terminates any partial line already sitting in the
    # adapter's buffer, which otherwise prefixes our command and gets it
    # answered with "?" (ELM327's unknown-command reply).
    os.write(fd, b"\r")
    drain(0.4)
    os.write(fd, cmd)
    return drain(wait)

resp = ask(b"ATI\r")
if not re.search(rb"ELM\s*327|v\d\.\d", resp, re.I):
    resp = ask(b"ATZ\r", wait=6.0)      # full reset, slower but definitive

os.close(fd)
sys.stdout.write(resp.decode("ascii", "replace"))
PY
)
    CLEAN=$(echo "$RESP" | tr -d '\r' | tr '\n' ' ' | sed 's/  */ /g')
    if echo "$RESP" | grep -iE 'ELM ?327|OBD|v[0-9]\.[0-9]' >/dev/null; then
      log "PASS: adapter replied -> '$CLEAN'"
      log "The full macOS -> Docker -> wine -> COM1 chain is working."
      exit 0
    fi
    if [ -n "$CLEAN" ]; then
      log "PARTIAL: got data but no ELM327 banner -> '$CLEAN'"
      log "Likely a baud mismatch. Run ./mac/obd-probe.py to find the right rate."
      exit 1
    fi
    log "FAIL: no response from the adapter."
    log "Check: adapter plugged into car and Mac, ignition on, correct baud rate."
    exit 1
    ;;
  shell)
    exec /bin/bash
    ;;
  *)
    log "unknown MODE='$MODE'"; exit 1
    ;;
esac
