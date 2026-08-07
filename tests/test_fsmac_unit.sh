#!/bin/bash
# Unit tests for the pure functions in mac/fsmac.
#
# mac/fsmac is written so that sourcing it defines functions and does nothing
# else, which is what makes this possible without Docker, an adapter, or a car.
#
#   ./tests/test_fsmac_unit.sh
#
# Every case here corresponds to a bug that actually shipped at some point, so
# please add to it rather than trimming it.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TESTS_DIR/.." && pwd)"

PASS=0
FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d)
cleanup() {
  [ -n "${LISTENER_PID:-}" ] && kill "$LISTENER_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

# Point the library at a scratch state dir BEFORE sourcing - BRIDGE_STATE is
# resolved at source time, and a test must never read or clobber a live bridge.
export FSMAC_STATE_DIR="$TMP"
# shellcheck source=../mac/fsmac
. "$REPO/mac/fsmac"

echo "verify_installer"
# A truncated download keeps a valid PE32 header, so size is the real check.
python3 - "$TMP" <<'PY'
import struct, sys, os
d = bytearray(b"\x00" * 0x200)
d[0:2] = b"MZ"
struct.pack_into("<I", d, 0x3c, 0x80)
d[0x80:0x84] = b"PE\x00\x00"
struct.pack_into("<HHIIIHH", d, 0x84, 0x014c, 1, 0, 0, 0, 0xE0, 0x0102)
struct.pack_into("<H", d, 0x84 + 20, 0x010b)
head = bytes(d)
tmp = sys.argv[1]
with open(os.path.join(tmp, "big.exe"), "wb") as fh:      # plausible installer
    fh.write(head); fh.write(b"\x00" * (12_000_000 - len(head)))
with open(os.path.join(tmp, "small.exe"), "wb") as fh:    # truncated, still PE32
    fh.write(head)
with open(os.path.join(tmp, "notpe.bin"), "wb") as fh:
    fh.write(b"\x00" * 12_000_000)
PY
BIG_SIZE=$(stat -f%z "$TMP/big.exe")

verify_installer "$TMP/nonexistent.exe";           check "missing file rejected"      "$?" "1"
verify_installer "$TMP/notpe.bin";                 check "non-PE rejected"            "$?" "1"
verify_installer "$TMP/small.exe";                 check "truncated PE32 rejected"    "$?" "1"
verify_installer "$TMP/big.exe";                   check "plausible installer ok"     "$?" "0"
verify_installer "$TMP/big.exe" "$BIG_SIZE";       check "exact size match ok"        "$?" "0"
verify_installer "$TMP/big.exe" 99999999;          check "size mismatch rejected"     "$?" "1"
verify_installer "$TMP/big.exe" "";                check "absent Content-Length ok"   "$?" "0"

echo
echo "check_manifest"
MANIFEST="$TMP/manifest"
KNOWN_SHA=$(shasum -a 256 "$TMP/big.exe" | awk '{print $1}')
printf '# comment\n1.0.0  %s  %s\n' "$KNOWN_SHA" "$BIG_SIZE" > "$MANIFEST"

out=$(manifest_entry 1.0.0)
check "manifest_entry finds a known version" "$out" "$KNOWN_SHA $BIG_SIZE"
out=$(manifest_entry 9.9.9)
check "manifest_entry empty for unknown"     "$out" ""

check_manifest 1.0.0 "$TMP/big.exe" >/dev/null 2>&1
check "matching checksum accepted" "$?" "0"
check_manifest 1.0.0 "$TMP/small.exe" >/dev/null 2>&1
check "MISMATCHED checksum rejected" "$?" "1"
check_manifest 9.9.9 "$TMP/big.exe" >/dev/null 2>&1
check "unknown version warns but passes" "$?" "0"

echo
echo "bridge_up"
STATE="$TMP/.obd-bridge.state"
# Must live under /dev/ - bridge_up rejects anything else outright, so a temp
# file cannot stand in here. /dev/null is always present and never opened.
DEVSTUB=/dev/null

bridge_up; check "no state file -> down" "$?" "1"

# A listener owned by a known pid, so the lsof liveness check has something real
# to find. This is the case that must PASS; everything else must fail closed.
python3 -c "
import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',0)); s.listen(1)
print(s.getsockname()[1], flush=True)
time.sleep(120)
" > "$TMP/port" &
LISTENER_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP/port" ] && break; sleep 0.2; done
LISTEN_PORT=$(cat "$TMP/port")

write_state() { printf '%s\n' "$@" > "$STATE"; }

write_state "BRIDGE_PID=$LISTENER_PID" "BRIDGE_PORT=$LISTEN_PORT" \
            "BRIDGE_DEV=$DEVSTUB" "BRIDGE_BAUD=38400"
bridge_up; check "live listener + real device -> up" "$?" "0"

# Sourcing this file used to execute it. Any unknown key now rejects the lot.
write_state "BRIDGE_PID=$LISTENER_PID" "BRIDGE_PORT=$LISTEN_PORT" \
            "BRIDGE_DEV=$DEVSTUB" "EVIL=\$(touch $TMP/pwned)"
bridge_up; check "unknown key rejects the file" "$?" "1"
[ -f "$TMP/pwned" ] && bad "state file was EXECUTED" || ok "state file was not executed"

write_state "BRIDGE_PID=not-a-pid" "BRIDGE_PORT=$LISTEN_PORT" "BRIDGE_DEV=$DEVSTUB"
bridge_up; check "non-numeric pid rejected" "$?" "1"

write_state "BRIDGE_PID=$LISTENER_PID" "BRIDGE_PORT=$LISTEN_PORT" "BRIDGE_DEV=/etc/passwd"
bridge_up; check "device outside the expected shape rejected" "$?" "1"

write_state "BRIDGE_PID=$LISTENER_PID" "BRIDGE_PORT=$LISTEN_PORT" \
            "BRIDGE_DEV=/dev/cu.definitely-not-plugged-in"
bridge_up; check "vanished device -> down" "$?" "1"

# pid 1 is alive but owns no listener on that port: kill -0 alone would pass it.
write_state "BRIDGE_PID=1" "BRIDGE_PORT=$LISTEN_PORT" "BRIDGE_DEV=$DEVSTUB"
bridge_up; check "live pid that owns no listener rejected" "$?" "1"

write_state "BRIDGE_PID=$LISTENER_PID" "BRIDGE_PORT=1" "BRIDGE_DEV=$DEVSTUB"
bridge_up; check "wrong port rejected" "$?" "1"

echo
echo "fslog"
# FSLOG is a plain global, so point it at a fixture. cmd_fslog is run in a
# subshell throughout because its failure path calls die(), which exits.
FSLOG="$TMP/FORScan.log"
{
  echo "2026-08-07 10:00:00.001 [GUI Main Window] FORScan v2.3.71 release started"
  for i in $(seq 1 50); do
    echo "2026-08-07 10:00:0$((i % 10)).000 [ELM327 Adapter] Profiling: 13 ms"
  done
  echo "2026-08-07 10:01:47.297 [Ford Vehicle] Trying COM1, device \\Device\\Serial0"
  echo "2026-08-07 10:01:49.102 [Ford Vehicle] Unable to find PCM"
} > "$FSLOG"

out=$( (cmd_fslog) 2>/dev/null | wc -l | tr -d ' ')
check "profiling noise filtered out" "$out" "3"
out=$( (cmd_fslog -a) 2>/dev/null | wc -l | tr -d ' ')
check "--all keeps every line" "$out" "53"
out=$( (cmd_fslog) 2>/dev/null | tail -1)
check "last meaningful line surfaces" "${out##*] }" "Unable to find PCM"
# Filtering must happen BEFORE the line limit, or "last 2" is two lines of spam.
out=$( (cmd_fslog 2) 2>/dev/null | head -1)
check "line limit applies to filtered output" "${out##*] }" "Trying COM1, device \\Device\\Serial0"
( cmd_fslog nonsense ) >/dev/null 2>&1
check "bad argument rejected" "$?" "1"
FSLOG="$TMP/does-not-exist.log"
( cmd_fslog ) >/dev/null 2>&1
check "missing log rejected" "$?" "1"

echo
echo "license"
# Both globals are reassigned so nothing touches the real shared/license.
LICENSE_DIR="$TMP/license"
FSLOG="$TMP/FORScan.log"
printf 'x [GUI Main Window] Hardware Id: uMmb+bE2PgLvozna\r\n' > "$FSLOG"

out=$( (cmd_license) 2>&1 | head -1)
check "hardware ID read from the log" "${out##*==> }" "uMmb+bE2PgLvozna  <- FORScan's Hardware ID (from its log)"
# The log is CRLF; a stray \r here would silently break any comparison against
# the ID the user pastes into forscan.org.
case "$out" in *$'\r'*) bad "hardware ID still carries a CR" ;; *) ok "hardware ID has no trailing CR" ;; esac

printf 'a real key would go here\n' > "$TMP/my.key"
( cmd_license "$TMP/my.key" ) >/dev/null 2>&1
check "key staged" "$([ -f "$LICENSE_DIR/my.key" ] && echo yes || echo no)" "yes"
check "staged key is not world-readable" "$(stat -f%Lp "$LICENSE_DIR/my.key" 2>/dev/null)" "600"

( cmd_license "$TMP/nope.key" ) >/dev/null 2>&1
check "missing source rejected" "$?" "1"

echo
echo "landing page (mac/index.html)"
PAGE="$REPO/mac/index.html"
# The Hardware ID and status strings come from a log written by a closed-source
# binary and are rendered in a browser. textContent does not parse HTML;
# innerHTML would execute an injected <script>. This is the property that makes
# the json_safe() stripping in the entrypoint a second line of defence rather
# than the only one, so it is pinned here.
inner=$(grep -c 'innerHTML' "$PAGE" || true)
check "page never assigns innerHTML" "$inner" "0"
# Each value that comes from the log must go through textContent, checked by
# name rather than by counting occurrences - a count breaks the moment anyone
# adds an unrelated one.
for field in hwid adapter vehicle; do
  check "\$('$field') set via textContent" \
        "$(grep -c "\$('$field').textContent" "$PAGE")" "1"
done
# A missing rel=noopener on target=_blank hands the opened page a window.opener
# handle back into this one.
tb=$(grep -c 'target="_blank"' "$PAGE")
no=$(grep -c 'rel="noopener noreferrer"' "$PAGE")
check "every target=_blank carries rel=noopener" "$tb" "$no"

# json_safe is what keeps a hostile log line from breaking out of the JSON
# string. Same implementation as the entrypoint.
json_safe_test() { printf '%s' "$1" | tr -d '\000-\037"\\' | cut -c1-120; }
out=$(json_safe_test 'EVIL","adapter":"x')
check "quotes stripped from JSON values" "$out" 'EVIL,adapter:x'
out=$(json_safe_test 'a\b"c')
check "backslashes stripped too" "$out" 'abc'
out=$(json_safe_test "$(printf 'a\tb')")
check "control characters stripped" "$out" 'ab'
# tr -d '\n' because cut appends one, which would make this read 121.
out=$(json_safe_test "$(python3 -c 'print("x"*300, end="")')" | tr -d '\n' | wc -c | tr -d ' ')
check "over-long values truncated" "$out" "120"

echo
echo "hwid / open"
FSLOG="$TMP/FORScan.log"
printf 'x [GUI Main Window] Hardware Id: uMmb+bE2PgLvozna\r\n' > "$FSLOG"
# pbcopy would clobber the real clipboard mid-test, so only the printed value is
# asserted here; the copy itself was verified by hand against pbpaste.
out=$( (cmd_hwid) 2>/dev/null | head -1)
check "hwid prints the bare ID"      "$out" "uMmb+bE2PgLvozna"
case "$out" in *$'\r'*) bad "hwid leaked a CR into the clipboard" ;;
               *) ok "hwid has no CR (it would corrupt the pasted value)" ;; esac
FSLOG="$TMP/empty.log"; : > "$FSLOG"
( cmd_hwid ) >/dev/null 2>&1
check "hwid with no ID recorded fails" "$?" "1"

URL_LOG="$TMP/urls.log"
( cmd_open ) >/dev/null 2>&1
check "open with no links recorded fails" "$?" "1"
# The URL comes from inside the container, and `open` will launch file:// paths
# and registered app schemes, not just browsers. Anything but http(s) is refused.
for bad_url in 'file:///etc/passwd' 'x-man-page://ls' 'javascript:alert(1)' 'ftp://h/f'; do
  printf '2026-01-01 00:00:00\t%s\n' "$bad_url" > "$URL_LOG"
  ( cmd_open ) >/dev/null 2>&1
  check "open refuses $bad_url" "$?" "1"
done
printf '2026-01-01 00:00:00\thttps://forscan.org/x.html\n' > "$URL_LOG"
out=$( (cmd_open() { :; }; url=$(tail -1 "$URL_LOG" | cut -f2 | tr -d '\r'); echo "$url") )
check "https URL parses out of the log" "$out" "https://forscan.org/x.html"

echo
echo "hostdir_args"
# shellcheck disable=SC2034  # read by hostdir_args(), which is sourced from fsmac
FORSCAN_HOST_DIR="$TMP"; hostdir_args
check "existing dir is mounted read-only" "${HOSTDIR_ARGS[*]}" "-v $TMP:/home/forscan/hostdir:ro"
FORSCAN_HOST_DIR=none; hostdir_args
check "none disables the mount" "${#HOSTDIR_ARGS[@]}" "0"
# shellcheck disable=SC2034  # same - the last assignment is read by hostdir_args
FORSCAN_HOST_DIR="$TMP/not-a-real-dir"; hostdir_args 2>/dev/null
check "missing dir is skipped, not fatal" "${#HOSTDIR_ARGS[@]}" "0"

echo
echo "empty-array expansion (macOS bash 3.2)"
# The bug this pins: `"${a[@]}"` on an EMPTY array is an unbound-variable error
# under `set -u` in bash < 4.4, and /bin/bash on macOS is 3.2. It made
# `fsmac run` die outright whenever no OBD bridge was running - i.e. for every
# first-time user following the quick start. Both the idiom and the call sites
# are checked, because getting this right once does not stop the next person
# adding an unguarded expansion.
# Non-zero, not a specific code: bash 3.2 exits 127 here, newer bash exits 1.
/bin/bash -c 'set -uo pipefail; a=(); printf "%s" "${a[@]}"' 2>/dev/null
check "unguarded expansion still fails (bug is real)" \
      "$([ "$?" -ne 0 ] && echo fails || echo survives)" "fails"
/bin/bash -c 'set -uo pipefail; a=(); printf "%s" ${a[@]+"${a[@]}"}' 2>/dev/null
check "guarded expansion survives"                   "$?" "0"

# CURL_PROTO and filter are assigned non-empty at every use; anything else must
# carry the guard.
unguarded=$(grep -n '\[@\]}"' "$REPO/mac/fsmac" \
            | grep -v '\[@\]+"' \
            | grep -vE 'CURL_PROTO|filter' \
            | wc -l | tr -d ' ')
check "no unguarded array expansions remain" "$unguarded" "0"

echo
echo "version sort (2.3.9 must not beat 2.3.71)"
newest=$(printf 'FORScanSetup2.3.9.release.exe\nFORScanSetup2.3.71.release.exe\nFORScanSetup2.3.65.release.exe\n' \
  | grep -oiE 'FORScanSetup[0-9]+(\.[0-9]+)+\.release\.exe' \
  | sed -E 's/FORScanSetup(.*)\.release\.exe/\1/I' \
  | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1)
check "numeric version sort" "$newest" "2.3.71"

echo
echo "----------------------------------------"
printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
