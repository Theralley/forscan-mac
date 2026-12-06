#!/bin/bash
# Integration tests: the container half of the chain, with no adapter and no car.
#
#   ./tests/test_container.sh
#
# tests/elm327_sim.py stands in for mac/obd-bridge.sh on a TCP port, so this
# exercises the real path the vehicle traffic takes - container socat -> PTY ->
# wine COM1 - against something that answers like an ELM327.
#
# Needs Docker and the forscan:mac image (./mac/fsmac build). Skips, loudly,
# rather than failing when either is missing.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TESTS_DIR/.." && pwd)"
IMAGE=forscan:mac
NETWORK=forscan-test-net
SIM_PORT="${SIM_PORT:-7898}"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

if ! docker info >/dev/null 2>&1; then
  echo "SKIP: Docker is not running"; exit 0
fi
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "SKIP: image $IMAGE not built (run ./mac/fsmac build)"; exit 0
fi

cleanup() {
  [ -n "${SIM_PID:-}" ] && kill "$SIM_PID" 2>/dev/null
  docker rm -f "$CONTAINER" >/dev/null 2>&1
  docker network rm "$NETWORK" >/dev/null 2>&1
  return 0
}
CONTAINER=forscan-test-$$
trap cleanup EXIT INT TERM

docker network inspect "$NETWORK" >/dev/null 2>&1 \
  || docker network create --driver bridge \
       -o com.docker.network.bridge.enable_icc=false "$NETWORK" >/dev/null

echo "elm327 simulator on 127.0.0.1:$SIM_PORT"
"$TESTS_DIR/elm327_sim.py" --tcp "$SIM_PORT" >/dev/null 2>&1 &
SIM_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  nc -z 127.0.0.1 "$SIM_PORT" >/dev/null 2>&1 && break
  sleep 0.3
done
nc -z 127.0.0.1 "$SIM_PORT" >/dev/null 2>&1 || { echo "simulator did not start"; exit 1; }
ok "simulator listening"

echo
echo "selftest through the container (socat -> PTY -> COM1)"
out=$(docker run --rm --platform linux/amd64 \
        --network "$NETWORK" \
        --cap-drop=ALL --security-opt=no-new-privileges:true \
        -e MODE=selftest -e OBD_HOST=host.docker.internal -e OBD_PORT="$SIM_PORT" \
        -v "$REPO/mac/entrypoint.sh:/home/forscan/entrypoint.sh:ro" \
        "$IMAGE" 2>&1)
if printf '%s' "$out" | grep 'ELM327' >/dev/null; then
  ok "adapter banner reached the container"
else
  bad "no ELM327 banner - output was:"
  printf '%s\n' "$out" | sed 's/^/       /'
fi

echo
echo "noVNC origin lock"
docker run -d --name "$CONTAINER" --platform linux/amd64 \
  --network "$NETWORK" \
  --cap-drop=ALL --security-opt=no-new-privileges:true \
  -e MODE=winecfg \
  -e NOVNC_ORIGIN="http://127.0.0.1:6099 http://localhost:6099 http://[::1]:6099" \
  -p 127.0.0.1:6099:6080 "$IMAGE" >/dev/null 2>&1
for _ in $(seq 1 40); do
  curl -s -o /dev/null http://127.0.0.1:6099/vnc.html && break
  sleep 1
done

handshake() {
  printf 'GET /websockify HTTP/1.1\r\nHost: 127.0.0.1:6099\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: binary\r\nOrigin: %s\r\n\r\n' "$1" \
    | nc -w 3 127.0.0.1 6099 | head -1
}
expect() {
  local label="$1" want="$2" got="$3"
  case "$got" in
    *"$want"*) ok "$label" ;;
    *)         bad "$label (wanted $want, got: ${got:-no response})" ;;
  esac
}

expect "cross-origin rejected"        403 "$(handshake 'http://evil.example.com')"
expect "missing Origin rejected"      403 "$(printf 'GET /websockify HTTP/1.1\r\nHost: 127.0.0.1:6099\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n' | nc -w 3 127.0.0.1 6099 | head -1)"
# All three spellings must work, or the page loads and then hangs at
# "connecting" with nothing in the UI to explain why.
expect "127.0.0.1 origin accepted"    101 "$(handshake 'http://127.0.0.1:6099')"
expect "localhost origin accepted"    101 "$(handshake 'http://localhost:6099')"
expect "[::1] origin accepted"        101 "$(handshake 'http://[::1]:6099')"

echo
echo "----------------------------------------"
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
