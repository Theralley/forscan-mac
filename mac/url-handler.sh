#!/bin/sh
# Installed as /usr/bin/xdg-open inside the container.
#
# FORScan's links ("Obtain free trial license", "Lost your Activation Code?",
# "Check for updates") go through wine's winebrowser.exe, which shells out to
# xdg-open or a native browser. This image has neither, so every link was a
# silent no-op - the click did nothing at all and gave no hint why.
#
# Shipping a browser inside the container would be absurd: you would be looking
# at a second browser through a VNC session inside the browser you already have
# open. Instead, record the URL where the host can get at it, and let
# `./mac/fsmac open` hand it to the Mac's real browser.
#
# Deliberately NOT opening the host browser by itself: that would let anything
# running in this container pop arbitrary URLs on the Mac, and FORScan is a
# closed-source binary. One explicit command is the price of that boundary.
set -u

URL_LOG=/home/forscan/FORScan/logs/urls.log

for arg in "$@"; do
  case "$arg" in
    http://*|https://*|mailto:*)
      # Timestamped and appended, so a link clicked ten minutes ago is still
      # there. `fsmac open` reads the last line.
      if [ -d "$(dirname "$URL_LOG")" ]; then
        printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$arg" >> "$URL_LOG" 2>/dev/null
      fi
      # Also to stderr, which lands in `docker logs` / `fsmac logs`.
      echo "[url-handler] FORScan asked to open: $arg" >&2
      echo "[url-handler] run './mac/fsmac open' on the Mac to open it there" >&2
      ;;
  esac
done
exit 0
