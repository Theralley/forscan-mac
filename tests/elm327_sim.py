#!/usr/bin/env python3
"""ELM327 stand-in, so the stack can be tested with no adapter and no car.

Two modes, matching the two halves of the real chain:

    ./tests/elm327_sim.py --tcp 7899
        Listens on 127.0.0.1:7899 speaking ELM327. Stands in for
        mac/obd-bridge.sh, which lets the container's socat -> PTY -> wine COM1
        path be exercised with no USB hardware present.

    ./tests/elm327_sim.py --pty
        Creates a PTY, prints its slave path, and speaks ELM327 on it. Stands in
        for the adapter itself, so mac/obd-bridge.sh can be tested end to end.

It answers ATI/ATZ with a banner and everything else with OK, which is all the
selftest path and obd-probe.py actually look for. It is not an OBD emulator -
there is no vehicle behind it, and that is the point: a passing test here proves
the transport, exactly like a passing selftest against real hardware proves the
chain up to the adapter and nothing beyond it.

Stdlib only.
"""
import argparse
import os
import pty
import select
import socket
import sys

BANNER = b"ELM327 v1.5\r\r>"
PROMPT = b"\r>"
OK = b"OK\r\r>"


def reply(cmd):
    cmd = cmd.strip().upper()
    if cmd.startswith(b"ATI") or cmd.startswith(b"ATZ"):
        return BANNER
    if cmd:
        return OK
    return PROMPT          # bare CR - the wake-up obd-probe.py sends first


def converse(read, write):
    """Line-oriented ELM327 loop over any read/write pair. Returns on EOF."""
    buf = b""
    while True:
        try:
            chunk = read()
        except OSError:
            return
        if not chunk:
            return
        for byte in bytes(chunk):
            b = bytes([byte])
            if b in (b"\r", b"\n"):
                write(reply(buf))
                buf = b""
            else:
                buf += b


def serve_tcp(port):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    print(f"elm327-sim listening on 127.0.0.1:{port}", flush=True)
    while True:
        conn, _ = srv.accept()
        with conn:
            converse(lambda: conn.recv(256), conn.sendall)


def serve_pty():
    master, slave = pty.openpty()
    # The path is printed on stdout so a test can capture it; everything the
    # simulator says to a human goes to stderr.
    print(os.ttyname(slave), flush=True)
    print("elm327-sim on the pty above", file=sys.stderr, flush=True)
    while True:
        select.select([master], [], [])
        converse(lambda: os.read(master, 256), lambda d: os.write(master, d))


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--tcp", type=int, metavar="PORT", help="serve on 127.0.0.1:PORT")
    g.add_argument("--pty", action="store_true", help="serve on a new PTY")
    args = ap.parse_args()
    try:
        if args.pty:
            serve_pty()
        else:
            serve_tcp(args.tcp)
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
