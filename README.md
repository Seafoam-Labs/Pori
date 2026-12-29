# Pori
<p align="center">
  <img src="https://github.com/Seafoam-Labs/Pori/raw/master/Pori.Ui/assets/pori.png" alt="Pori Logo" width="128">
</p>

Pori (short for Porifera) is a Systemd Mount Manager designed to make mounting drives on Linux simple, reliable, and consistent with system standards.

## Features

* **Systemd Integration**: Create and manage `.mount` units in `/etc/systemd/system/` instead of legacy `/etc/fstab`.
* **Smart Defaults**: Automatically handles proper mount options for various file systems.
* **Native GTK4 interface** written in Zig.
* **Terminal interface** (`Pori.Tui`) with the same mount/format/partition tools, for headless machines and SSH sessions.

## Future Features
* Mounting network devices
* `.automount` (mount on first access) support

## Installation

### Devario

A split-package `PKGBUILD` (`pori` GUI + `pori-tui` terminal interface) is provided in `packaging/Devario/`. The GUI dynamically links the packaged `libpearl-1` core. Build and install it using:

```bash
cd packaging/Devario
shelly build
```

Pori is also available in the CachyOS repos and AUR.

### Build from Source

**Requirements:**
* Zig 0.17+
* GTK4 (for the graphical interface)
* libpearl (for the graphical interface; sibling checkout at `../libpearl`, dynamically linked via the installed `libpearl-1` core)
* GLib/GIO (for the terminal interface; no GTK needed)

**Graphical interface:**

```bash
cd Pori.Ui
zig build -Doptimize=ReleaseSafe
```

The binary will be available at `Pori.Ui/zig-out/bin/pori` (run with `zig build run` during development).

**Terminal interface:**

```bash
cd Pori.Tui
zig build -Doptimize=ReleaseSafe
```

The binary will be available at `Pori.Tui/zig-out/bin/pori-tui` (run with `zig build run` during development). It shares the drive/mount services with `Pori.Ui` through a path dependency, so build it from within the repository.

Keys: `j`/`k` or arrows to move, `enter` for actions, `r` to refresh, `q` to quit. On a bare TTY/SSH session it registers `pkttyagent` for polkit authentication; in a desktop terminal the usual graphical polkit prompt is used.

## License

Pori is released under the [GPL-3.0 License](LICENSE).
