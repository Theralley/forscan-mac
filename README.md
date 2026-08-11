# FORScan on macOS

**Run [FORScan](https://forscan.org), the Ford/Mazda/Mercury/Lincoln diagnostic tool,
on an Apple Silicon Mac, in Docker, with a real USB OBD-II adapter.**

FORScan is a 32-bit Windows application. There is no Mac build and there never has
been. This runs the real thing under wine in a container, puts its window in your
browser, and bridges a USB adapter into it that Docker Desktop cannot otherwise see.

> ### Status: works, and one thing is still untested
>
> | | |
> |---|---|
> | Builds and runs on Apple Silicon | verified |
> | FORScan 2.3.71 installs, GUI renders | verified |
> | Serial chain, container to USB adapter | verified |
> | Real bbfly VINT-TT55502 adapter | verified, `ELM327 v1.5` over the full chain |
> | FORScan itself finds the adapter | verified, `Adapter found on COM1` in its own log |
> | Live vehicle: modules, DTCs, live data | **never tested** |
>
> Everything up to and including the adapter is proven with real hardware. A car has
> never been on the other end of it. Treat this as experimental, and read
> [Do not use this for module programming](#do-not-use-this-for-module-programming)
> before going near a vehicle.
>
> Open verification items are tracked as
> [issues](https://github.com/Theralley/forscan-mac/issues). Each one says what was
> actually verified and what was assumed.

**Full documentation: [README-mac.md](README-mac.md).** This page is the overview.

---

## Why this fork exists

Upstream [shiocd/forscan-linux](https://github.com/shiocd/forscan-linux) solves the
hard part. FORScan runs well under wine, but wine32 drags in a hundred i386 libraries,
so putting it in a container is the sane move. That work is entirely upstream's, and it
is good.

It just makes three assumptions that are all false on a Mac:

| Upstream assumes | On an M-series Mac | What this fork does |
|---|---|---|
| Host is x86-64 | Host is arm64 | Image pinned `--platform=linux/amd64`, run under Docker Desktop emulation |
| Host runs X11, forwarding `/tmp/.X11-unix` and using `--net=host` with `xauth` | No X server at all | Container ships its own X server (`Xvnc`), window manager and web client; you connect over VNC |
| Adapter passes through as `--device /dev/ttyUSB0` | Docker Desktop on macOS has no USB passthrough whatsoever | A `socat` bridge carries the serial stream over localhost TCP |

Upstream also `docker commit`s the container after every settings change. Here the wine
prefix lives in a named volume, so settings, profiles and your licence survive normally.

The original Linux files are untouched. `Makefile`, `Dockerfile` and the `*.sh` scripts
still work on Linux exactly as upstream intends. Everything Mac-specific is in
`Dockerfile.mac` and `mac/`.

---

## How it works

Three separate problems, three separate mechanisms.

### 1. Running 32-bit Windows code on arm64

```
your Mac (arm64)
└── Docker Desktop VM
    └── container, --platform linux/amd64        <- emulated
        └── wine 6.0.3, WINEARCH=win32
            └── FORScan.exe (32-bit PE)          <- emulated again
```

Rosetta 2 has no 32-bit x86 support. amd64 code gets Rosetta, but the actual 32-bit
FORScan binary runs under `qemu-i386` via the `binfmt_misc` handler registered in the
Docker VM. That is a hard performance floor and the reason first start is slow. Once
running it is fine, and round trips to the adapter measure 11 to 18 ms.

### 2. Getting the window onto your screen

There is no X server on macOS to forward to, so the container brings its own:

```
Xvnc (TigerVNC) ──> openbox ──> FORScan window
   │                  └── without a WM, FORScan has no titlebar and cannot be moved
   ├──> :5900 ──> published to 127.0.0.1:5901 ──> macOS Screen Sharing
   └──> websockify ──> :6080 ──> 127.0.0.1:6081 ──> your browser (noVNC)
```

`Xvnc` rather than `Xvfb`, because Xvfb cannot resize an existing display. Xvnc
implements RandR desktop resizing, which is what noVNC's "Remote Resizing" drives.

### 3. Reaching the USB adapter

Docker Desktop for macOS cannot pass `/dev/cu.*` into a container at all, so the serial
stream travels over localhost TCP instead:

```
 OBD-II port ─── USB ─── /dev/cu.usbserial-XXXX
                              │
              mac/obd-bridge.sh (socat, on the Mac)
                              │  TCP 127.0.0.1:7799
                              ▼
              socat in the container ──> PTY ──> wine COM1 ──> FORScan
```

Both ends are `socat`. The host side binds `127.0.0.1` only, so the car's bus is never
exposed to your network, and it runs `max-children=1`, because two clients sharing one
tty would splice their command streams together on a live CAN bus.

The adapter is found by USB vendor/product ID, not by its `/dev/cu.*` name. macOS
derives that name from the USB *location* for any chip without a serial number — a
CH340 has none — so moving the adapter to another port, or adding a USB-C→USB-A
adapter, renames it. The bridge also watches for the device disappearing and
reconnects when it comes back, wherever it comes back. See
[README-mac.md](README-mac.md#the-device-path-is-not-the-adapter).

Wine needs two things before it will offer `COM1`: a `dosdevices/com1` symlink so it can
open the port, and an entry under `HKLM\Software\Wine\Ports` so the port enumerates in
FORScan's dropdown. The entrypoint sets up both.

### Everything in one picture

```
   ~/Downloads ──(read-only)──┐
   shared/license ────────────┤
                              ▼
  ┌───────────────── container (linux/amd64) ─────────────────┐
  │  Xvnc + openbox + noVNC          wine32 + FORScan 2.3.71  │
  │       │                               │      │            │
  │       │                          drive D: L:  COM1        │
  │       │                                       │           │
  └───────┼───────────────────────────────────────┼───────────┘
      :5901 / :6081                          TCP :7799
          │                                       │
     your browser                        mac/obd-bridge.sh
     Screen Sharing                              │
                                          /dev/cu.usbserial-*
                                                 │
                                          OBD-II ── vehicle
```

The wine prefix (`forscan-wine` volume) holds your licence and settings. `shared/` is a
bind mount, which is how FORScan's log reaches your Mac.

---

## Quick start

Needs Docker Desktop running, plus `brew install socat` for a real adapter.

```bash
./mac/fsmac doctor     # preflight: Docker, emulation, socat, ports, adapters
./mac/fsmac build      # ~5 min under emulation, 1.67 GB image
./mac/fsmac install    # fetches the latest FORScan and silent-installs it
```

With an adapter plugged in, start the bridge in its own terminal and leave it running:

```bash
./mac/obd-bridge.sh
```

Then:

```bash
./mac/fsmac run
```

Open <http://127.0.0.1:6081/>. That is the helper page: your Hardware ID with a Copy
button that reaches the macOS clipboard, live adapter and vehicle status, the
forscan.org licence links, and a button through to FORScan itself.

---

## What the `mac/` tooling adds

Beyond getting it to start, these are the things that turned out to matter.

`fsmac fslog` puts FORScan's own log on your Mac, filtered. It is the fastest way to
answer "why did it not connect?", and it says things the GUI never shows. One real
session was 2,204 lines of which 2,045 were `Profiling: 13 ms`; the filter leaves the
159 that matter.

The Hardware ID is now stable. Docker randomises the container MAC and hostname on every
run, and FORScan derives its licence-bound Hardware ID from exactly those, so it
reported a different ID on each of its first 14 launches. An Extended licence bought
against one would have been dead on the next start, with nothing explaining why. Both
are now pinned.

`Load license key` reads your real Downloads folder, mounted read-only as wine drive
`D:`, so there is no copy-it-somewhere-first step.

Two dead buttons have working replacements. FORScan's "Copy to Clipboard" cannot cross
the VNC clipboard, and its forscan.org links have no browser to open. The helper page
does both.

Downloads resolve the latest version from forscan.org, resume if interrupted, and are
checked against a checksum ledger. Upstream pins a stale 2.3.65 URL.

Desktop resolution can be changed live for large displays, from the browser UI or the
CLI.

The test suite needs no adapter and no car: 57 unit and 7 container tests against a
simulated ELM327.

### Commands

`doctor` `build` `fetch` `install` `update` `versions` `run` `stop` `vnc` `resize`
`resolutions` `detect` `probe` `selftest` `test` `logs` `status` `fslog` `license`
`hwid` `open` `shell` `winecfg` `clean` `purge`

Run `./mac/fsmac` with no arguments for the list, or see the
[command reference](README-mac.md#command-reference).

---

## Security posture

This puts a remote-controllable desktop in front of a serial link to a car's CAN bus, so
the boundaries are worth stating.

noVNC is origin-locked. Binding to `127.0.0.1` is not sufficient on its own, because
same-origin policy does not apply to WebSockets. Any page in any open tab could
otherwise connect to `ws://127.0.0.1:6081/websockify` and speak raw RFB to a passwordless
VNC server driving FORScan. websockify runs `ExpectOrigin`, and a foreign `Origin` gets
`403`.

The container is unprivileged: `--cap-drop=ALL`, `no-new-privileges`, `--pids-limit` and
`--memory`, on a dedicated bridge network with inter-container communication disabled.

`~/Downloads` is mounted read-only, and `FORSCAN_HOST_DIR=none` opts out of it entirely.

Downloads are https-only end to end, and the installer is checked against a checksum
ledger before it is promoted.

One known gap: the VNC server has no password. It is reachable only from `127.0.0.1`, so
this is a local-user boundary rather than a network one, but any local process running as
you can attach to the session.

---

## Testing

```bash
./mac/fsmac test          # syntax + shellcheck + 57 unit + 7 container tests
./mac/fsmac test --unit   # no Docker, runs in seconds
```

No adapter and no car required. `tests/elm327_sim.py` stands in for the hardware, either
on a TCP port (replacing the bridge) or on a PTY (replacing the adapter). `mac/fsmac` is
written so that sourcing it defines functions and does nothing else, which is what lets
the unit tests call its internals directly.

Every case in there is a bug that actually shipped: the truncated installer that still
passes a PE32 magic check, the state file that used to be `source`d, the live pid that
owns no listener, `2.3.9` sorting above `2.3.71`, and an empty-array expansion that broke
`run` for anyone without an adapter.

---

## Do not use this for module programming

Read-only diagnostics is what this stack is good for: DTCs, live data, module inventory.

Do not use it for As-Built writes or module programming. The chain is long, running from
QEMU emulation through wine, socat, TCP and USB serial, and every hop adds a way to
stall. A stall mid-write can leave an ECU in a state the same tool cannot recover, and
wrong As-Built bytes can disable airbags or ABS, or immobilise the car.

For anything that writes to a module, use Parallels Desktop with Windows 11 ARM. FORScan
runs there under Windows' own x86 emulation, and Parallels has genuine USB passthrough,
so the adapter is a real COM port with no bridge in the path.

---

## Credit

The original Docker and wine approach, which is the part that makes any of this possible,
is [shiocd/forscan-linux](https://github.com/shiocd/forscan-linux). This fork only adapts
it to macOS.

FORScan itself is by Alexey Savin, from [forscan.org](https://forscan.org). It is not
free software. A licence is required for anything past basic diagnostics, and this
project neither includes nor circumvents one.

macOS port by Rasmus Hamren ([@Theralley](https://github.com/Theralley)).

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

