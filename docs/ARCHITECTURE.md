# Architecture

## Components

```text
Decky plugin (optional)
  -> steamos-cec-toolkitctl
  -> systemd --user / Varlink / CEC test commands

SteamOS Game Mode
  -> PipeWire / WirePlumber HDMI ALSA card
  -> org.pipewire.ExternalVolume Varlink socket
  -> steamos-cec-external-volume
  -> steamos-cec-volume
  -> sudo /var/lib/steamos-cec-toolkit/steamos-cec-volume-raw
  -> cec-ctl --raw-msg -f 0 -t 5
  -> AVR / soundbar
```

The Decky plugin is a control panel for an already installed toolkit. It does
not install sudoers rules or root-owned helpers.

## ExternalVolume

WirePlumber attaches an ExternalVolume socket to the HDMI ALSA card when:

```text
monitor.alsa.enable-external-volume-control = true
api.alsa.external-volume-control = "unix:/run/user/1000/cec-audio-control/org.pipewire.ExternalVolume"
steamos.supports-hdmi-cec = true
```

SteamOS Game Mode uses this to decide whether the volume UI should be a slider
or relative `+` / `-` buttons.

The shim returns relative-only capabilities:

```text
readVolume=false
writeVolumeAbsolute=false
writeVolumeRelative=true
writeMuteToggle=true
```

This avoids pretending that the AVR volume can be read or set absolutely.

## CEC Volume Spoofing

HDMI-CEC user control opcodes:

```text
0x44 User Control Pressed
0x45 User Control Released
0x41 Volume Up
0x42 Volume Down
0x43 Mute
```

Some receivers ignore:

```text
Playback Device 1 -> Audio System
```

but accept:

```text
TV -> Audio System
```

The raw helper therefore sends:

```bash
cec-ctl --raw-msg -f "$CEC_VOLUME_INITIATOR" -t "$CEC_AUDIO_LOGICAL_ADDRESS"
```

Defaults:

```text
CEC_VOLUME_INITIATOR=0
CEC_AUDIO_LOGICAL_ADDRESS=5
```

## Steam Button TV Wake and Input Switching

SteamOS `cecd` already knows how to wake the HDMI-CEC display chain and activate
this HDMI source. The toolkit does not reimplement CEC source activation; it
calls:

```text
com.steampowered.CecDaemon1.Daemon1.Wake
```

The Steam-button helper only decides when to call it:

- on controller connect/resume
- after a confirmed short Steam-button press

On typical TV/AVR CEC setups, this wakes or powers on the TV/AVR and switches
the active input to the SteamOS machine.

The confirmation window prevents accidental activation from long presses and
startup noise.

## Standby Loop Prevention

The optional before-sleep service writes:

```text
/run/steamos-cec-local-suspend
```

The optional TV standby monitor ignores TV standby events that occur right after
this marker is written. This avoids treating a locally initiated sleep as a new
external TV standby event.

The before-sleep service defaults to sending HDMI-CEC Standby. If
`CEC_SLEEP_TV_ACTION=inactive-source` is configured, it sends Inactive Source
to the TV instead. That mode is intended for TVs that treat CEC Standby as a
hard shutdown and cold-boot on the next wake.

## Non-SteamOS Systems

Platform detection lives in `lib/platform.sh` and checks `ID=steamos` only
(never `ID_LIKE`, because SteamOS sets `ID_LIKE=arch`). Unknown distributions
take the generic path. Helpers prefer runtime capability detection (`cecd` bus
name / `cecd.service`) over distro checks.

- **ExternalVolume**: Generic systems install
  `steamos-cec-external-volume.socket` and `steamos-cec-external-volume.service`
  using systemd socket activation (fd 3) at
  `%t/steamos-cec-toolkit/org.pipewire.ExternalVolume`, leaving SteamOS's
  `cec-audio-control.{socket,service}` untouched.
- **Adapter configuration**: Generic systems install
  `bin/steamos-cec-adapter-config`, `steamos-cec-adapter-config.service`, and
  `99-steamos-cec-adapter-config.rules`. It reads the configured device and
  `CEC_OSD_NAME` (default `Linux`, max 14 characters), skips work if `cecd` is
  running, configures kernel-managed adapters once and exits, and runs
  `cec-ctl --phys-addr-from-edid-poll` only when the adapter advertises
  `Physical Address` in its `Capabilities:` block. Those are adapters without a
  GPU connector (mainly USB), so the EDID source must be named explicitly with
  `CEC_EDID_CONNECTOR`; a missing, disconnected, or ambiguous connector is
  reported and never replaced by another output.
- **Raw monitoring fallback**: `lib/steamos_cec_monitor.py` provides backend
  selection and a shared stateful parser for
  `cec-ctl --monitor-all --show-raw --wall-clock` via
  `steamos-cec-debug-monitor continuous`. If `cecd` is present or activatable
  and `dbus_next` is available, monitors stay strictly on D-Bus (exiting on
  failure so systemd restarts them) rather than falling back to raw mode. The
  monitor runs as root through the existing sudoers rule and stops when its
  caller closes stdin.
- **Transmitting without `cecd`**: `cec-ctl --raw-msg` needs root; for a normal
  user it sends nothing and still exits 0. Without `cecd`, the user-level
  helpers send regular messages from the adapter's own logical address and check
  the reported transmit status instead of the exit code.
- **User paths**: Helpers resolve the configured user's home via `getent` /
  `pwd` and runtime dir via the user's UID rather than assuming `/home/$USER`
  or UID `1000`.
