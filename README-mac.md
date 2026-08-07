# FORScan on macOS (Apple Silicon)

macOS port by **Rasmus Hamren** ([@Theralley](https://github.com/Theralley)).
Upstream Linux implementation by [shiocd](https://github.com/shiocd/forscan-linux) —
all credit for the original Docker/wine approach goes there.

> ### Status: work in progress — being tested
>
> | | |
> |---|---|
> | Builds and runs on Apple Silicon | ✅ verified |
> | FORScan 2.3.71 installs, GUI renders | ✅ verified |
> | Serial chain (container → TCP → serial) | ✅ verified |
> | **Real bbfly VINT-TT55502 adapter** | ✅ **verified — `ELM327 v1.5` over the full chain** |
> | Live vehicle: modules, DTCs, live data | ⏳ not yet tested |
>
> The adapter talks to FORScan through the bridge. What remains untested is a real
> car on the other end of it.

Adaptation of [shiocd/forscan-linux](https://github.com/shiocd/forscan-linux) for
Apple Silicon Macs. Upstream targets x86-64 Linux and makes three assumptions that
are all false on macOS:

| Upstream assumption | Reality on an M-series Mac | Fix used here |
|---|---|---|
| Host is x86-64 | Host is arm64 | Image pinned `--platform=linux/amd64`, run under Docker Desktop emulation |
| Host runs X11 (`/tmp/.X11-unix`, `--net=host`, `xauth`) | No X server, no host networking, no X socket | Container ships its own `Xvnc` + `openbox` + noVNC; you connect by VNC |
| OBD adapter passthrough via `--device /dev/ttyUSB0` | **Docker Desktop on macOS has no USB passthrough at all** | `socat` bridge: host serial → localhost TCP → container PTY → wine `COM1` |

Upstream also re-`docker commit`s the container after every config change. Here the
wine prefix lives in a named volume (`forscan-wine`), so settings, profiles and the
activation key survive without the commit dance.

---

## Requirements

- **Docker Desktop**, running, with amd64 emulation available
- **socat** — `brew install socat` (only needed to reach a real adapter)
- **python3** — ships with the Xcode command line tools; `obd-probe.py` needs it
- **~2 GB disk** for the image, plus ~50 MB per downloaded FORScan installer
- **A FORScan licence** for anything beyond the free tier. The trial covers basic
  diagnostics; module configuration needs a paid Extended Licence from forscan.org.
  Your licence lives in the `forscan-wine` volume — see [Backing up](#backing-up).

`./mac/fsmac doctor` verifies all of the above and tells you what is missing.

## Quick start

```bash
./mac/fsmac doctor     # preflight: Docker, emulation, socat, ports, adapters
./mac/fsmac build      # ~5 min, builds the amd64 image under emulation
./mac/fsmac install    # downloads the latest FORScan and silent-installs it
```

Then **if you have an adapter**, start the bridge first, in its own terminal —
`run` will not pick it up otherwise:

```bash
./mac/obd-bridge.sh    # leave this running
```

And in your original terminal:

```bash
./mac/fsmac run        # starts FORScan and waits for the window
./mac/fsmac vnc        # opens Screen Sharing -> the FORScan window
```

Browser alternative to `vnc`: <http://127.0.0.1:6081/vnc.html>

> ⚠️ **`run`, `install` and `winecfg` each kill any running container first.**
> Do not run `./mac/fsmac run` while FORScan is already up — you will lose
> anything it has not yet saved. To shut down, either close FORScan's own window
> or use `./mac/fsmac stop`, which gives it 30 seconds to flush settings to disk.

### First thing FORScan will do wrong

**FORScan ships configured for a WiFi adapter and will ignore COM1 entirely.** You
will see this in its Log tab:

```
Checking WiFi...
No adapter found. Please check connection and try again
```

That message means *"you have not switched the connection type yet"* — not that
your bridge is broken. Fix it inside FORScan: open its settings, set
**connection type = COM**, **port = COM1**, then reconnect. The setting persists,
provided you exit cleanly (see the warning above).

## Command reference

| Command | What it does |
|---|---|
| `doctor` | preflight every dependency, port and adapter |
| `build` | build the amd64 image (~5 min under emulation) |
| `fetch [ver]` | download FORScan; default is the latest release |
| `install` | silent-install into the `forscan-wine` volume — **kills any running container** |
| `update` | fetch latest + reinstall, keeping settings and licence |
| `versions` | latest available vs downloaded vs installed |
| `run` | launch FORScan — **kills any running container** |
| `stop` | graceful shutdown, 30s for FORScan to save settings |
| `vnc` | open macOS Screen Sharing at the session |
| `resize WxH` / `resolutions` | change desktop resolution live |
| `detect` / `probe` | identify adapters / find the working baud rate |
| `selftest` | talk ELM327 over COM1 from inside the container |
| `logs` / `status` | follow the container log / show current state |
| `shell` | bash inside the container, for debugging |
| `winecfg` | wine settings GUI — **kills any running container** |
| `clean` | remove container + image. **Keeps** the wine volume and your licence |
| `purge` | ⚠️ also **deletes the `forscan-wine` volume — your licence key and all settings go with it** |

## Screen resolution

The desktop size is changeable **live, without restarting FORScan** — useful on a
large display, where the default 1440x900 wastes most of the screen.

**From the browser UI** (easiest): open <http://127.0.0.1:6081/vnc.html>, expand the
control panel on the left, and set **Scaling Mode → Remote Resizing**. The desktop
then follows your browser window — drag it bigger and the resolution follows.

**From the CLI:**

```bash
./mac/fsmac resolutions        # current size + presets
./mac/fsmac resize 1920x1080   # any size works, not just the presets
./mac/fsmac resize 2560x1440
GEOMETRY=1920x1200 ./mac/fsmac run   # different size at startup
```

Two pieces make this work, and both are deliberate:

- **Xvnc (TigerVNC) rather than Xvfb + x11vnc.** Xvfb cannot resize an existing
  display, so the resolution control would have been inert. Xvnc implements RandR
  desktop resizing, which is what the client's resize request drives. Sizes outside
  the preset list get a synthetic modeline — timings are meaningless on a virtual
  display, so a minimal one is fine.
- **openbox as a window manager.** Without one, FORScan has no titlebar: it cannot be
  moved, resized or maximised, so a bigger desktop would just be a bigger empty area
  with a small window pinned in the corner. With openbox you get normal decorations
  and maximise.

## Versions

`fetch` always resolves the newest release from forscan.org rather than a hardcoded
URL (upstream pins 2.3.65, which is long stale).

```bash
./mac/fsmac fetch            # latest release
./mac/fsmac fetch 2.3.65     # pin a specific version
./mac/fsmac update           # fetch latest + reinstall (keeps settings/licence)
./mac/fsmac versions         # latest available vs downloaded vs installed
```

Downloads go to a per-version `.part` file and are promoted only after the size
matches `Content-Length`. forscan.org throttles repeat downloads hard, so transfers
resume (`curl -C -`) instead of restarting — and a failed attempt can never
overwrite a good cached installer. Re-running `fetch` on an intact cached copy skips
the download entirely.

---

## OBD adapters

### bbfly VINT-TT55502 (ELMconfig) — supported

The [bbfly VINT-TT55502](http://www.bbflyobd.com/products/show/564.html) works with
this setup. Three things make it viable:

- **The HS-CAN/MS-CAN switch is a physical toggle on the dongle**, not software
  controlled. That matters enormously: a socat bridge carries the serial byte stream
  but *not* FTDI control-line or bitbang commands. A software-switched adapter could
  not switch buses through this bridge; this one switches fine because you flip it by
  hand. FORScan will prompt you when it needs the other bus.
- **No macOS driver install.** macOS 26 ships both relevant drivers as DriverKit
  extensions — `com.apple.DriverKit-AppleUSBFTDI.dext` and
  `com.apple.DriverKit-AppleUSBCHCOM.dext`. Listings for this model show two hardware
  variants (genuine FTDI FT232RL + PIC18F2580, and CH340 + PIC 25K80); both are
  covered natively. Nothing from bbflyobd.com's download page is needed on a Mac —
  it only carries Windows ELMConfig software and PDF user guides.
- **The baud rate is 38400 — *not* the advertised 500 kbit/s.** Every listing for
  this adapter says "constant speed 500kbit/s". That is the **CAN bus** speed, not
  the USB-serial link. Measured on real hardware, the serial link answers at
  **38400**; at 500000 you get silence. This is exactly why `obd-probe.py` exists —
  trust it over the marketing copy.

  Non-standard rates are still supported for adapters that genuinely use them: macOS
  uses literal `speed_t` values (`B115200 == 115200`), so 500000 is expressible, but
  socat rejects the `b500000` shorthand (macOS has no `B500000` constant). The bridge
  therefore uses `ispeed=/ospeed=`, and `obd-probe.py` falls back to the IOKit
  `IOSSIOSPEED` ioctl (`0x80085402`, verified against `<IOKit/serial/ioss.h>`).

### Bringing up an adapter

```bash
./mac/fsmac detect        # what is plugged in, and its chipset
./mac/fsmac probe         # find the baud that answers with an ELM327 banner
./mac/obd-bridge.sh       # start the bridge (own terminal, leave running)
./mac/fsmac selftest      # prove the whole chain before trusting FORScan to it
./mac/fsmac run
```

`probe` writes the working rate to `.obd-baud`, and `obd-bridge.sh` picks it up
automatically — so you only discover the baud once. Override any time with
`--baud`, or `$OBD_BAUD`. Precedence is `--baud` > `$OBD_BAUD` > `.obd-baud` >
**38400**.

`selftest` talks ELM327 directly over `COM1` from inside the container and reports
the banner — it isolates adapter/baud/bridge problems from FORScan problems.

> **A passing `selftest` does not mean the car is reachable.** It proves the chain
> from the container to *the adapter*. The adapter answers whether or not it is
> plugged into a vehicle, so a green selftest plus a FORScan that will not connect
> points at the car side, not the bridge.

FORScan's own baud setting applies to the container-side PTY and is effectively
ignored; the rate that matters is the bridge's `--baud`, which touches real hardware.

### When FORScan still will not connect

Work down this list — the bridge is rarely the problem once `selftest` passes:

| Symptom | Likely cause |
|---|---|
| `Checking WiFi... No adapter found` | connection type is still WiFi — set it to COM1 |
| COM1 missing from the dropdown | the bridge was not running when the container started; `stop`, start the bridge, `run` again |
| `selftest` passes, FORScan cannot see the vehicle | ignition not on, or adapter not seated in the OBD port |
| Some modules missing / read fails | wrong bus — flip the physical HS-CAN/MS-CAN switch on the dongle |
| `selftest` says "got data but no ELM327 banner" | baud mismatch — re-run `./mac/fsmac probe` |
| Nothing at all after unplugging/replugging | the device node changed; restart the bridge |

### Backing up

`purge`, a Docker factory reset, or a lost volume takes your **paid licence key**
with it. It costs one command to avoid:

```bash
# back up
docker run --rm -v forscan-wine:/data -v "$PWD":/backup alpine \
  tar czf /backup/forscan-wine-backup.tar.gz -C /data .

# restore
docker volume create forscan-wine
docker run --rm -v forscan-wine:/data -v "$PWD":/backup alpine \
  tar xzf /backup/forscan-wine-backup.tar.gz -C /data
```

Do this once after activating your licence and after any configuration you would
not want to redo.

> **Do not use port 7000.** macOS ControlCenter (AirPlay Receiver) listens there by
> default. An early version of this script probed the port, saw *something*
> answering, and cheerfully bridged FORScan's `COM1` to AirPlay. The default is now
> **7799**, `obd-bridge.sh` refuses to start on an occupied port, and `fsmac`
> cross-checks a state file (`.obd-bridge.state`) with the recorded pid rather than
> trusting a bare port probe.

Everything binds to `127.0.0.1` — neither the VNC session nor the car bus is exposed
to the network.

---

## Verified on this machine

- macOS 26.2, Apple Silicon (arm64), Docker Desktop 4.73.0
- `linux/amd64` emulation works; `i386` binfmt handler is registered in the Docker VM
- 32-bit i386 ELF binaries execute inside an emulated amd64 container
- `wine-6.0.3` (Ubuntu 22.04 `wine32:i386`) creates a win32 prefix and runs 32-bit PEs
- **FORScan 2.3.71 installs and its GUI renders** — window `"FORScan v2.3.71 release"`,
  Log / Configuration / Modules / Profiles UI, driven over VNC
- **Full serial chain passes end-to-end against a real bbfly VINT-TT55502**:
  container → TCP → host socat → USB serial → adapter returned `ELM327 v1.5`
  via `fsmac selftest`, at 38400 baud
- Wine enumerates the port: `HKLM\HARDWARE\DEVICEMAP\SERIALCOMM` lists
  `\Device\Serial0` as COM1, so it appears in FORScan's dropdown
- Opening a port at a non-standard 500000 baud on macOS succeeds (needed by some
  other adapters, though not this one)

Not yet verified: **a live vehicle** — module scan, DTC read, live data. Everything
up to and including the adapter is proven.

## Files

| File | Purpose |
|---|---|
| `Dockerfile.mac` | amd64 image: wine32 + Xvnc + openbox + noVNC + socat |
| `mac/fsmac` | driver (replaces the Linux `Makefile`) |
| `mac/entrypoint.sh` | starts X/VNC, wires the serial bridge, runs FORScan |
| `mac/obd-bridge.sh` | host-side serial ↔ TCP bridge |
| `mac/obd-probe.py` | chipset identification + baud-rate finder (stdlib only) |

The upstream `Makefile`, `Dockerfile`, and `*.sh` are untouched — this sits alongside
them, so the repo still works on Linux.

---

## Honest limitations

**Read-only diagnostics (DTCs, live data, module inventory) is what this stack is
good for.** The chain is long: QEMU/Rosetta x86 emulation → wine 6.0.3 → socat → TCP
→ USB serial. Every hop adds latency and a failure mode.

**Do not use this for module programming / As-Built writes.** A stall or dropped byte
mid-write can leave an ECU in a bad state, and this path has far more places to stall
than a native Windows setup. For configuration changes use a real Windows
environment.

If you need to write to a module, use a VM instead. **Parallels Desktop** running
Windows 11 ARM executes FORScan under Windows' own x86 emulation and — critically —
has genuine USB passthrough, so the adapter appears as a real COM port with no socat
bridge in the path. That is the setup for anything that writes to the car.
