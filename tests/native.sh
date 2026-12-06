#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
fixtures=${1:?Pass a folder containing motion documents first and a static document last}
flea_ui_src="${FLEA_PACKAGE_UI:-/usr/share/flea/ui}"
flea_bin="${FLEA_SYSTEM_BIN:-/usr/bin/flea}"

if [[ -x /usr/bin/node ]]; then
  node_bin=/usr/bin/node
elif [[ -x /usr/local/bin/node ]]; then
  node_bin=/usr/local/bin/node
else
  node_bin=$(command -v node)
fi

ui="$root/artifacts/native-test-ui"
mkdir -p "$root/artifacts"
rm -rf -- "$ui"
"$node_bin" "$root/scripts/overlay.mjs" "$flea_ui_src" "$ui" "$root"
"$node_bin" "$root/tests/native-driver.mjs" "$ui/Ipc.qml"
FLEA_UI="$ui" "$flea_bin" --gui "$fixtures" > "$root/artifacts/native-test.log" 2>&1 &
manager=$!
cleanup() {
  kill "$manager" 2>/dev/null || true
  wait "$manager" 2>/dev/null || true
}
trap cleanup EXIT

ipc() { qs ipc -p "$ui/boot/shell.qml" call "$@"; }
snapshot() {
  geometry=$(hyprctl -j clients | jq -r '[.[] | select(.class == "com.thisisgm.flea")] | last | select(. != null) | "\(.at[0]),\(.at[1]) \(.size[0])x\(.size[1])"')
  [[ -n "$geometry" ]] || { echo "No Flea window found for snapshot $1" >&2; exit 1; }
  grim -g "$geometry" "$root/artifacts/$1.png"
}

ready=0
for _ in {1..100}; do
  if ipc flea ready >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.1
done
[[ "$ready" == 1 ]]
[[ $(ipc flea total) == 3 ]]

for view in list grid columns; do
  ipc omaVerification view "$view" >/dev/null
  for index in 0 1 2; do
    found=0
    for _ in {1..100}; do
      thumbnail=$(ipc omaVerification omaThumbnailFile "$index" 2>/dev/null || true)
      if [[ -n "$thumbnail" && -f "$thumbnail" ]]; then found=1; break; fi
      sleep 0.1
    done
    [[ "$found" == 1 ]] || { ipc omaVerification omaThumbnailState "$index" || true; exit 1; }
    [[ $(ipc flea rowThumbReady "$index") == true ]]
  done
  printf '%s thumbnails decoded\n' "$view"
  [[ "$view" != grid ]] || snapshot grid-thumbnails
done

ipc omaVerification look 2 >/dev/null
static="{}"
for _ in {1..100}; do
  static=$(ipc omaVerification omaPreviewState 2>/dev/null || echo '{}')
  [[ $(jq -r '.status // empty' <<< "$static") != image ]] || break
  sleep 0.1
done
[[ $(jq -r '.status // empty' <<< "$static") == image ]]
# Verify motion controls are safe no-ops on static previews.
ipc omaVerification pause >/dev/null
ipc omaVerification seek 500 >/dev/null
sleep 0.1
static_after=$(ipc omaVerification omaPreviewState)
[[ $(jq -r '.status // empty' <<< "$static_after") == image ]]
[[ $(jq -r '.position // empty' <<< "$static_after") == 0 ]]
[[ $(jq -r '.frame // empty' <<< "$static_after") == 0 ]]
printf '%s\n' "$static_after" > "$root/artifacts/native-static.json"
snapshot static-quicklook
ipc omaVerification closeLook >/dev/null

ipc omaVerification look 1 >/dev/null
motion="{}"
for _ in {1..200}; do
  motion=$(ipc omaVerification omaPreviewState 2>/dev/null || echo '{}')
  [[ $(jq -r '.position // empty' <<< "$motion") =~ ^[1-9][0-9]*$ ]] && break
  sleep 0.1
done
[[ $(jq -r '.status // empty' <<< "$motion") == playing ]]
[[ $(jq -r '.duration // empty' <<< "$motion") == 2000 ]]
motion_frame=$(jq -r '.frame // empty' <<< "$motion")
[[ "$motion_frame" =~ ^[0-9]+$ ]]
printf '%s\n' "$motion" > "$root/artifacts/native-motion.json"

ipc omaVerification pause >/dev/null
sleep 0.1
paused=$(ipc omaVerification omaPreviewState)
[[ $(jq -r '.status // empty' <<< "$paused") == paused ]]

ipc omaVerification seek 1200 >/dev/null
sleep 0.2
seek=$(ipc omaVerification omaPreviewState)
seek_pos=$(jq -r '.position // empty' <<< "$seek")
seek_frame=$(jq -r '.frame // empty' <<< "$seek")
[[ "$seek_pos" =~ ^[0-9]+$ && "$seek_pos" -ge 1100 ]]
[[ "$seek_frame" =~ ^[1-9][0-9]*$ ]]
snapshot motion-quicklook
ipc omaVerification closeLook >/dev/null
[[ $(ipc flea previewOpen) == false ]]

ipc omaVerification pick 1 >/dev/null
column="{}"
for _ in {1..100}; do
  column=$(ipc omaVerification omaColumnState 2>/dev/null || echo '{}')
  [[ $(jq -r '.duration // empty' <<< "$column") == 2000 ]] && break
  sleep 0.1
done
[[ $(jq -r '.status // empty' <<< "$column") == paused ]]
printf '%s\n' "$column" > "$root/artifacts/native-column.json"
snapshot column-preview

[[ -f "$root/artifacts/native-test.log" ]]
if command -v rg >/dev/null 2>&1; then
  if rg -n 'WARN scene:|ERROR:' "$root/artifacts/native-test.log"; then exit 1; fi
else
  if grep -En 'WARN scene:|ERROR:' "$root/artifacts/native-test.log"; then exit 1; fi
fi
printf 'Static Quick Look, motion playback, pause, seek, close, and column preview passed.\n'
