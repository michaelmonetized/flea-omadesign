#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
static=${1:?Pass a static .oma file}
motion=${2:?Pass a motion .oma file}
bin=${OMA_PREVIEW_BIN:-/usr/local/bin/oma-preview}

if [[ -x /usr/bin/node ]]; then
  node_bin=/usr/bin/node
elif [[ -x /usr/local/bin/node ]]; then
  node_bin=/usr/local/bin/node
else
  node_bin=$(command -v node)
fi

work="$root/artifacts/render-tests"
rm -rf -- "$work"
mkdir -p "$work"
export XDG_CACHE_HOME="$work/cache"

source_hash=$(sha256sum "$static" "$motion")

cp "$static" "$work/Card # one.OMA"
chmod u+w "$work/Card # one.OMA"

# Direct freedesktop thumbnail mode happy path.
"$bin" thumbnail --input "$work/Card # one.OMA" --output "$work/direct-thumb.png" --size 256
[[ -f "$work/direct-thumb.png" ]]
[[ $(identify -format '%w' "$work/direct-thumb.png") -le 256 ]]
[[ $(identify -format '%h' "$work/direct-thumb.png") -le 256 ]]

# Cached thumbnail mode + cache permissions + cache hit reuse.
thumb_json=$("$bin" thumbnail-cached --input "$work/Card # one.OMA" --size 256)
thumbnail=$(jq -r '.file' <<< "$thumb_json")
[[ -f "$thumbnail" ]]
[[ $(stat -c '%a' "$work/cache/flea-omadesign") == 700 ]]
[[ $(identify -format '%w' "$thumbnail") -le 256 ]]
[[ $(identify -format '%h' "$thumbnail") -le 256 ]]
[[ $("$bin" thumbnail-cached --input "$work/Card # one.OMA" --size 256 | jq -r '.file') == "$thumbnail" ]]

# Same-size, same-timestamp content change must invalidate cache.
touch -r "$work/Card # one.OMA" "$work/timestamp"
"$node_bin" - "$work/Card # one.OMA" <<'JS'
const fs = require('node:fs');
const file = process.argv[2];
const text = fs.readFileSync(file, 'utf8');
const doc = JSON.parse(text);
const name = doc && doc.doc && typeof doc.doc.name === 'string' ? doc.doc.name : '';
let updated = null;
if (name.length > 0 && /^[\x20-\x7e]+$/.test(name)) {
  const escapedName = name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const pattern = new RegExp(`("name"\\s*:\\s*)"(${escapedName})"`);
  const match = pattern.exec(text);
  if (match) {
    const flipped = (name[0] === 'X' ? 'Y' : 'X') + name.slice(1);
    const valStart = match.index + match[1].length + 1;
    updated = text.slice(0, valStart) + flipped + text.slice(valStart + name.length);
  }
}
if (!updated || updated === text || Buffer.byteLength(updated) !== Buffer.byteLength(text)) {
  const match = /("name"\s*:\s*)"([^"\\]+)"/.exec(text);
  if (match && match[2].length > 0 && /^[\x20-\x7e]+$/.test(match[2])) {
    const oldVal = match[2];
    const newVal = (oldVal[0] === 'X' ? 'Y' : 'X') + oldVal.slice(1);
    const valStart = match.index + match[1].length + 1;
    updated = text.slice(0, valStart) + newVal + text.slice(valStart + oldVal.length);
  } else {
    throw new Error('Could not construct an exact same-byte-length JSON mutation.');
  }
}
const parsed = JSON.parse(updated);
if (name.length > 0 && parsed?.doc?.name === name) {
  throw new Error('Mutation did not change doc.doc.name.');
}
if (updated === text || Buffer.byteLength(updated) !== Buffer.byteLength(text)) {
  throw new Error('Mutation did not preserve exact byte length.');
}
fs.writeFileSync(file, updated);
JS
touch -r "$work/timestamp" "$work/Card # one.OMA"
changed=$("$bin" thumbnail-cached --input "$work/Card # one.OMA" --size 256 | jq -r '.file')
[[ "$changed" != "$thumbnail" ]]
printf 'Cache reuse and same-size, same-time content invalidation passed.\n'

# Malformed input & out-of-range size rejection.
printf '{broken' > "$work/Malformed.oma"
if "$bin" preview --input "$work/Malformed.oma" > "$work/malformed.json" 2> "$work/malformed.log"; then exit 1; fi
jq -e '.error' "$work/malformed.json" >/dev/null
if "$bin" thumbnail-cached --input "$work/Card # one.OMA" --size 8 > "$work/small.json" 2>/dev/null; then exit 1; fi
jq -e '.error' "$work/small.json" >/dev/null
if "$bin" thumbnail-cached --input "$work/Card # one.OMA" --size 4096 > "$work/big.json" 2>/dev/null; then exit 1; fi
jq -e '.error' "$work/big.json" >/dev/null

# Source preservation: same path, hard link, and symlink overwrite attempts must all fail.
card_hash=$(sha256sum "$work/Card # one.OMA")
if "$bin" thumbnail --input "$work/Card # one.OMA" --output "$work/Card # one.OMA" --size 256 >/dev/null 2>&1; then exit 1; fi
ln -f "$work/Card # one.OMA" "$work/Card-hardlink.oma"
if "$bin" thumbnail --input "$work/Card # one.OMA" --output "$work/Card-hardlink.oma" --size 256 >/dev/null 2>&1; then exit 1; fi
ln -sf "$work/Card # one.OMA" "$work/Card-symlink.oma"
if "$bin" thumbnail --input "$work/Card # one.OMA" --output "$work/Card-symlink.oma" --size 256 >/dev/null 2>&1; then exit 1; fi
[[ $(sha256sum "$work/Card # one.OMA") == "$card_hash" ]]

# Motion preview manifest, full-duration decode, and changing frames.
motion_json=$("$bin" preview --input "$motion" --size 640)
movie=$(jq -r '.file' <<< "$motion_json")
[[ $(jq -r '.kind' <<< "$motion_json") == motion ]]
manifest_fps=$(jq -r '.fps' <<< "$motion_json")
awk -v fps="$manifest_fps" 'BEGIN { exit !(fps >= 1.0 && fps <= 30.0) }'
awk -v w="$(jq -r '.width' <<< "$motion_json")" -v h="$(jq -r '.height' <<< "$motion_json")" 'BEGIN { exit !(w > 0 && h > 0) }'
duration=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$movie")
[[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]]
expected=$(jq -r '.doc.motion.duration' "$motion")
awk -v actual="$duration" -v expected="$expected" -v fps="$manifest_fps" 'BEGIN {
  tol = (1.0 / fps) + 0.01;
  if (tol < 0.04) tol = 0.04;
  delta = actual - expected;
  if (delta < 0) delta = -delta;
  exit (delta > tol);
}'
ffmpeg -v error -i "$movie" -f null -
ffmpeg -v error -i "$movie" -vf fps=3 -f framemd5 -y "$work/motion-frames.md5"
[[ $(awk -F, '!/^#/ {print $NF}' "$work/motion-frames.md5" | sort -u | wc -l) -gt 1 ]]

# Mutated motion boundary checks (duration > 600 rejected; fps 0 and 120 clamped to 1 and 30 on fast 0.2s copies).
"$node_bin" - "$motion" "$work" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const [src, outDir] = process.argv.slice(2);
const base = JSON.parse(fs.readFileSync(src, 'utf8'));

const tooLong = structuredClone(base);
tooLong.doc.motion.duration = 601.0;
fs.writeFileSync(path.join(outDir, 'too-long.oma'), JSON.stringify(tooLong));

const lowFps = structuredClone(base);
lowFps.doc.motion.duration = 0.2;
lowFps.doc.motion.fps = 0;
fs.writeFileSync(path.join(outDir, 'fps-zero.oma'), JSON.stringify(lowFps));

const highFps = structuredClone(base);
highFps.doc.motion.duration = 0.2;
highFps.doc.motion.fps = 120;
fs.writeFileSync(path.join(outDir, 'fps-high.oma'), JSON.stringify(highFps));
JS

if "$bin" preview --input "$work/too-long.oma" --size 128 > "$work/too-long.json" 2>/dev/null; then exit 1; fi
jq -e '.error' "$work/too-long.json" >/dev/null
"$bin" preview --input "$work/fps-zero.oma" --size 128 | jq -e '.fps == 1' >/dev/null
"$bin" preview --input "$work/fps-high.oma" --size 128 | jq -e '.fps == 30' >/dev/null

# Archived .omabrand/fonts invalidation test using an omatype: document and real .ttf/.otf files.
font_case="$work/archived-fonts"
mkdir -p "$font_case"
extra_font=$(find /usr/share/fonts -type f \( -iname '*.ttf' -o -iname '*.otf' \) -size -15M -print -quit 2>/dev/null || true)
if "$node_bin" "$root/tests/project-fonts.mjs" "$static" "$font_case/design.oma" >/dev/null 2>&1; then
  archived_t1=$("$bin" thumbnail-cached --input "$font_case/design.oma" --size 256 | jq -r '.file')
  if [[ -n "$extra_font" ]]; then
    extra_ext="${extra_font##*.}"
    cp "$extra_font" "$font_case/.omabrand/fonts/extra-invalidation-test.${extra_ext}"
    archived_t2=$("$bin" thumbnail-cached --input "$font_case/design.oma" --size 256 | jq -r '.file')
    [[ "$archived_t1" != "$archived_t2" ]]
  else
    echo 'SKIP: no system .ttf/.otf font under /usr/share/fonts for extra archived font invalidation check.' >&2
  fi
elif [[ -n "$extra_font" ]]; then
  extra_ext="${extra_font##*.}"
  mkdir -p "$font_case/.omabrand/fonts"
  cp "$extra_font" "$font_case/.omabrand/fonts/base.${extra_ext}"
  "$node_bin" - "$static" "$font_case/design.oma" <<'JS'
const fs = require('node:fs');
const [src, dst] = process.argv.slice(2);
const doc = JSON.parse(fs.readFileSync(src, 'utf8'));
doc.doc.name = `${doc.doc.name || 'Design'} omatype:00000000000000000000000000000000`;
fs.writeFileSync(dst, JSON.stringify(doc));
JS
  archived_t1=$("$bin" thumbnail-cached --input "$font_case/design.oma" --size 256 | jq -r '.file')
  cp "$extra_font" "$font_case/.omabrand/fonts/extra.${extra_ext}"
  archived_t2=$("$bin" thumbnail-cached --input "$font_case/design.oma" --size 256 | jq -r '.file')
  [[ "$archived_t1" != "$archived_t2" ]]
else
  echo 'SKIP: fixture has no installed font layer and /usr/share/fonts has no .ttf/.otf font.' >&2
fi

[[ $(sha256sum "$static" "$motion") == "$source_hash" ]]
printf 'Malformed input, source preservation, full-duration motion, bounds, and changing decoded frames passed.\n'
