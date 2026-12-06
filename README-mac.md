# FORScan on macOS (Apple Silicon)

macOS port by **Rasmus Hamren** ([@Theralley](https://github.com/Theralley)).
Upstream Linux implementation by [shiocd](https://github.com/shiocd/forscan-linux).
All credit for the original Docker/wine approach goes there.

> ### Status: work in progress, being tested
>
> | | |
> |---|---|
> | Builds and runs on Apple Silicon | verified |
> | FORScan 2.3.71 installs, GUI renders | verified |
> | Serial chain (container → TCP → serial) | verified |
> | Real bbfly VINT-TT55502 adapter | verified, `ELM327 v1.5` over the full chain |
> | Adapter survives changing USB port | verified on hardware, see below |
> | Live vehicle: modules, DTCs, live data | verified, Mondeo 2016 2.0 TDCi, 27 modules |
> | As-Built write + service procedure | done once (BCM), see [Honest limitations](#honest-limitations) |
> | FORScan 2.3.72 | **broken** under wine32/qemu, pinned to 2.3.71 |
> | End-to-end test (FORScan vs simulated PCM) | green, `./mac/fsmac test --e2e` |
>
> First real car session: 2026-12-06. Notes are in
> [`docs/car-sessions/`](docs/car-sessions/).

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
- socat, via `brew install socat` (only needed to reach a real adapter)
- python3, which ships with the Xcode command line tools. `obd-probe.py` needs it,
  and so does `obd-bridge.sh` — it identifies the adapter by USB ID rather than
  guessing from the device name, and there is deliberately no guessing fallback
- **~2 GB disk** for the image, plus ~50 MB per downloaded FORScan installer
- **A FORScan licence** for anything beyond the free tier. The trial covers basic
  diagnostics; module configuration needs a paid Extended Licence from forscan.org.
  Your licence lives in the `forscan-wine` volume. See [Backing up](#backing-up).

`./mac/fsmac doctor` verifies all of the above and tells you what is missing.

## Quick start

```bash
./mac/fsmac doctor     # preflight: Docker, emulation, socat, ports, adapters
./mac/fsmac build      # ~5 min, builds the amd64 image under emulation
./mac/fsmac install    # downloads the latest FORScan and silent-installs it
```

Then **if you have an adapter**, start the bridge first, in its own terminal.
`run` will not pick it up otherwise:

```bash
./mac/obd-bridge.sh    # leave this running
```

And in your original terminal:

```bash
./mac/fsmac run        # starts FORScan and waits for the window
./mac/fsmac vnc        # opens Screen Sharing -> the FORScan window
```

**Open <http://127.0.0.1:6081/> first.** The helper page has the Hardware ID with a
working Copy button, live adapter/vehicle status, and the licence links.
FORScan itself is one click from there, or directly at
<http://127.0.0.1:6081/vnc.html>.

Two things you will want within the first ten minutes:

```bash
./mac/fsmac fslog -f   # FORScan's own log - why it did or did not connect
./mac/fsmac license    # the Hardware ID a licence would be bound to
```

**Buying an Extended licence?** Read [Licence key](#licence-key) first. The ID it
binds to is derived from the container's MAC and hostname, and this setup had to pin
both to stop it changing on every launch. `Load license key` reads straight from your
Mac's Downloads folder (drive `D:`).

> **`run`, `install` and `winecfg` each kill any running container first.**
> Do not run `./mac/fsmac run` while FORScan is already up, because you will lose
> anything it has not yet saved. To shut down, either close FORScan's own window
> or use `./mac/fsmac stop`.
>
> **Only closing FORScan's own window (its X) saves its settings.** `stop` ends the
> container cleanly, but FORScan writes `settings.ini` only on its own exit path, and
> a signal does not take that path. If you `stop` instead, you lose the connection
> type, the COM port and any "don't show again" choices made in that session.

### What happens when you press Connect

FORScan ships configured for a WiFi adapter, so the first thing you see is:

```
Checking WiFi...
No adapter found. Please check connection and try again
```

**Do not chase this. It is not the failure.** FORScan tries WiFi, gives up after
about five seconds, then falls back to COM1 by itself and finds the adapter. Straight
from its own log:

```
10:01:47.292 [Ford Vehicle] No ELM on IP 0A00A8C0, port 35000   ← WiFi gave up
10:01:47.297 [Ford Vehicle] Trying COM1, device \Device\Serial0
10:01:47.691 [Comm Adapter] ELM327 detected!
10:01:47.754 [Ford Vehicle] Adapter found on COM1, 115200 bps
10:01:49.102 [Ford Vehicle] Unable to find PCM                  ← the actual problem
```

Setting **connection type = COM**, **port = COM1** in FORScan's settings is still
worth doing, because it skips the pointless five-second timeout, but it is a convenience,
not a fix. The setting persists provided you exit cleanly (see the warning above).

The line that matters is the one *after* `Adapter found on COM1`. If it says
`Unable to find PCM`, the adapter is fine and the **car** is not answering: ignition
off, adapter not seated in the OBD port, or the HS-CAN/MS-CAN switch in the wrong
position.

`./mac/fsmac fslog -f` shows all of this live while you work. See
[Read the log before you read the screen](#read-the-log-before-you-read-the-screen).

## Command reference

| Command | What it does |
|---|---|
| `doctor` | preflight every dependency, port and adapter |
| `build` | build the amd64 image (~5 min under emulation) |
| `fetch [ver]` | download FORScan; default is the latest release |
| `install` | silent-install into the `forscan-wine` volume. **Kills any running container** |
| `update` | fetch latest + reinstall, keeping settings and licence |
| `versions` | latest available vs downloaded vs installed |
| `run` | launch FORScan. **Kills any running container** |
| `stop` | graceful shutdown, 30s for FORScan to save settings |
| `vnc` | open macOS Screen Sharing at the session |
| `resize WxH` / `resolutions` | change desktop resolution live |
| `detect` / `probe` | identify adapters by USB id / find the working baud rate (**stop the bridge first**, `probe` claims the device exclusively) |
| `selftest` | talk ELM327 over COM1 from inside the container |
| `test [--unit\|--e2e]` | run the test suite against a simulated adapter, no hardware needed |
| `logs` / `status` | follow the container log / show current state |
| `fslog [-f] [-a] [N]` | FORScan's **own** log: why it did or did not connect |
| `license [file]` | show the Hardware ID / stage a licence key for `Load license key` |
| `license install <file> [--force]` | import a forscan.org key straight into the wine registry (container must be stopped) |
| `hwid` | Hardware ID → the macOS clipboard (FORScan's own copy button cannot) |
| `open` | open the link FORScan last tried to open, in the Mac's browser |
| `shell` | bash inside the container, for debugging |
| `winecfg` | wine settings GUI. **Kills any running container** |
| `clean` | remove container + image. **Keeps** the wine volume and your licence |
| `purge` | also **deletes the `forscan-wine` volume. Your licence key and all settings go with it** |

## Screen resolution

The desktop size is changeable **live, without restarting FORScan**. Useful on a
large display, where the default 1440x900 wastes most of the screen.

**From the browser UI** (easiest): open <http://127.0.0.1:6081/vnc.html>, expand the
control panel on the left, and set **Scaling Mode → Remote Resizing**. The desktop
then follows your browser window. Drag it bigger and the resolution follows.

**From the CLI:**

```bash
./mac/fsmac resolutions        # current size + presets
./mac/fsmac resize 1920x1080   # any size works, the presets are only shortcuts
./mac/fsmac resize 2560x1440
GEOMETRY=1920x1200 ./mac/fsmac run   # different size at startup
```

Two pieces make this work, and both are deliberate:

- **Xvnc (TigerVNC) rather than Xvfb + x11vnc.** Xvfb cannot resize an existing
  display, so the resolution control would have been inert. Xvnc implements RandR
  desktop resizing, which is what the client's resize request drives. Sizes outside
  the preset list get a synthetic modeline, because timings are meaningless on a virtual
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

### Known-bad versions

**FORScan 2.3.72 does not work here.** Under wine32 on qemu it shows
"Initialization error 2" and never writes its log. The manifest marks it:

```
bad  2.3.72  shows "Initialization error 2" under wine32/qemu and never writes its log
```

`fetch` (latest) then warns and takes the newest version not marked bad, which is
2.3.71. Asking for a bad version explicitly fails unless `FSMAC_ALLOW_BAD=1` is set.
`versions` warns when the latest release is a bad one.

Downloads go to a per-version `.part` file and are promoted only after the size
matches `Content-Length`. forscan.org throttles repeat downloads hard, so transfers
resume (`curl -C -`) instead of restarting, and a failed attempt can never
overwrite a good cached installer. Re-running `fetch` on an intact cached copy skips
the download entirely.

### Installer checksums

forscan.org publishes no checksums, so `mac/forscan-installers.manifest` is a
trust-on-first-use ledger: whatever `fetch` downloaded once and was recorded there,
it refuses to silently accept different bytes for afterwards.

```
2.3.71  f5046e612851369979f60d74101762aead7afa8cf62e37e3e82d3b581458e4d6  48178528
```

The checksum is verified **before** the `.part` file is promoted, so a mismatched
installer never becomes the thing `install` runs. A version that is not in the ledger
prints its hash and a note rather than failing. Add the line to pin it.

This is not a signature check. It proves today's download matches the one that was
verified working, nothing more. A mismatch means either forscan.org re-cut the release
under the same version number, or you are not talking to forscan.org. Work out which
before installing.

---

## OBD adapters

### bbfly VINT-TT55502 (ELMconfig), supported

The [bbfly VINT-TT55502](http://www.bbflyobd.com/products/show/564.html) works with
this setup. Three things make it viable:

- **The HS-CAN/MS-CAN switch is a physical toggle on the dongle**, not software
  controlled. That matters enormously: a socat bridge carries the serial byte stream
  but *not* FTDI control-line or bitbang commands. A software-switched adapter could
  not switch buses through this bridge; this one switches fine because you flip it by
  hand. FORScan will prompt you when it needs the other bus.
- **No macOS driver install.** macOS 26 ships both relevant drivers as DriverKit
  extensions: `com.apple.DriverKit-AppleUSBFTDI.dext` and
  `com.apple.DriverKit-AppleUSBCHCOM.dext`. Listings for this model show two hardware
  variants (genuine FTDI FT232RL + PIC18F2580, and CH340 + PIC 25K80); both are
  covered natively. Nothing from bbflyobd.com's download page is needed on a Mac.
  It only carries Windows ELMConfig software and PDF user guides.
- **The baud rate is 38400, not the advertised 500 kbit/s.** Every listing for
  this adapter says "constant speed 500kbit/s". That is the **CAN bus** speed, not
  the USB-serial link. Measured on real hardware, the serial link answers at
  **38400**; at 500000 you get silence. This is exactly why `obd-probe.py` exists.
  Trust it over the marketing copy.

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
automatically, so you only discover the baud once. Override any time with
`--baud`, or `$OBD_BAUD`. Precedence is `--baud` > `$OBD_BAUD` > `.obd-baud` >
**38400**.

### The device path is not the adapter

Nothing here matches on `/dev/cu.*` names, and that is deliberate.

macOS names a USB serial port after the chip's **serial number** when it has one,
and after the port's **USB location** when it does not. A CH340 — the chip in most
cheap ELM327 clones, including one of the two bbfly variants — reports no serial
number. So the same adapter is `/dev/cu.usbserial-1140` in one socket and
`/dev/cu.usbserial-202310` in the next. Plugging it into a different port, or
putting a USB-C→USB-A adapter or a hub in front of it, renames it. An FTDI adapter
does have a serial number and keeps its name; a CH340 does not and cannot.

Measured on the bbfly here, one physical adapter across three sockets:

```
/dev/cu.usbserial-1140   →   /dev/cu.usbserial-1120   →   /dev/cu.usbserial-1130
```

Same unit every time, three names. Its USB id stayed `1a86:7523` throughout, which
is the whole argument for matching on that instead.

Matching on the name had a second failure that is easier to hit than it sounds. The
old glob was `*usbserial*|*usbmodem*|*SLAB*|*OBDLink*`, and an ESP32 dev board
enumerates as `/dev/cu.usbmodem20232401`. With one plugged in, auto-detection
stopped with *"Multiple candidates found — pass one explicitly"*, because a name
cannot tell a car adapter from a JTAG debug port.

Detection therefore reads USB **vendor and product IDs** out of `ioreg` and ranks
what it finds:

```
$ ./mac/fsmac detect
+ /dev/cu.usbserial-1140       1a86:7523   WCH CH340
- /dev/cu.usbmodem20232401     303a:1001   Espressif dev board, not a car adapter

* pinned   + likely adapter   ? possible   - ignored
```

Known USB-serial bridge chips (FTDI, CH340/CH341/CH9102, CP210x, PL2303) rank as
adapters; a device whose name says `OBD`/`ELM327`/`OBDLink` outranks them; known
dev-board and debugger vendors are ruled out. **Ties are refused, never guessed** —
probing writes `AT` commands, so two equally plausible devices is a question for
you, not something to pick at random.

A successful `probe` pins that unit's USB ID to `.obd-adapter`. After that the
adapter is found on any port, and `--forget` unpins it:

```bash
./mac/obd-probe.py --detect            # just the current path, for scripts
./mac/obd-probe.py --remember /dev/cu.usbserial-1140
./mac/obd-probe.py --forget
```

The pin stores the vendor/product ID and serial number — never a path. A CH340 has
no serial number, so two identical CH340 adapters on one Mac still have to be named
by hand; anything else is a guess.

### Moving the adapter while the bridge is running

The bridge supervises `socat` and reconnects by itself. Unplug the adapter, move it
to another USB port, plug it back in:

```
adapter gone from /dev/cu.usbserial-1120 (unplugged, or moved to another USB port)
waiting for it to come back...
adapter back at /dev/cu.usbserial-1130 - reconnecting
```

That transcript is a real one. `socat` is respawned against the new path, the bridge
process itself never restarts, and `selftest` then still returns `ELM327 v1.5` over
the full container → wine → `COM1` chain.

The TCP port does not change, so a running FORScan keeps its `COM1`. `--no-reattach`
restores the old behaviour of stopping instead, and `$OBD_REATTACH_TIMEOUT` (seconds,
`0` = wait forever) bounds the wait.

**It reconnects to that adapter, or to nothing.** Reattaching happens unattended, so
"the unit I was serving is gone, but here is a different one that also looks like an
adapter" is not an acceptable answer — it would resume writing `AT` commands to
hardware you never selected, on a live vehicle bus. The bridge pins the adapter's USB
ID at startup and requires it to match on the way back; if it cannot pin one (a
Bluetooth or virtual port has no USB ID), it says so and disables reconnecting rather
than guessing.

This matters because `socat` with `fork` opens the tty **per connection**, not at
startup. An unplugged adapter left the listener happily accepting while every child
died — a bridge that reported "up" and was completely dead. If a bridge is somehow
left in that state, `doctor` and `status` now say so instead of just "down":

```
OBD bridge                 down
  the bridge is serving /dev/cu.usbserial-202310, which is gone - the adapter is
  now at /dev/cu.usbserial-1140 (it moved USB port). Restart ./mac/obd-bridge.sh.
```

**One client at a time, by design.** The bridge runs `max-children=1`: a second
connection waits in the listen backlog instead of opening the same tty. Two clients
sharing the port would splice their command streams together on a live CAN bus.

`probe` likewise refuses to run while a bridge is serving the same device, and tells
you to stop it first (`--force` overrides). It checks `.obd-bridge.state` for a live
pid to decide that, not `TIOCEXCL`, which on macOS succeeds even when another
process already has the device open and so cannot detect a running bridge. `TIOCEXCL`
is still set once probing starts, to keep later openers out. Order matters: probe,
then bridge, then run.

`probe` sends `ATZ` (a full adapter reset) only when `ATI` draws no reply at all.
That fallback is what actually detected the bbfly here. Pass `--no-reset` to suppress
it if you are probing next to a session you would rather not drop.

`selftest` talks ELM327 directly over `COM1` from inside the container and reports
the banner. It isolates adapter/baud/bridge problems from FORScan problems.

> **A passing `selftest` does not mean the car is reachable.** It proves the chain
> from the container to *the adapter*. The adapter answers whether or not it is
> plugged into a vehicle, so a green selftest plus a FORScan that will not connect
> points at the car side, not the bridge.

FORScan's own baud setting applies to the container-side PTY and is effectively
ignored; the rate that matters is the bridge's `--baud`, which touches real hardware.

### Read the log before you read the screen

FORScan keeps a millisecond-timestamped log of every transport attempt, module
probe and failure. It is the fastest way to answer "why did it not connect?", and
it says things the GUI never shows. The entrypoint redirects it out of the wine
volume into the bind mount, so it is a plain file on the Mac:

```bash
./mac/fsmac fslog          # last 80 meaningful lines
./mac/fsmac fslog -f       # follow live
./mac/fsmac fslog -a 200   # unfiltered, including the profiling chatter
tail -f shared/logs/FORScan.log     # no Docker needed at all
```

Filtered by default, because the log is ~94% noise. A real session here was 2,204
lines of which 2,045 were `[ELM327 Adapter] Profiling: 13 ms`. The 159 that remain
are the ones you want:

```
10:01:47.292 [Ford Vehicle] No ELM on IP 0A00A8C0, port 35000     ← WiFi attempt
10:01:47.297 [Ford Vehicle] Trying COM1, device \Device\Serial0
10:01:47.691 [Comm Adapter] ELM327 detected!
10:01:47.754 [Ford Vehicle] Adapter found on COM1, 115200 bps
10:01:49.102 [Ford Vehicle] Unable to find PCM                    ← the car, not the stack
```

Two things follow from that excerpt. FORScan tries WiFi first and falls back
to COM1 on its own, so a wrong connection setting costs a 5-second timeout, not a
failure. And the baud it reports is the rate it negotiated with the container-side
*pseudo*-terminal, where baud has no meaning. It has read 38400 on one run and
115200 on the next with the bridge unchanged. The rate that touches hardware is the
bridge's.

`Unable to find PCM` means the adapter answered and the vehicle did not: ignition,
OBD port seating, or the HS/MS-CAN switch.

### When FORScan still will not connect

Work down this list. The bridge is rarely the problem once `selftest` passes:

| Symptom | Likely cause |
|---|---|
| `Checking WiFi... No adapter found` | it falls back to COM1 by itself after ~5s; check `fslog` for what happened next |
| "Adapter performance is not enough" | expected on this chain (emulation + bridge). Press OK: scans, DTCs and live data still worked on a real car |
| `Unable to find PCM` in `fslog` | adapter is fine, the car is not answering: ignition, OBD seating, HS/MS-CAN switch |
| COM1 missing from the dropdown | the bridge was not running when the container started; `stop`, start the bridge, `run` again |
| `selftest` passes, FORScan cannot see the vehicle | ignition not on, or adapter not seated in the OBD port |
| Some modules missing / read fails | wrong bus, flip the physical HS-CAN/MS-CAN switch on the dongle |
| `selftest` says "got data but no ELM327 banner" | baud mismatch, re-run `./mac/fsmac probe` |
| Nothing at all after unplugging/replugging | the device node changed; restart the bridge |

## Licence key

> **Read this before you buy an Extended licence.** FORScan binds the licence to a
> **Hardware ID**, and that ID is derived from the machine's MAC address and computer
> name, both of which Docker randomises on every `docker run`. This setup produced a
> **different Hardware ID on each of its first 14 launches**; a licence bought against
> any one of them would have been dead by the next start.
>
> `mac/fsmac` now pins both (`FORSCAN_MAC`, `FORSCAN_HOSTNAME`), which makes the ID
> stable, verified across two freshly created containers. **Do not change those two
> values after activating**, and note that the wine volume must survive too: `purge`
> destroys it, licence included.

### The helper page at <http://127.0.0.1:6081/>

**If you only read one thing here, read this.** Open that URL and you get the
Hardware ID with a **Copy** button that puts it on your real clipboard, a live
adapter/vehicle status line, and the forscan.org licence links as ordinary links in
your own browser. No terminal needed for any of it.

It is deliberately the bare port, so `http://127.0.0.1:6081/`, the address you would
guess, lands there rather than on a directory listing. `vnc.html` is one click away.

Why it has to exist at all: the two controls below are dead ends *inside* FORScan's
window, and this page is where they work instead.

### Two buttons in that dialog do not work, and cannot

FORScan's licence screen has a **Copy to Clipboard** button next to the Hardware ID
and an **Obtain free trial license** link. Both are dead ends in a container, for
different reasons. The helper page above solves both; these are the terminal
equivalents.

**`Copy to Clipboard`** copies into *wine's* clipboard. To become something you can
paste on the Mac, that has to cross wine → X11 → RFB → your VNC client → macOS. The
server half works (verified: text set on the X11 clipboard arrives at a connected VNC
client as `ServerCutText`). The last hop is the problem. **noVNC parks incoming
clipboard text in its sidebar panel** rather than the system clipboard, because a web
page cannot write the system clipboard without a user gesture. Use instead:

```bash
./mac/fsmac hwid        # prints it AND puts it on the macOS clipboard via pbcopy
```

That reads the ID out of FORScan's log and never touches the VNC clipboard at all.
(`./mac/fsmac vnc`, macOS Screen Sharing, does sync the system clipboard properly
if you want general copy/paste; the browser is the limited one.)

**`Obtain free trial license`** goes through wine's `winebrowser`, which shells out to
`xdg-open`. There is no browser in the container, so the click was a silent no-op.
Nothing happened and nothing said why. The image now ships an `xdg-open` shim that
records the URL instead:

```bash
./mac/fsmac open        # opens that link in your Mac's real browser
```

Shipping a browser into the container would mean looking at a second browser through
a VNC session inside the browser you already have open. The shim deliberately does
**not** open the host browser by itself either, because that would let anything in the
container pop arbitrary URLs on your Mac, and FORScan is a closed-source binary. One
explicit command is the price of that boundary, and `open` refuses anything that is
not `http(s)`.

Together, the trial-licence flow is: `fsmac hwid` (ID on your clipboard) →
`fsmac open` (forscan.org's request form) → paste.

### Loading the key

Click **Load license key** and pick the file straight out of your Mac's Downloads
folder. It is mounted as **drive `D:`**:

```
Load license key → D: → the file you just downloaded
```

Nothing to copy first. A Windows file dialog can only see wine drives, so a host
folder has to be mapped to a drive letter to exist at all; `D:` is that mapping.
There is also a `Downloads` shortcut on the wine desktop for when the dialog opens in
the user profile instead of at the drive list.

**`D:` is read-only.** FORScan is a closed-source Windows binary and this does hand it
your download folder, 795 files here, including things that have nothing to do with
cars. The `:ro` bind mount means it can *read* them but can never modify or delete
one (verified: both a direct write and a write through wine are refused). If you would
rather not expose the folder at all:

```bash
FORSCAN_HOST_DIR=none ./mac/fsmac run        # mount nothing; use L: below
FORSCAN_HOST_DIR=~/keys ./mac/fsmac run      # or expose a narrower folder
```

### Importing the key without the GUI

```bash
./mac/fsmac license install ~/Downloads/<key-file>
```

Stop the container first. The command checks the file before importing it:

- It must be a `.reg` file with exactly one
  `[HKEY_CURRENT_USER\Software\Astech\FORScan]` section.
- It may contain only the known licence values: `Key`, `Id`, `KeyV2`, `KeyV2src`,
  `ExpirationDate` and `EAC`.
- The key's `Id` must match your current Hardware ID. `--force` skips this check.

The import runs in a throwaway container with no network.

**Why not `regedit /S`:** the key files forscan.org sends start with a blank line, and
when wine's `regedit /S` gets such a file it imports nothing and still exits 0.
`license install` strips blank lines and CRs, imports with `wine reg import`, and then
reads the value back to check it landed.

### The staging alternative

`shared/license/` is mapped to **drive `L:`** and holds exactly the key: one
directory, nothing else in it. Use this if you set `FORSCAN_HOST_DIR=none`.

```bash
./mac/fsmac license                          # show the Hardware ID + what is staged
./mac/fsmac license ~/Downloads/<key-file>   # copy the key in, chmod 600
```

Dropping the file into `shared/license/` in Finder does the same thing. The command
exists because it also prints the Hardware ID (read out of the log, so no squinting at
the GUI or fighting the VNC clipboard).

`shared/license/` is gitignored. This repo is public and that key is paid, personal,
and bound to your hardware. Keep it out of commits.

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

Everything binds to `127.0.0.1`, so neither the VNC session nor the car bus is exposed
to the network.

---

## Security notes

This stack puts a remote-controllable desktop in front of a serial link to a car's
CAN bus, so the boundaries are worth stating plainly.

**noVNC is origin-locked.** Binding to `127.0.0.1` is not sufficient on its own:
the same-origin policy does not apply to WebSockets, so *any* page in *any* open
browser tab could connect to `ws://127.0.0.1:6081/websockify` and speak raw RFB,
driving FORScan, with `COM1` wired to the vehicle. websockify therefore runs with
`--auth-plugin ExpectOrigin`; a handshake carrying a foreign `Origin`, or none at all,
is answered `403 Invalid Origin`.

The allowlist covers `http://127.0.0.1:PORT`, `http://localhost:PORT` and
`http://[::1]:PORT`. All three, because `ExpectOrigin` is an exact string match and a
missing spelling makes the page load and then sit at "connecting" forever with nothing
in the UI to say why. Change the published port with `NOVNC_PORT` and the list follows.

**The container runs unprivileged**: `--cap-drop=ALL`,
`--security-opt=no-new-privileges`, `--pids-limit=512`, `--memory=4g`, on a dedicated
bridge network with inter-container communication disabled. It has no USB access and
no host mounts beyond the wine volume, `shared/`, and the read-only entrypoint.

**Downloads are https-only end to end**, using `--proto '=https' --proto-redir '=https'`,
so `-L` cannot be redirected onto plain http, and the installer is checksum-checked
against the ledger before it is promoted.

**Known gap: the VNC server itself has no password** (`-SecurityTypes None`). It is
reachable only from `127.0.0.1:5901`, so this costs you nothing against the network,
but any local process running as your user can attach to the session. On a
single-user Mac that is the same trust boundary as your login; on a shared machine,
treat it as a real exposure and do not leave a session up unattended.

---

## Tests

```bash
./mac/fsmac test            # syntax + shellcheck + unit + container
./mac/fsmac test --unit     # no Docker, runs in seconds
```

No adapter and no car required.

```bash
./mac/fsmac test --e2e      # all of the above + real FORScan vs a simulated Ford PCM
```

`tests/test_e2e.sh` goes one step further than the container test. Real FORScan
connects on its own through the real `socat → PTY → wine COM1` chain to
`elm327_sim.py --vehicle`, which answers like a Ford PCM: header `7E0`, a fake VIN,
UDS `22 F190`.

- **Pass:** FORScan logs `Found PCM type`, and the simulator received `ATSH0007E0`
  and `22F190`.
- **Isolation:** it runs in a **copy** of the `forscan-wine` volume, without the
  pinned MAC and hostname, on its own network and ports. Your licence and settings
  are never touched.
- **Dialogs:** it presses Return over VNC (`tests/rfb_key.py`) to dismiss FORScan's
  "adapter performance" and "unable to identify the vehicle" dialogs.
- **Logs:** `KEEP_E2E_LOGS=1` keeps them. FORScan's log there contains your licence
  key, so delete the directory when you are done with it.

Allow a few minutes under emulation. With the image cached, a run here took about
12 seconds from container start to `Found PCM type`.

To point a normal `run` at the simulator, or at any other local TCP port, instead of
the bridge:

```bash
./tests/elm327_sim.py --tcp 7896 --vehicle &
FSMAC_OBD_PORT=7896 ./mac/fsmac run
```

In every test, `tests/elm327_sim.py` stands in for the hardware:
on a TCP port it replaces `obd-bridge.sh`, so the container's
`socat → PTY → wine COM1` path runs for real against something that answers like an
ELM327; on a PTY it replaces the adapter, so the bridge itself can be exercised.

`mac/fsmac` is written so that sourcing it defines functions and does nothing else,
which is what lets the unit tests call `verify_installer`, `bridge_up` and
`check_manifest` directly. Every case in there is a bug that shipped at some point:
the truncated-installer-that-still-looks-like-a-PE32, the state file that used to be
`source`d, the live-pid-that-owns-no-listener, `2.3.9` sorting above `2.3.71`.

The container tests also assert the noVNC origin lock in both directions: a foreign
`Origin` must get `403`, and the real one must still get `101`.

## Verified on this machine

- macOS 26.2, Apple Silicon (arm64), Docker Desktop 4.73.0
- `linux/amd64` emulation works; `i386` binfmt handler is registered in the Docker VM
- 32-bit i386 ELF binaries execute inside an emulated amd64 container
- `wine-6.0.3` (Ubuntu 22.04 `wine32:i386`) creates a win32 prefix and runs 32-bit PEs
- FORScan 2.3.71 installs and its GUI renders, window `"FORScan v2.3.71 release"`,
  Log / Configuration / Modules / Profiles UI, driven over VNC
- The full serial chain passes end to end against a real bbfly VINT-TT55502:
  container → TCP → host socat → USB serial → adapter returned `ELM327 v1.5`
  via `fsmac selftest`, at 38400 baud
- Wine enumerates the port: `HKLM\HARDWARE\DEVICEMAP\SERIALCOMM` lists
  `\Device\Serial0` as COM1, so it appears in FORScan's dropdown
- Opening a port at a non-standard 500000 baud on macOS succeeds (needed by some
  other adapters, though not this one)
- Cross-origin WebSocket to noVNC is rejected: a handshake with
  `Origin: http://evil.example.com` gets `403 Invalid Origin`, while
  `http://127.0.0.1:6081` still gets `101 Switching Protocols`
- `max-children=1` serialises bridge clients: with two clients connected, socat
  keeps exactly one child; the first gets `ELM327 v1.5`, the second is queued rather
  than interleaving bytes onto a live bus
- The whole chain still works with `--cap-drop=ALL` and no-new-privileges: wine
  starts, FORScan renders, and COM1 returns the adapter banner
- The Hardware ID is now stable: 14 unique IDs across the first 14 launches, then
  1 across 2 freshly created containers once the MAC and hostname were pinned
- Wine enumerates both host folders as real drives: `dir L:\` lists the staged key,
  `dir D:\` lists the Mac's Downloads folder
- `D:` is genuinely read-only. A direct write and a write through wine are both
  refused, and nothing appeared on the host
- The X11 to VNC clipboard path works: text set on the container's clipboard arrives at a
  connected RFB client as `ServerCutText`. The break is the browser's system-clipboard
  restriction, not the server
- FORScan's links are captured: `wine start <url>` reaches the `xdg-open` shim and
  the URL lands in `shared/logs/urls.log` on the Mac

- A live vehicle (Mondeo 2016 2.0 TDCi, 2026-12-06): FORScan found the PCM and
  27 modules. DTC read, live data (BCM battery PIDs), an As-Built read and write on
  the BCM, and a service procedure (BMS reset) all completed
- A forscan.org Trial Extended key, imported with `license install`, shows as active
  in FORScan
- `test --e2e`: FORScan 2.3.71 finds the simulated PCM over the full chain (7/7)
- FORScan 2.3.72 fails with "Initialization error 2"; 2.3.71 is pinned

## Files

| File | Purpose |
|---|---|
| `Dockerfile.mac` | amd64 image: wine32 + Xvnc + openbox + noVNC + socat |
| `mac/fsmac` | driver (replaces the Linux `Makefile`) |
| `mac/entrypoint.sh` | starts X/VNC, wires the serial bridge, runs FORScan |
| `mac/obd-bridge.sh` | host-side serial ↔ TCP bridge |
| `mac/obd-probe.py` | adapter identification by USB id + baud-rate finder (stdlib only) |
| `mac/url-handler.sh` | installed as `xdg-open`; records the URLs FORScan clicks |
| `mac/index.html` | the helper page served at `:6081/` (Hardware ID, status, links) |
| `shared/logs/FORScan.log` | FORScan's own log, redirected here out of the wine volume |
| `shared/license/` | drop the licence key here, appears as drive `L:` (gitignored) |
| `~/Downloads` | mounted read-only as drive `D:` (`FORSCAN_HOST_DIR` to change) |
| `mac/forscan-installers.manifest` | known-good installer checksums |
| `tests/elm327_sim.py` | ELM327 stand-in (TCP or PTY) so tests need no hardware |
| `tests/run.sh` | syntax + shellcheck + unit + container tests (`--e2e` adds the FORScan test) |
| `tests/test_e2e.sh` | real FORScan against the simulated Ford PCM, in a copy of the wine volume |
| `tests/rfb_key.py` | presses a key over VNC (stdlib RFB client) to dismiss dialogs in tests |
| `docs/car-sessions/` | notes from real car sessions: what was read, what was written |

The Linux path (`Makefile`, `Dockerfile`, `*.sh`) still works and is left alone, with
one exception: `fetch.sh` no longer passes `wget --no-check-certificate`, which
disabled TLS verification on a download whose entire purpose is to be executed.

---

## Honest limitations

**Read-only diagnostics (DTCs, live data, module inventory) is what this stack is
good for.** The chain is long: QEMU/Rosetta x86 emulation → wine 6.0.3 → socat → TCP
→ USB serial. Every hop adds latency and a failure mode.

**Be careful with module programming and As-Built writes.** A stall or dropped byte
mid-write can leave an ECU in a bad state, and this path has far more places to stall
than a native Windows setup. On a real car, small As-Built changes to the BCM and a
BMS reset did complete without errors, but that was one session, not a guarantee.
Back up the module's configuration first, and never write while the battery is weak.
For anything bigger, such as flashing a module, use a real Windows environment.

If you need to write to a module, use a VM instead. **Parallels Desktop** running
Windows 11 ARM executes FORScan under Windows' own x86 emulation and, critically,
has genuine USB passthrough, so the adapter appears as a real COM port with no socat
bridge in the path. That is the setup for anything that writes to the car.
