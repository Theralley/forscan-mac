#!/bin/bash
# Linux path only (driven by the Makefile). On macOS use ./mac/fsmac fetch,
# which resolves the latest version, resumes, and checks the installer against
# mac/forscan-installers.manifest.
#
# --no-check-certificate was removed here: it disabled TLS verification on a
# download whose only purpose is to be executed. --https-only keeps a redirect
# from dropping to plain http.

cd /home/forscan || exit 1

wget --https-only https://forscan.org/download/FORScanSetup2.3.65.release.exe -O forscan_setup.exe
