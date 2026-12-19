# Native verification

Verified on 4 October 2026 on Michael's aarch64 Omarchy desktop, with Flea 0.3.7-2 and the installed Omadesign 0.6.3 renderer.

| Flow | Result |
| --- | --- |
| List, grid, and columns | All three real `.oma` fixtures produced decoded native thumbnails. |
| Static Quick Look | A 2000 × 2000 native logo rendered correctly, including a filename containing spaces and `#`. |
| Motion Quick Look | A two-second native document played with an advancing frame clock; pause and seeking to 1.2 seconds worked. |
| Column preview | The selected motion design loaded its rendered preview and stayed paused until play (the capture below predates PR #2's z-order and paused poster-frame priming fixes). |
| Closing Quick Look | The overlay closed and released its preview player. |
| Motion export | ffprobe confirmed the whole three-second timeline; ffmpeg decoded it completely and representative frame hashes changed. |
| Cache refresh | Editing source contents while preserving file length and timestamp changed the cache identity; unchanged input reused its output. |
| Project fonts | Converting a real design's installed fonts to archived `.omabrand/fonts` produced pixel-identical thumbnail output: RMSE 0. |
| Invalid input | Malformed JSON and an attempt to overwrite the source were refused with an error. |
| Source preservation | Source document SHA-256 hashes were unchanged after rendering. |
| Folder default | `inode/directory` resolves to Flea; `xdg-open` launched the installed adapter. |
| Show in folder | `org.freedesktop.FileManager1` is owned by Flea's service; ShowItems selected the requested `.oma` file. |
| Upgrade refresh | Removing the adapter stamp and calling ShowItems rebuilt the UI through the user launcher, then selected the requested design with a decoded thumbnail. |
| File dialog | A real desktop portal OpenFile request launched Flea's picker, listed the fixture folder, and returned the selected `.oma` URI successfully. |
| Open for editing | Flea launched the installed Omadesign app with the selected native document. |
| Desktop config | Hyprland reload and config error checks were clean. |

The native integration suite passed with no QML scene warnings or errors. Qt tried unavailable Vulkan hardware video decoding on this machine and used its working fallback; the native playback clock and decoded frames were verified.

The portal selection receipt was response code 0 with `Motion & logo.oma`. The requester was a small GLib test client, so it remained connected for the complete portal request.

![Flea grid view displaying native rendered thumbnails for Motion & logo.oma, Motion cloud.oma, and Static # card.oma](grid-thumbnails.png)

![Flea Quick Look overlay displaying the static 2000 x 2000 Omadesign logo from Static # card.oma with dimensions caption below](static-quicklook.png)

![Flea Quick Look overlay displaying the animated Motion cloud.oma artwork above the 0:01 / 0:02 playback scrubber](motion-quicklook.png)

![Flea column view with Motion cloud.oma selected and the right-hand inspector column showing the paused 0:00 / 0:02 transport bar and file metadata](column-preview.png)

> Note: `column-preview.png` was captured on 4 October 2026 before PR #2 added `z: 1` stacking on `omaColumn` and paused poster-frame priming in `PreviewOma.qml`, so it shows the fallback icon above the paused `0:00 / 0:02` transport bar. Recapture is pending a live run with a built Omadesign 0.6.3 `oma-preview` binary.

## Flea 0.4.3-1 compatibility check (7 December 2026)

Checked on an `x86_64` Omarchy host against the official `omarchy/flea 0.4.3-1` package (SHA-256 `399f83c8c96bceda57d3affead3e3aa43defbcdc48636b543b8fce8a588be027`):

- Official `omarchy/flea 0.4.3-1` ships the compiled Rust GPUI frontend (`flea-gui`) and removed the Quickshell/QML frontend (`FLEA_FRONTEND=qml flea --gui /tmp` exits with `flea: the QML frontend is no longer available; unset FLEA_FRONTEND to open the GPUI window`). The lingering `.qml` files under `/usr/share/flea/ui/` are not executed by `flea-gui`, and `FLEA_UI` is ignored.
- `./tests/offline.sh` (syntax, XML, Qt 6 `qmllint`, queue scheduler, overlay symlink/directory hardening, GPUI 0.4+ detection/fallback, script lifecycle, and mock D-Bus `portal.c` checks) passed.
- A fully isolated, non-GUI sandbox check against the extracted official `omarchy/flea 0.4.3-1` package verified clean exit-2 detection in `scripts/install.sh` and `scripts/refresh.sh` (zero side effects) and clean fallback execution in `scripts/flea` (`flea --version` -> `0.4.3`).
- Live `./tests/render.sh`, live `./tests/native.sh`, and recapturing `docs/column-preview.png` were not run on this host because `oma-preview` and `flea` were not installed locally.

## Headless local CI verification (19 December 2026)

- `./scripts/ci-local.sh --strict` (`FLEET_CI_STRICT=1`) runs headlessly on `x86_64` Linux without requiring Flea or a Rust Cargo build, verifying:
  - Repo symlink hygiene across tracked source trees (`scripts/`, `tests/`, `ui/`, `renderer/`, `packaging/`, `docs/`) and the git index.
  - Shell (`bash -n`) and JavaScript (`node --check`) syntax checks.
  - `rustfmt --edition 2024 --check` formatting verification on `renderer/oma-preview.rs` and `renderer/oma_preview/cache.rs`.
  - The full `./tests/offline.sh` suite (all 8 sections, including isolated `scripts/ci-local.sh` and `scripts/build.sh` fail-closed preflight regression checks).
  - Fail-closed `gitleaks` override checks and secret scanning over `HEAD`, staged diffs, and `O_NOFOLLOW`-staged working-tree files.
- Verified canonical `https://github.com/HurleyUS/omadesign.git` tag `v0.6.3` resolves to exact pinned commit `5f3958b3b088ec8168ec6b5e77aa97d7e19be7ef`.
- Live `./tests/render.sh`, live `./tests/native.sh`, and recapturing `docs/column-preview.png` remain pending a host with built Omadesign 0.6.3 `oma-preview` and QML-era Flea 0.3.x.

## Desktop replacement

Flea replaced Nautilus's folder association, Gudfiles's FileManager1 registration, and Synchro's chooser registration. Nautilus, Thunar, Thunar's required xfdesktop package, and Synchro were removed. Gudfiles and remaining local Synchro launchers, registrations, and the index service were retired.

Existing shortcuts now launch Flea: Super+Shift+F, Super+Alt+Shift+F, Alt+grave, Super+grave, and Hyper+B for Brain. The user-owned toggle script is included at `scripts/flea-toggle`.

The local rollback copies are under `artifacts/desktop-backup` in Michael's checkout. They are excluded from Git, along with source artwork, native build output, render caches, and test-generated files. Existing source repositories and document files were retained.
