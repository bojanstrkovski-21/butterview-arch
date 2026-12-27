# butterview

## Overview

Fast folder image viewer: one image, a thumbnail strip, a status line.
Upstream is Drew (justaguylinux), GPL-3.0-or-later. Do not relicense.

The workspace root is `/home/bojanstrko/Projects/butterview`. It is a git
repository on `main`. The remote is
`git@github.com:bojanstrkovski-21/butterview-arch.git`. The user commits
and pushes. Do not commit, push, or contact the remote unless asked.

## Layout

- `butterview-arch/` is our working tree. No `.git`. This is the code to edit.
  It is synced to upstream v0.6.3, `96609d0a6855f9b257a0763ef9f2cc85e8d7ce76`
  (2026-12-21), without upstream's `.forgejo/`, `.mise.toml`, and `push-dev.sh`.
  Our one source change is the launch behavior in `src/main.zig`: with no
  real path, the folder view opens on `$HOME`.
- `upstream/` is a read-only clone of
  `https://justaguy.dev/drew/butterview.git`, branch `main`, for an
  occasional sync. Same role as `dwm-titus/` in dwm-quickshell. Do not
  edit it. Do not commit there. A root sync script is not written yet.
- `CLAUDE.md`, `memory/`, and `install-scripts/` stay at the workspace root.
  `install-scripts/deps.sh` installs the Arch packages, including `extra/zig`.

## Stack

- **Language**: Zig 0.17.1 or newer (Arch `extra/zig`). Root module is `butterview-arch/src/main.zig`.
- **Libraries**: SDL3, SDL3_image, SDL3_ttf, libjpeg-turbo (`turbojpeg`), libdbus. No GTK, no Qt.
- **Other sources**: `butterview-arch/src/exif.zig`, `gif.zig`, `portal.zig`, `theme.zig`, `c.h`.
- **Packaging**: root `PKGBUILD` (local Arch package, output in `build/`). Also `butterview-arch/flake.nix`, `butterview-arch/package.nix`, `butterview-arch/data/`.

## Conventions

- Project instructions stay in this file. The session log is `memory/PROJECT.md`.
- The cross-project fact is `~/.agents/memory/project-butterview.md`. Grok's note is `~/.grok/memory-v2/workspaces/butterview-388e1c07/topics/butterview.md`.
- Confirm-first, git, and push rules live in `~/.agents`. They are not repeated here.

## Constraints

- License stays GPL-3.0-or-later. See `butterview-arch/LICENSE`.
- Rotate and crop must not overwrite the original. Saves write a new file beside it.
- Do not commit or push unless the user asks. The user pushes from their own terminal.
- Never write credentials into this workspace.

## Frozen Files

`upstream/` is a reference clone. Do not edit it.

## How to Run

```bash
cd ~/Projects/butterview
bash install-scripts/deps.sh
bash install-scripts/zig_build.sh
butterview-arch/zig-out/bin/butterview --shot /tmp/out.png --size 1280x800 path
```

Arch packages for a build and a working window: `zig`, `pkgconf`, `sdl3`, `sdl3_image`, `sdl3_ttf`, `libjpeg-turbo`, `dbus`, `fontconfig`. The compiler is `zig` 0.17.1 or newer from `extra`.

Local package, from the repo root:

```bash
makepkg -s
```

The recipe creates `build/` and keeps the package there. Runtime dependencies are `sdl3`, `sdl3_image`, `sdl3_ttf`, `libjpeg-turbo`, `dbus`, and `fontconfig`. Zig is not one of them. A launch with no file opens the folder view. A file argument opens that image.

## Current state

The latest session is the top entry of `memory/PROJECT.md`.

## Session Workflow

Follow `~/.agents/commands/start-session.md` and `end-session.md`.

- **"start session"**: read `memory/PROJECT.md`, summarize, confirm the goal. Upstream sync is manual until a script exists.
- **"end session"** or **"end-session"**: write the session entry, update this file if a rule changed, and sync `~/.agents/memory/` without asking. Report what was written. Do not commit or push.
