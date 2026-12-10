# Pori.Tui

Terminal interface for [Pori](../README.md), sharing the drive/mount services and the
operation pipeline from `Pori.Ui` via the `pori-core` module (path dependency — no code
duplication).

## Features

- Disk → partition list with live status (mounted / not mounted / empty), sizes, and mount paths
- Live updates from udisks2/systemd (a GLib thread feeds the terminal event loop)
- Per-item action menus, state-aware (read-only and mounted drives disable the right tools)
- Full operation flows as terminal forms:
  - Mount (with recommended per-filesystem options) / Edit mount setup
  - Start saved setup / Unmount (keeps setup) / Remove setup
  - Format (type-to-confirm when data is present), Resize, Delete partition
  - Create partition table, New partition, and a guided "Set up this disk" chain
- polkit: uses the desktop agent in a graphical session; spawns `pkttyagent` on a bare TTY/SSH

## Build & run

Requires Zig 0.17+ and GLib/GIO development libraries (no GTK needed).

```bash
zig build run
```

Keys: `j`/`k` or arrows to move, `enter` for actions, `r` to refresh, `q` to quit.
In forms: `up`/`down` move, `space`/`enter` change a field, `enter` on a button confirms,
`esc` cancels.
