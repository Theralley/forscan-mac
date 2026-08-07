# 🍎 macOS fork — work in progress

**This is a fork of [shiocd/forscan-linux](https://github.com/shiocd/forscan-linux),
adapted to run FORScan on macOS (Apple Silicon). The goal is to get it working and
tested on a Mac.**

### 👉 Mac users: read **[README-mac.md](README-mac.md)** — not the Linux instructions below.

**Status:** working and verified on macOS 26 / M-series. FORScan 2.3.71 installs and
its GUI runs, and a **real bbfly VINT-TT55502 adapter answers `ELM327 v1.5` through
the full chain** (macOS serial → socat → TCP → Docker → wine `COM1`). Still untested:
a live vehicle on the other end — modules, DTCs and live data. Treat it as
experimental.

What the `mac/` tooling adds beyond "it starts":

- **Latest-version resolution** from forscan.org, resumable downloads, and installer
  checksums — upstream pins a stale 2.3.65 URL
- **Browser or native VNC access**, with live resolution changes for large displays
- **`fsmac fslog`** — FORScan's own log on the host, filtered; it answers "why did it
  not connect?" far better than the GUI does
- **A stable Hardware ID.** Docker randomises the MAC and hostname on every run, which
  made FORScan report a different ID on all of its first 14 launches — an Extended
  licence bought against one would have died on the next start. Both are now pinned
- **`Load license key` reads your Mac's Downloads folder directly** (mounted read-only
  as drive `D:`), so there is no copy-it-somewhere-first step
- **A test suite that needs no adapter and no car** — `./mac/fsmac test`

Upstream's Linux setup does not work as-is on a Mac: the host is arm64, there is no
X11 socket to forward, and Docker Desktop has no USB passthrough. `Dockerfile.mac`
and `mac/` handle all three. **The original Linux files are untouched**, so this fork
still works on Linux exactly as upstream does.

All credit for the original Docker/wine approach goes to
[shiocd](https://github.com/shiocd/forscan-linux). macOS port by
[@Theralley](https://github.com/Theralley).

---

<details>
<summary><b>Upstream Linux README (unchanged) — click to expand</b></summary>

![image](https://github.com/shiocd/forscan-linux/assets/664928/f0c852db-7fff-4851-9b60-4f1c3daf8b57)

### WHAT IS THIS THING ?
A way to run the 32-bit forscan windows software (forscan.org) in x86-64 linux env.


### BUT WHY ?!?
I don't own any windows computers and I don't want to get one for running forscan.

Forscan itself works great with wine.

However, there are often annoying amount of problems in many distros with installing and running wine32 environment. Also, you might want some isolation because wine32 pulls in tens of i386 libraries.

Docker to the rescue!


### Prerequisites

0) I'm using OBDLink EX adapter, anyhing else might not work at all
1) make sure your user is member of the dialout group, for OBD adapter access
2) plug in the OBD adapter, check that it shows up in dmesg/lsusb/dev (as /dev/ttyUSB0)
3) install docker and ensure your user can run docker, user has to be member of the docker group
4) if you need to override the OBD device, you can do it via ENV like so:
   `DEV=/dev/ttyACM0 make ...`


### Installation
To run these commands, you need gnu make OS package.

**`make build`**
 * builds the base ubuntu 22.04 wine32 image
 * it takes a while depending on network speed etc
 * in the end you should see output:
   `Successfully tagged forscan:latest`

**`make init`**
 * download and install forscan_setup.exe
 * run forscan for first time
 * make all necessary configuration changes you want within the program:
   * configure connection type as COM and comms port as COM1
   * disable demo mode
   * suppress nag dialogs
   * insert activation key if needed
   * test that OBD connection works
 * when happy with all changes, close the program
 * all changes made will be saved

**`make winecfg`**
 * if you want to change font size or other wine settings


### Daily usage
**`make run`**
 * run forscan
 * the *shared* directory is accessible inside container as /home/forscan/FORScan
 * use the directory for storing profiles, logs, license key etc

Everything else in the container is not saved between runs!

**`make update`**
 * fetch latest forscan release and update image

**`make config`**
 * run this if you ever need to make configuration changes that persist between runs

**`make clean build init`**
 * if you mess something up and want to start fresh


### Notes
The docker process will download approx 200 MB of stuff.
Final docker image size is around 1.5 GB.


### Demo images
![image](https://github.com/shiocd/forscan-linux/assets/664928/19396343-49fe-4201-9335-f5755f2d028a "Access vehicle, module list")
![image](https://github.com/shiocd/forscan-linux/assets/664928/c5662fd0-2bbe-41df-9b7d-70011b8e31ee "DTC list")


## DISCLAIMER
* No warranty, no support, no nothing.
* It works for me, it might work for you.
* Feel free to fork and send pull requests for any improvement.

**IF ANYTHING BREAKS, YOU GET TO KEEP BOTH PIECES.**

</details>

---

## Disclaimer for the macOS fork

Same deal, more so. This runs FORScan through x86 emulation, wine, and a socat
serial bridge. It is aimed at **reading** diagnostics while it is being tested.
Do not use it to program modules or write As-Built data — use a real Windows
environment for anything that writes to a vehicle.

