#!/usr/bin/env python3
"""Press a key on a VNC server. Stdlib only, no auth (the container uses None).

    ./tests/rfb_key.py 127.0.0.1 5999            # Return
    ./tests/rfb_key.py 127.0.0.1 5999 --key 0xff1b   # Escape

The e2e test uses this to dismiss FORScan's modal dialogs ("adapter has not
enough performance", "unable to identify the vehicle"). Each one blocks the
connect sequence until somebody presses OK, and every one of them has OK as its
default button, so Return is enough - no window geometry, no xdotool in the image.
"""
import argparse
import socket
import struct
import sys

XK_RETURN = 0xFF0D


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("server closed the connection during handshake")
        buf += chunk
    return buf


def press(host, port, key, timeout=10.0):
    with socket.create_connection((host, port), timeout=timeout) as s:
        version = recv_exact(s, 12)
        if not version.startswith(b"RFB "):
            raise ConnectionError(f"not an RFB server: {version!r}")
        s.sendall(b"RFB 003.008\n")
        count = recv_exact(s, 1)[0]
        if count == 0:
            (n,) = struct.unpack(">I", recv_exact(s, 4))
            raise ConnectionError(recv_exact(s, n).decode("utf-8", "replace"))
        types = recv_exact(s, count)
        if 1 not in types:
            raise ConnectionError(f"server wants authentication {list(types)}; refusing")
        s.sendall(b"\x01")
        (result,) = struct.unpack(">I", recv_exact(s, 4))
        if result != 0:
            raise ConnectionError("security handshake failed")
        s.sendall(b"\x01")                       # ClientInit: shared session
        recv_exact(s, 20)                        # ServerInit: geometry + pixel format
        (name_len,) = struct.unpack(">I", recv_exact(s, 4))
        recv_exact(s, name_len)
        for down in (1, 0):
            s.sendall(struct.pack(">BBxxI", 4, down, key))


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("port", type=int)
    ap.add_argument("--key", type=lambda v: int(v, 0), default=XK_RETURN,
                    help="X keysym, default 0xff0d (Return)")
    args = ap.parse_args()
    try:
        press(args.host, args.port, args.key)
    except (OSError, ConnectionError) as e:
        print(f"rfb_key: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
