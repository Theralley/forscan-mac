#!/bin/bash
# End to end, minus the car: real FORScan connects through the real container
# chain to a simulated Ford PCM.
#
#   ./tests/test_e2e.sh            (or ./mac/fsmac test --e2e)
#
#   elm327_sim.py --vehicle  ->  TCP  ->  container socat  ->  PTY  ->  wine COM1
#                                                                        -> FORScan
#
# test_container.sh proves an ELM327 banner reaches COM1. This goes the rest of
# the way: FORScan itself auto-connects, finds the adapter on COM1, sends real
# UDS requests to 7E0, and logs "Found PCM type". What is left after a green run
# is the vehicle: a real PCM's answers, and the CAN bus behind the adapter.
#
# It never touches your setup. It runs in a COPY of the forscan-wine volume
# (deleted afterwards), with its own log directory, network and ports, and
# without the pinned MAC/hostname, so it cannot disturb the licence's Hardware
# ID. Needs the image and an installed FORScan (./mac/fsmac build && install).
#
# Slow: FORScan under qemu takes a few minutes to start. Budget ~5 minutes.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TESTS_DIR/.." && pwd)"
IMAGE=forscan:mac
SRC_VOLUME="${FSMAC_VOLUME:-forscan-wine}"
SIM_PORT="${E2E_SIM_PORT:-7896}"
VNC_PORT="${E2E_VNC_PORT:-5998}"
TIMEOUT="${E2E_TIMEOUT:-480}"
CONTAINER="forscan-e2e-$$"
VOLUME="forscan-e2e-$$"
NETWORK="forscan-e2e-net-$$"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

if ! docker info >/dev/null 2>&1; then
  echo "SKIP: Docker is not running"; exit 0
fi
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "SKIP: image $IMAGE not built (./mac/fsmac build)"; exit 0
fi
if ! docker run --rm --platform linux/amd64 --entrypoint sh -v "$SRC_VOLUME:/w:ro" "$IMAGE" \
       -c 'test -f "/w/drive_c/Program Files/FORScan/FORScan.exe"' >/dev/null 2>&1; then
  echo "SKIP: FORScan is not installed in volume $SRC_VOLUME (./mac/fsmac install)"; exit 0
fi
if docker ps -q --filter "name=^forscan-mac$" | grep . >/dev/null; then
  # Not a correctness problem - the copy is independent - but two FORScans under
  # emulation at once is slow enough to blow the timeout.
  echo "note: forscan-mac is running; this will be slower than usual"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fsmac-e2e.XXXXXX") || exit 1
mkdir -p "$WORK/shared/logs"
FSLOG="$WORK/shared/logs/FORScan.log"
SIMLOG="$WORK/sim.log"

cleanup() {
  [ -n "${SIM_PID:-}" ] && kill "$SIM_PID" 2>/dev/null
  docker rm -f "$CONTAINER" >/dev/null 2>&1
  docker volume rm -f "$VOLUME" >/dev/null 2>&1
  docker network rm "$NETWORK" >/dev/null 2>&1
  [ -n "${KEEP_E2E_LOGS:-}" ] && { echo "logs kept in $WORK"; return 0; }
  rm -rf "$WORK"
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM

echo "copying $SRC_VOLUME -> $VOLUME (read-only source)"
docker run --rm --platform linux/amd64 --user 0 --entrypoint sh \
  -v "$SRC_VOLUME:/src:ro" -v "$VOLUME:/dst" "$IMAGE" \
  -c 'cp -a /src/. /dst/ && chown -R 1000:1000 /dst' \
  || { echo "volume copy failed"; exit 1; }

# FORScan reads settings.ini at start. Auto-connect replaces the Connect click;
# the rest removes the dialogs that would otherwise stop it before it starts.
docker run --rm -i --platform linux/amd64 --entrypoint python3 \
  -v "$VOLUME:/w" "$IMAGE" - <<'PY' || { echo "could not prepare settings.ini"; exit 1; }
import os
p = "/w/drive_c/users/forscan/Application Data/FORScan/settings.ini"
want = {"AUTO_CONNECT": "true", "DEMO_MODE": "false", "CONNECT_WARNING": "false",
        "FIRST_WARNING": "false", "CHECK_UPDATE_ADAPTER_FIRMWARE": "false"}
lines = open(p, encoding="latin-1").read().replace("\r\n", "\n").split("\n") if os.path.exists(p) else ["[SETTINGS]"]
seen = set()
for i, line in enumerate(lines):
    k = line.split("=", 1)[0]
    if k in want:
        lines[i] = f"{k}={want[k]}"
        seen.add(k)
at = lines.index("[SETTINGS]") + 1 if "[SETTINGS]" in lines else 0
for k in want:
    if k not in seen:
        lines.insert(at, f"{k}={want[k]}")
os.makedirs(os.path.dirname(p), exist_ok=True)
open(p, "w", encoding="latin-1", newline="").write("\r\n".join(lines).rstrip("\r\n") + "\r\n")
PY

docker network create --driver bridge \
       -o com.docker.network.bridge.enable_icc=false "$NETWORK" >/dev/null

echo "simulated Ford PCM on 127.0.0.1:$SIM_PORT"
"$TESTS_DIR/elm327_sim.py" --tcp "$SIM_PORT" --vehicle --log "$SIMLOG" >/dev/null 2>&1 &
SIM_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  nc -z 127.0.0.1 "$SIM_PORT" >/dev/null 2>&1 && break
  sleep 0.3
done
kill -0 "$SIM_PID" 2>/dev/null || { echo "simulator did not start (port $SIM_PORT taken?)"; exit 1; }
: > "$SIMLOG"            # drop the readiness probe's empty line

echo "starting FORScan (auto-connect) - a few minutes under emulation"
docker run -d --name "$CONTAINER" --platform linux/amd64 \
  --network "$NETWORK" \
  --cap-drop=ALL --security-opt=no-new-privileges:true \
  --pids-limit=512 --memory=4g \
  -e MODE=run -e GEOMETRY=1440x900 -e NOVNC_ORIGIN="http://127.0.0.1:1" \
  -e OBD_HOST=host.docker.internal -e OBD_PORT="$SIM_PORT" \
  -p "127.0.0.1:$VNC_PORT:5900" \
  -v "$VOLUME:/home/forscan/.wine" \
  -v "$WORK/shared:/home/forscan/FORScan" \
  -v "$REPO/mac/entrypoint.sh:/home/forscan/entrypoint.sh:ro" \
  "$IMAGE" >/dev/null || { echo "container did not start"; exit 1; }

# Poll the log. Every pass also presses Return over VNC: each modal FORScan
# raises on the way ("not enough performance", "unable to identify the vehicle")
# has OK as its default button and blocks the connect sequence until pressed.
start=$(date +%s)
outcome="timeout"
while [ $(( $(date +%s) - start )) -lt "$TIMEOUT" ]; do
  if ! docker ps -q --filter "name=^${CONTAINER}$" | grep . >/dev/null; then
    outcome=exited; break
  fi
  if grep -q 'Found PCM type' "$FSLOG" 2>/dev/null; then outcome=pcm; break; fi
  if grep -q 'Unable to find PCM' "$FSLOG" 2>/dev/null; then outcome=nopcm; break; fi
  if grep -q 'Adapter found on COM1' "$FSLOG" 2>/dev/null; then
    "$TESTS_DIR/rfb_key.py" 127.0.0.1 "$VNC_PORT" >/dev/null 2>&1
  fi
  sleep 6
done
echo "  ($(( $(date +%s) - start ))s, outcome: $outcome)"

echo
echo "FORScan's own log"
for marker in 'FORScan v' 'Trying COM1' 'ELM327 detected' 'Adapter found on COM1' 'Found PCM type'; do
  if grep -q "$marker" "$FSLOG" 2>/dev/null; then ok "$marker"; else bad "$marker"; fi
done

echo
echo "what reached the simulated car"
grep -qx 'ATSH0007E0' "$SIMLOG" 2>/dev/null && ok "FORScan addressed the PCM (ATSH 7E0)" \
  || bad "no ATSH 7E0 - FORScan never addressed the PCM"
grep -q '^22F190' "$SIMLOG" 2>/dev/null && ok "FORScan read the VIN (22 F190)" \
  || bad "no 22 F190 - FORScan never asked for the VIN"

if [ "$FAIL" -ne 0 ]; then
  echo
  echo "---- FORScan log (profiling noise removed) ----"
  # FORScan logs the licence key on startup; never echo it into a terminal or CI log.
  tr -d '\r' < "$FSLOG" 2>/dev/null | grep -v 'Profiling' | tail -30 \
    | sed -E 's/((Registry|Extended License|License) [Kk]ey:|User name:|Hardware I[Dd]:).*/\1 <redacted>/; s/^/  /'
  echo "---- container log ----"
  docker logs "$CONTAINER" 2>&1 | tail -15 | sed 's/^/  /'
fi

echo
echo "----------------------------------------"
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
