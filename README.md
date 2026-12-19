# Flea Omadesign

See the artwork before opening the studio. Native `.oma` thumbnails in list, grid, columns, and file dialogs. Space opens a full static preview or plays the document's motion timeline, with pause and seek controls.

The renderer uses Omadesign 0.6.3's compositor and project loader. Raster layers, vectors, effects, installed fonts, and archived `.omabrand/fonts` stay faithful to the native document. Originals stay editable and untouched.

![Flea Quick Look overlay displaying the animated Motion cloud.oma artwork above a paused 0:01 / 0:02 transport scrubber](docs/motion-quicklook.png)

## Install

> **Flea 0.4+ compatibility note:** This QML overlay adapter (`FLEA_UI`) currently supports QML-era **Flea 0.3.x** (live-verified on **0.3.7-2**). Official Omarchy now ships **Flea 0.4.3-1** (`omarchy/flea`, replacing `flea-bin`), which removed the Quickshell/QML frontend (`FLEA_UI`) in favor of a compiled Rust GPUI frontend (`flea-gui`). On Flea 0.4+, `scripts/install.sh` and `scripts/refresh.sh` detect `flea-gui` and exit with code 2 cleanly (preserving safe fallback on upgrade). Migration to Flea 0.4.x's GPUI plugin/thumbnailer surface is tracked as the next milestone.

```sh
git clone https://github.com/michaelmonetized/flea-omadesign.git
cd flea-omadesign
./scripts/install.sh
```

Requirements:

- **Core install & runtime**: QML-era Flea **0.3.x** (`/usr/bin/flea`, Quickshell/QML frontend — Flea 0.3.x supplies Quickshell and its desktop integrations; GPUI Flea 0.4+ is not yet supported), Rust toolchain (`cargo`) + Omadesign native build dependencies, `git`, `sudo`, Node.js (for the Flea UI adapter), `ffmpeg` with `libx264` (required by the installer and motion previews), `util-linux` (`prlimit`, `flock`), `coreutils` (`env`), and `shared-mime-info` (`update-mime-database`).
- **Optional Hyprland toggle (`scripts/flea-toggle`)**: `hyprctl`, `jq`, and `flock`.
- **Optional test & local CI suites**: `tests/offline.sh` uses `bash`, `node`, `jq`, `flock`, `git`, `python3`, and optionally `gitleaks`, `rustfmt`, `xmllint`, Qt 6 `qmllint`, `cc`/`gio-2.0`, `dbus-run-session`, and Python `gi`. `scripts/ci-local.sh` additionally requires `gitleaks` (fail-closed). `tests/render.sh` additionally needs `jq`, `ffprobe`, and ImageMagick (`identify`). `tests/native.sh` needs a live QML-era Flea/Hyprland desktop with `qs`, `hyprctl`, `jq`, and `grim`.

`scripts/install.sh` verifies Flea UI compatibility before starting the first Rust release build, builds the headless renderer via `scripts/build.sh` from canonical `HurleyUS/omadesign` pinned at v0.6.3 (`5f3958b3b088ec8168ec6b5e77aa97d7e19be7ef`) with locked dependencies (defaulting `CARGO_BUILD_JOBS=2`, overridable via environment, for low-RAM hosts), installs `/usr/local/bin/oma-preview`, registers the MIME type and thumbnail provider, and installs the adapter in your user data directory. If you already maintain a custom `~/.local/bin/flea`, the installer preserves it untouched and points `FLEA_BIN` in `environment.d` at the plugin's launcher instead. Ensure `~/.local/bin` precedes `/usr/bin` in `PATH` when using the managed launcher, and restart any open Flea windows after installation.

All source downloads, compiler files, and temporary build files stay inside this checkout (`.build/` and `artifacts/`).

## Use

- Browse `.oma` files in list, grid, columns, or file dialogs to see thumbnails.
- Select a file in columns to see its static preview or paused motion preview. Play starts the animation.
- Press Space for Quick Look. Static previews appear immediately after rendering; motion previews start automatically and follow the document's loop setting (unless your desktop's reduced-motion accessibility preference is enabled, in which case Quick Look opens paused and does not loop infinitely).
- Use the transport bar to pause or seek. Space or Escape closes Quick Look.
- Open the file normally to edit it in Omadesign.
- Optional Hyprland shortcut toggle: bind `scripts/flea-toggle` to open, focus, or close Flea.

The thumbnail uses one-third of the motion timeline as its poster. Static previews retain transparency; motion previews show transparent areas over a balanced mid-tone neutral checkerboard. Previews are silent. First-time renders show `"Rendering design…"` and are cached for subsequent views.

## Flea integration

Live-verified with QML-era Flea **0.3.7-2** on native **aarch64 Omarchy**. Flea 0.3.x exposed a `FLEA_UI` override rather than a general Quick Look plugin API, so this extension builds a user-owned copy of the installed UI and applies a small adapter while packaged Flea files remain untouched under package management.

Official `omarchy/flea` **0.4.3-1** replaced the Quickshell/QML frontend (`FLEA_UI`) with a compiled Rust GPUI frontend (`flea-gui`) and introduced a sandboxed `flea plugin` previewer API (`bwrap` + `prlimit`, static PNG/text output). Both `scripts/install.sh` and `scripts/refresh.sh` detect `flea-gui` ahead of UI patching and exit with code 2 cleanly.

The launcher refreshes the QML copy automatically after Flea 0.3.x or adapter upgrades. If an upstream Flea upgrade removes the QML frontend (GPUI 0.4+) or changes an expected UI anchor, `refresh.sh` exits with code 2, reports the mismatch (and sends a one-time desktop notification if `notify-send` is available), clears `FLEA_UI`, and opens Flea's packaged UI cleanly until the adapter is updated. D-Bus and next-login launches use the same launcher and UI via `~/.config/environment.d/90-flea-omadesign.conf`.

Flea's normal thumbnail jail cannot read project font folders. Its `.oma` rows therefore use the extension's viewport-scoped, concurrency-limited renderer (`2` thumbnail jobs, `1` preview job). A standard freedesktop `.thumbnailer` is also installed for other file managers.

Rendered files live in a private `0700` `~/.cache/flea-omadesign` directory. Cache identities include the renderer and Omadesign versions, canonical source contents, output size, and validated font dependencies, so saving artwork or replacing a font refreshes the preview. Duplicate render jobs serialize per mode, and motion streams raw RGB24 frames one at a time into `ffmpeg`.

Limits:

- Thumbnails up to 256 px, Quick Look/column previews up to 1280 px, canvas sides up to 32768 px, source `.oma` documents up to 128 MiB, motion timelines up to 10 minutes at 1–30 fps, and a 512 MiB LRU render cache.
- Inside Flea, renders run under `prlimit` (`4 GiB` virtual address space, `30s` thumbnail / `180s` preview CPU limit, `64 MiB` thumbnail / `520 MiB` preview file-size limit) with bounded `rayon`/`ffmpeg` threads.
- Archived `.omabrand/fonts` follow Omadesign v0.6.3 limits (non-symlinked `.ttf`/`.otf`, max depth 8, up to 256 fonts, 16 MiB per font, 64 MiB total, rejected inside world-writable directories). Installed system fonts referenced by `.oma` files must live inside standard system/user font directories (up to 64 MiB per unique font, 256 MiB total).
- Larger, malformed, or unreadable inputs report a plain error without modifying the source document. Output dimensions preserve source proportions; motion duration stays within one frame.

## Verification

[Native verification and screenshots](docs/verification.md) cover real list/grid/column thumbnails, static Quick Look, motion playback, pause, seek, close, archived project fonts, content-based cache refresh, native editor opening, folder defaults, and portal file dialogs.

```sh
./scripts/ci-local.sh --strict
./tests/offline.sh
./tests/render.sh /path/to/static.oma /path/to/motion.oma
./tests/native.sh /path/to/three-fixtures
```

`scripts/ci-local.sh` runs the headless, fail-closed local CI suite without requiring Flea or a Rust build: repo symlink hygiene, shell/JS syntax checks, `rustfmt --edition 2024 --check` on `renderer/`, `./tests/offline.sh`, and fail-closed `gitleaks` secret scanning (`HEAD`, staged changes, and `O_NOFOLLOW`-staged working-tree files). Passing `--strict` (or `FLEET_CI_STRICT=1`) fails if optional CI dependencies (`rustfmt`, `xmllint`, Qt 6 `qmllint`, `cc`/`gio-2.0`, `dbus-run-session` + Python `gi`) are unavailable.

`tests/offline.sh` runs self-contained syntax, XML, Qt 6 `qmllint`, queue scheduler, overlay (including symlink-escape and directory-row guards), GPUI Flea 0.4+ detection/fallback, script lifecycle, mock D-Bus portal, and `ci-local.sh`/`build.sh` preflight regression checks without requiring Flea or a Rust build. Additional helpers live at `tests/project-fonts.mjs` (archives installed text-layer fonts into `.omabrand/fonts`) and `tests/portal.c` (GLib desktop portal `OpenFile` verification client). The native fixture folder contains three documents sorted as two motion files followed by one static file (the second motion fixture has a two-second timeline). The installed adapter adds no custom IPC methods; the verification driver exists only in the generated test UI.

## Troubleshooting

- **Previews do not appear after install**: Restart all running Flea windows (or log out and back in if installed over SSH/headless session so `~/.config/environment.d/90-flea-omadesign.conf` loads). Verify `xdg-mime query filetype /path/to/file.oma` prints `application/x-omadesign`.
- **Flea opened without `.oma` previews after a Flea update**: Run `~/.local/share/flea-omadesign/plugin/scripts/refresh.sh --force` to inspect the exact UI mismatch, GPUI 0.4+ upgrade notice, or missing tool error.
- **Motion previews fail**: Confirm `ffmpeg -encoders | grep libx264` is available and check `oma-preview preview --input /path/to/file.oma` in a terminal for the JSON error message.
- **Stale or corrupt cache**: Clear `~/.cache/flea-omadesign` safely; thumbnails and previews regenerate on demand.

## Remove

```sh
./scripts/uninstall.sh            # removes adapter, system binary/MIME rules, and render cache
./scripts/uninstall.sh --keep-cache
```

This prompts for `sudo` only when `/usr/local/bin/oma-preview` or `/usr/share/mime/packages/flea-omadesign.xml` is present, removes the Omadesign extension and flat cached renders (unless `--keep-cache` is passed), preserves any unmanaged user-local `~/.local/bin/flea`, and leaves Flea as the default file manager. Restart any open Flea windows afterward.
