#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
if [[ -x /usr/bin/node ]]; then
  node_bin=/usr/bin/node
elif [[ -x /usr/local/bin/node ]]; then
  node_bin=/usr/local/bin/node
else
  node_bin=$(command -v node)
fi

tmp=$(mktemp -d)
bg_pids=()
cleanup_done=0
cleanup() {
  local rc=$?
  if (( cleanup_done == 1 )); then
    return "$rc"
  fi
  cleanup_done=1
  set +e
  for pid in "${bg_pids[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  rm -rf -- "$tmp"
  return "$rc"
}
on_signal() {
  local sig_rc="$1"
  trap - INT TERM HUP
  cleanup
  exit "$sig_rc"
}
trap cleanup EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP

echo '=== 1. Syntax, XML, and Qt 6 QML lint ==='
for sh_file in \
  "$root/scripts/build.sh" \
  "$root/scripts/ci-local.sh" \
  "$root/scripts/flea" \
  "$root/scripts/flea-toggle" \
  "$root/scripts/install.sh" \
  "$root/scripts/refresh.sh" \
  "$root/scripts/uninstall.sh" \
  "$root/tests/native.sh" \
  "$root/tests/render.sh" \
  "$root/tests/offline.sh"; do
  bash -n -- "$sh_file"
done

for js_file in \
  "$root/scripts/overlay.mjs" \
  "$root/tests/native-driver.mjs" \
  "$root/tests/project-fonts.mjs"; do
  "$node_bin" --check "$js_file"
done

if command -v xmllint >/dev/null 2>&1; then
  xmllint --noout "$root/packaging/omadesign.xml"
fi

qmllint_qt6=""
if [[ -f /usr/lib/qt6/bin/qmllint && -x /usr/lib/qt6/bin/qmllint ]]; then
  qmllint_qt6=/usr/lib/qt6/bin/qmllint
elif command -v qmllint6 >/dev/null 2>&1; then
  qmllint_qt6=$(command -v qmllint6)
fi
if [[ -n "$qmllint_qt6" ]]; then
  qml_dir="$tmp/qml-lint"
  mkdir -p "$qml_dir/js" "$qml_dir/Quickshell/Io"
  cp "$root/ui/OmaQueue.js" "$root/ui/OmaRender.qml" "$root/ui/OmaThumbnail.qml" "$root/ui/PreviewOma.qml" "$qml_dir/"
  cat > "$qml_dir/js/Format.js" <<'JS'
.pragma library
function fileUri(p) { return "file://" + p; }
JS
  cat > "$qml_dir/MediaStrip.qml" <<'QML'
import QtQuick
Item {
    property bool playing: false
    property int position: 0
    property int duration: 0
    property bool framed: false
    signal toggled()
    signal seeked(int ms)
}
QML
  cat > "$qml_dir/Theme.qml" <<'QML'
pragma Singleton
import QtQuick
QtObject {
    readonly property QtObject color: QtObject {
        readonly property color background: "#111111"
        readonly property color error: "#ff5555"
        readonly property color muted: "#999999"
    }
    readonly property QtObject spacing: QtObject {
        readonly property int gap: 8
        readonly property int hairline: 1
    }
    readonly property QtObject font: QtObject {
        readonly property string family: "sans-serif"
        readonly property int body: 14
        readonly property int caption: 12
    }
    readonly property int chromeHeight: 28
}
QML
  cat > "$qml_dir/qmldir" <<'QMLDIR'
singleton Theme 1.0 Theme.qml
MediaStrip 1.0 MediaStrip.qml
OmaRender 1.0 OmaRender.qml
OmaThumbnail 1.0 OmaThumbnail.qml
PreviewOma 1.0 PreviewOma.qml
QMLDIR
  cat > "$qml_dir/Quickshell/Io/qmldir" <<'QMLDIR'
module Quickshell.Io
Process 1.0 Process.qml
StdioCollector 1.0 StdioCollector.qml
QMLDIR
  cat > "$qml_dir/Quickshell/Io/Process.qml" <<'QML'
import QtQuick
QtObject {
    property var command: []
    property bool running: false
    property var stdout: null
    property var stderr: null
    signal exited(int code, int status)
}
QML
  cat > "$qml_dir/Quickshell/Io/StdioCollector.qml" <<'QML'
import QtQuick
QtObject {
    property bool waitForEnd: false
    property string text: ""
}
QML
  "$qmllint_qt6" -I "$qml_dir" \
    "$qml_dir/OmaQueue.js" \
    "$qml_dir/OmaRender.qml" \
    "$qml_dir/OmaThumbnail.qml" \
    "$qml_dir/PreviewOma.qml"
  echo 'Qt 6 qmllint passed.'
fi

echo '=== 2. OmaQueue.js concurrency scheduler tests ==='
"$node_bin" - "$root/ui/OmaQueue.js" <<'JS'
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const source = fs.readFileSync(process.argv[2], 'utf8').replace(/^\.pragma library\s*\n/, '');
const ctx = vm.createContext({});
vm.runInContext(source, ctx);

// Thumbnail lane caps at 2.
const started = [];
const t1 = ctx.nextToken();
const t2 = ctx.nextToken();
const t3 = ctx.nextToken();
ctx.enqueue('thumbnail-cached', t1, () => started.push('t1'));
ctx.enqueue('thumbnail-cached', t2, () => started.push('t2'));
ctx.enqueue('thumbnail-cached', t3, () => started.push('t3'));
assert.deepEqual(started, ['t1', 't2']);
assert.equal(ctx.activeCount('thumbnail-cached'), 2);
assert.equal(ctx.queuedCount('thumbnail-cached'), 1);

// Cancelling queued job prevents it from starting; releasing t1 leaves slot open.
const t4 = ctx.nextToken();
ctx.enqueue('thumbnail-cached', t4, () => started.push('t4'));
ctx.cancel('thumbnail-cached', t3);
assert.equal(ctx.queuedCount('thumbnail-cached'), 1);
ctx.release('thumbnail-cached', t1);
assert.deepEqual(started, ['t1', 't2', 't4']);

// Idempotent double release must not underflow or corrupt counts.
ctx.release('thumbnail-cached', t1);
ctx.release('thumbnail-cached', 99999);
assert.equal(ctx.activeCount('thumbnail-cached'), 2);
ctx.release('thumbnail-cached', t2);
ctx.release('thumbnail-cached', t4);
assert.equal(ctx.activeCount('thumbnail-cached'), 0);

// Preview lane caps at 1.
const pStarted = [];
const p1 = ctx.nextToken();
const p2 = ctx.nextToken();
ctx.enqueue('preview', p1, () => pStarted.push('p1'));
ctx.enqueue('preview', p2, () => pStarted.push('p2'));
assert.deepEqual(pStarted, ['p1']);
assert.equal(ctx.activeCount('preview'), 1);
assert.equal(ctx.queuedCount('preview'), 1);
ctx.release('preview', p1);
assert.deepEqual(pStarted, ['p1', 'p2']);
ctx.release('preview', p2);
assert.equal(ctx.activeCount('preview'), 0);

// Prototype keys and invalid inputs must never crash, mutate lanes, or leak slots.
for (const badMode of ['', null, undefined, 'toString', 'constructor', 'prototype', '__proto__']) {
  assert.equal(ctx.activeCount(badMode), 0);
  assert.equal(ctx.queuedCount(badMode), 0);
  ctx.enqueue(badMode, ctx.nextToken(), () => { throw new Error('must not run'); });
  ctx.release(badMode, 1);
}
assert.equal(ctx.activeCount('never-created-lane'), 0);
assert.equal(ctx.queuedCount('never-created-lane'), 0);
ctx.enqueue('preview', 0, () => { throw new Error('must not run'); });
ctx.enqueue('preview', -5, () => { throw new Error('must not run'); });
ctx.enqueue('preview', Number.NaN, () => { throw new Error('must not run'); });
ctx.enqueue('preview', ctx.nextToken(), 'not-a-function');
assert.equal(ctx.activeCount('preview'), 0);
assert.equal(ctx.queuedCount('preview'), 0);

// Re-entrant synchronous release across 200 queued jobs completes iteratively without nested callback re-entrancy.
let burstDone = 0;
let inCb = 0;
let maxNesting = 0;
const burstFirst = ctx.nextToken();
ctx.enqueue('preview', burstFirst, () => {});
for (let i = 0; i < 200; i++) {
  const tok = ctx.nextToken();
  ctx.enqueue('preview', tok, () => {
    inCb++;
    if (inCb > maxNesting) maxNesting = inCb;
    burstDone++;
    ctx.release('preview', tok);
    inCb--;
  });
}
assert.equal(ctx.queuedCount('preview'), 200);
ctx.release('preview', burstFirst);
assert.equal(burstDone, 200);
assert.equal(maxNesting, 1, 're-entrant releases must stay iterative (no nested _pump callbacks)');
assert.equal(ctx.activeCount('preview'), 0);
assert.equal(ctx.queuedCount('preview'), 0);

// Throwing startFn releases its slot, drains the next waiting job, and still propagates the error.
const errTokens = [ctx.nextToken(), ctx.nextToken(), ctx.nextToken()];
let afterThrowRan = false;
ctx.enqueue('preview', errTokens[0], () => {});
ctx.enqueue('preview', errTokens[1], () => { throw new Error('boom'); });
ctx.enqueue('preview', errTokens[2], () => { afterThrowRan = true; });
assert.throws(() => ctx.release('preview', errTokens[0]), /boom/);
assert.equal(afterThrowRan, true);
assert.equal(ctx.activeCount('preview'), 1);
assert.equal(ctx.queuedCount('preview'), 0);
ctx.release('preview', errTokens[2]);
assert.equal(ctx.activeCount('preview'), 0);
console.log('OmaQueue.js tests passed.');
JS

echo '=== 3. Synthetic Flea UI fixture + overlay.mjs + native-driver.mjs ==='
make_fake_flea_ui() {
  local dir="$1"
  mkdir -p "$dir/js" "$dir/boot"
  printf 'import QtQuick\nItem {}\n' > "$dir/boot/shell.qml"
  printf 'module Flea\nPreview 1.0 Preview.qml\n' > "$dir/qmldir"
  cat > "$dir/js/Kinds.js" <<'EOF'
const IMAGE = 1
function quickLookKind(icon, name) {
    return 0
}
EOF
  cat > "$dir/js/Facts.js" <<'EOF'
const IMAGE = 1
const UNKNOWN_KIND = 0
function fact(row, kindName) {
    if (kindName === UNKNOWN_KIND) {
        return 0
    }
    return 1
}
EOF
  cat > "$dir/js/Thumbs.js" <<'EOF'
function allowed(row, mode) {
    return true
}
EOF
  cat > "$dir/Preview.qml" <<'EOF'
Item {
    id: root
    property string path: ""
    property bool isImage: true
    property bool isMedia: false
    readonly property bool isPdf: false
    readonly property int position: (root.isMedia && mediaLoader.item) ? mediaLoader.item.position : 0
    readonly property int duration: (root.isMedia && mediaLoader.item) ? mediaLoader.item.duration : 0
    function open() {
        imageLoader.source = root.isImage ? "PreviewImage.qml" : ""
    }
    function togglePlay() {
        if (root.isMedia && mediaLoader.item) mediaLoader.item.togglePlay()
    }
    function seekTo(ms) {
        if (root.isMedia && mediaLoader.item) mediaLoader.item.seekTo(ms)
    }
}
EOF
  cat > "$dir/js/Focus.js" <<'EOF'
function f(root) { return root.preview.isMedia && root.preview.isMedia }
EOF
  cat > "$dir/js/PreviewKeys.js" <<'EOF'
function k(root) { return root.preview.isMedia }
EOF
  for f in Row.qml GridTile.qml ColumnRow.qml; do
    cat > "$dir/$f" <<'EOF'
Item {
    id: root
    property string thumb: ""
    property string thumbnail: root.thumb
    property string literalDollar: "$$$&"
}
EOF
  done
  for f in List.qml GridArea.qml; do
    cat > "$dir/$f" <<'EOF'
Item {
    delegate: Row {
        row: root.pane.rowFor(listingIndex)
    }
}
EOF
  done
  cat > "$dir/ColumnPane.qml" <<'EOF'
Item {
    delegate: ColumnRow {
            thumb: root.pane !== null && Thumbs.allowed(row, ViewState.thumbnailMode)
    }
}
EOF
  cat > "$dir/PickerList.qml" <<'EOF'
Item {
    delegate: Row {
        row: cell.shownRow
    }
}
EOF
  cat > "$dir/PreviewColumn.qml" <<'EOF'
Item {
    id: root
    property string path: ""
    readonly property bool wantsThumb: true
    function update() {
        if (!root.manualHold && root.noThumbComing && root.previewState === Facts.IMAGE) {}
    }
    Item {
            Image {
                id: frameThumb
            }
            Text {
                visible: root.previewState === Facts.ERROR || (root.previewState === Facts.UNSUPPORTED && !root.thumbShown)
            }
    }
}
EOF
  cat > "$dir/Ipc.qml" <<'EOF'
Item {
    property IpcHandler flea: IpcHandler {
        function ready(): bool { return true }
    }
    property var fleaWindow: null
}
EOF
}

fake_ui="$tmp/fake-flea-ui"
make_fake_flea_ui "$fake_ui"
# Make packaged files read-only (0444) to prove overlay.mjs & native-driver.mjs write atomically.
find "$fake_ui" -type f -exec chmod 0444 {} +

out_ui="$tmp/overlay-out"
"$node_bin" "$root/scripts/overlay.mjs" "$fake_ui" "$out_ui" "$root"

"$node_bin" - "$out_ui" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const dir = process.argv[2];

// Production Ipc.qml must NOT be patched by overlay.mjs.
const ipc = fs.readFileSync(path.join(dir, 'Ipc.qml'), 'utf8');
assert.ok(!ipc.includes('omaPreviewState'), 'production Ipc.qml must not expose test methods');

// Row/GridTile/ColumnRow rewritten safely without breaking : root.thumb or root.thumbnail.
for (const f of ['Row.qml', 'GridTile.qml', 'ColumnRow.qml']) {
  const txt = fs.readFileSync(path.join(dir, f), 'utf8');
  assert.ok(txt.includes('property string thumbnail: root.omaThumb'));
  assert.ok(txt.includes('readonly property string omaThumb: omaThumbnail.item ? omaThumbnail.item.file : root.thumb'));
  assert.ok(txt.includes('Accessible.ignored: true'));
  assert.ok(txt.includes('property string literalDollar: "$$$&"'));
}

// PreviewColumn z:1 and settleMs = 250.
const col = fs.readFileSync(path.join(dir, 'PreviewColumn.qml'), 'utf8');
assert.ok(col.includes('z: 1'));
assert.ok(col.includes('item.settleMs = 250'));

// Preview.qml renderedFile + typeof guards.
const prev = fs.readFileSync(path.join(dir, 'Preview.qml'), 'utf8');
assert.ok(prev.includes('imageLoader.item.renderedFile !== undefined'));
assert.ok(prev.includes('typeof imageLoader.item.togglePlay === "function"'));

// Directory guard (!row.d) prevents folders named *.oma from invoking oma-preview.
for (const f of ['List.qml', 'GridArea.qml', 'ColumnPane.qml', 'PickerList.qml']) {
  const txt = fs.readFileSync(path.join(dir, f), 'utf8');
  assert.ok(txt.includes('row && !row.d'), `${f} must skip directory rows in omaPath`);
}

// OmaQueue.js copied cleanly outside qmldir .qml loop.
assert.ok(fs.existsSync(path.join(dir, 'OmaQueue.js')));
const qmldir = fs.readFileSync(path.join(dir, 'qmldir'), 'utf8');
assert.ok(qmldir.includes('OmaRender 1.0 OmaRender.qml'));
assert.ok(qmldir.includes('OmaThumbnail 1.0 OmaThumbnail.qml'));
assert.ok(qmldir.includes('PreviewOma 1.0 PreviewOma.qml'));
assert.ok(!qmldir.includes('OmaQueue'), 'OmaQueue.js must not be truncated into qmldir');
JS

# Ensure overlay.mjs left no orphaned atomic temp files in output directory.
[[ -z "$(find "$out_ui" -name '.*.tmp' -print)" ]]

# Negative overlay.mjs checks: anchor mismatch and missing UI file must exit 2 and leave no partial output; existing dest must exit 1.
broken_ui="$tmp/broken-flea-ui"
make_fake_flea_ui "$broken_ui"
sed -i 's/isPdf/isDocument/' "$broken_ui/Preview.qml"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$broken_ui" "$tmp/broken-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]
[[ ! -e "$tmp/broken-out" ]]

missing_file_ui="$tmp/missing-file-ui"
make_fake_flea_ui "$missing_file_ui"
rm -f "$missing_file_ui/PreviewColumn.qml"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$missing_file_ui" "$tmp/missing-file-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]
[[ ! -e "$tmp/missing-file-out" ]]

missing_js_dir_ui="$tmp/missing-js-dir-ui"
make_fake_flea_ui "$missing_js_dir_ui"
rm -rf "$missing_js_dir_ui/js"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$missing_js_dir_ui" "$tmp/missing-js-dir-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]
[[ ! -e "$tmp/missing-js-dir-out" ]]

missing_shell_ui="$tmp/missing-shell-ui"
make_fake_flea_ui "$missing_shell_ui"
rm -f "$missing_shell_ui/boot/shell.qml"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$missing_shell_ui" "$tmp/missing-shell-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]
[[ ! -e "$tmp/missing-shell-out" ]]

# Symlink-escape & internal-symlink checks inside copied UI must fail with exit 1 without touching external targets or leaving partial output.
escape_sentinel="$tmp/outside-sentinel.txt"
printf 'UNTOUCHED\n' > "$escape_sentinel"
symlink_file_ui="$tmp/symlink-file-ui"
make_fake_flea_ui "$symlink_file_ui"
rm -f "$symlink_file_ui/Preview.qml"
ln -s "$escape_sentinel" "$symlink_file_ui/Preview.qml"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$symlink_file_ui" "$tmp/symlink-file-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/symlink-file-out" ]]
[[ "$(<"$escape_sentinel")" == "UNTOUCHED" ]]

outside_js="$tmp/outside-js"
mkdir -p "$outside_js"
cp "$fake_ui/js/"* "$outside_js/"
symlink_dir_ui="$tmp/symlink-dir-ui"
make_fake_flea_ui "$symlink_dir_ui"
rm -rf "$symlink_dir_ui/js"
ln -s "$outside_js" "$symlink_dir_ui/js"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$symlink_dir_ui" "$tmp/symlink-dir-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/symlink-dir-out" ]]

internal_symlink_dir_ui="$tmp/internal-symlink-dir-ui"
make_fake_flea_ui "$internal_symlink_dir_ui"
mv "$internal_symlink_dir_ui/js" "$internal_symlink_dir_ui/js-real"
ln -s "js-real" "$internal_symlink_dir_ui/js"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$internal_symlink_dir_ui" "$tmp/internal-symlink-dir-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/internal-symlink-dir-out" ]]

symlink_shell_ui="$tmp/symlink-shell-ui"
make_fake_flea_ui "$symlink_shell_ui"
rm -f "$symlink_shell_ui/boot/shell.qml"
ln -s "$escape_sentinel" "$symlink_shell_ui/boot/shell.qml"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$symlink_shell_ui" "$tmp/symlink-shell-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/symlink-shell-out" ]]
[[ "$(<"$escape_sentinel")" == "UNTOUCHED" ]]

symlink_asset_ui="$tmp/symlink-asset-ui"
make_fake_flea_ui "$symlink_asset_ui"
ln -s "$escape_sentinel" "$symlink_asset_ui/OmaQueue.js"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$symlink_asset_ui" "$tmp/symlink-asset-out" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/symlink-asset-out" ]]
[[ "$(<"$escape_sentinel")" == "UNTOUCHED" ]]

# readPluginAsset must refuse symlinked plugin files & symlinked plugin ui/ dir; overlap check must catch ..out.
bad_plugin_file="$tmp/bad-plugin-file"
mkdir -p "$bad_plugin_file/ui"
cp "$root/ui/"* "$bad_plugin_file/ui/"
rm -f "$bad_plugin_file/ui/OmaQueue.js"
ln -s "$escape_sentinel" "$bad_plugin_file/ui/OmaQueue.js"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$fake_ui" "$tmp/bad-plugin-file-out" "$bad_plugin_file" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/bad-plugin-file-out" ]]
[[ "$(<"$escape_sentinel")" == "UNTOUCHED" ]]

bad_plugin_dir="$tmp/bad-plugin-dir"
mkdir -p "$bad_plugin_dir"
ln -s "$root/ui" "$bad_plugin_dir/ui"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$fake_ui" "$tmp/bad-plugin-dir-out" "$bad_plugin_dir" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$tmp/bad-plugin-dir-out" ]]

overlap_plugin="$tmp/overlap-plugin"
mkdir -p "$overlap_plugin/ui"
cp "$root/ui/"* "$overlap_plugin/ui/"
rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$fake_ui" "$overlap_plugin/..out" "$overlap_plugin" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]
[[ ! -e "$overlap_plugin/..out" ]]

rc=0
"$node_bin" "$root/scripts/overlay.mjs" "$fake_ui" "$out_ui" "$root" 2>/dev/null || rc=$?
[[ "$rc" -eq 1 ]]

# native-driver.mjs happy path on 0444 Ipc.qml + negative checks (missing, duplicate anchor, and symlink target).
"$node_bin" "$root/tests/native-driver.mjs" "$out_ui/Ipc.qml"
grep -Fq 'target: "omaVerification"' "$out_ui/Ipc.qml"
grep -Fq 'function omaPreviewState()' "$out_ui/Ipc.qml"
[[ -z "$(find "$out_ui" -name '.*.tmp' -print)" ]]
if "$node_bin" "$root/tests/native-driver.mjs" 2>/dev/null; then exit 1; fi
printf 'Item {}\n' > "$tmp/bad-ipc.qml"
if "$node_bin" "$root/tests/native-driver.mjs" "$tmp/bad-ipc.qml" 2>/dev/null; then exit 1; fi
printf 'Item {\n    property var fleaWindow: null\n    property var fleaWindow: null\n}\n' > "$tmp/dup-ipc.qml"
if "$node_bin" "$root/tests/native-driver.mjs" "$tmp/dup-ipc.qml" 2>/dev/null; then exit 1; fi
cp "$fake_ui/Ipc.qml" "$tmp/ipc-real.qml"
chmod 0644 "$tmp/ipc-real.qml"
ln -s "$tmp/ipc-real.qml" "$tmp/ipc-link.qml"
if "$node_bin" "$root/tests/native-driver.mjs" "$tmp/ipc-link.qml" 2>/dev/null; then exit 1; fi
if grep -Fq 'omaVerification' "$tmp/ipc-real.qml"; then exit 1; fi
echo 'overlay.mjs and native-driver.mjs tests passed.'

echo '=== 4. project-fonts.mjs tests ==='
pf_dir="$tmp/project-fonts"
mkdir -p "$pf_dir/sub"
printf 'FAKEFONTBYTES' > "$pf_dir/test.ttf"
cat > "$pf_dir/in.oma" <<EOF
{"version":12,"doc":{"layers":[{"font":"$pf_dir/test.ttf"},{"font":"omatype:existing"},{"font":"$pf_dir/sub"}]}}
EOF
"$node_bin" "$root/tests/project-fonts.mjs" "$pf_dir/in.oma" "$pf_dir/out.oma" >/dev/null
grep -Fq '"omatype:' "$pf_dir/out.oma"
grep -Fq '"omatype:existing"' "$pf_dir/out.oma"
[[ $(find "$pf_dir/.omabrand/fonts" -name '*.ttf' | wc -l) -eq 1 ]]

# Refuse same path & hard-link overwrite.
if "$node_bin" "$root/tests/project-fonts.mjs" "$pf_dir/in.oma" "$pf_dir/in.oma" 2>/dev/null; then exit 1; fi
ln "$pf_dir/in.oma" "$pf_dir/hard.oma"
if "$node_bin" "$root/tests/project-fonts.mjs" "$pf_dir/in.oma" "$pf_dir/hard.oma" 2>/dev/null; then exit 1; fi

# Zero valid fonts (dir only) -> fails without creating .omabrand/fonts or output.
mkdir -p "$pf_dir/nofonts"
printf '{"doc":{"font":"%s"}}\n' "$pf_dir/sub" > "$pf_dir/nofonts/in.oma"
if "$node_bin" "$root/tests/project-fonts.mjs" "$pf_dir/nofonts/in.oma" "$pf_dir/nofonts/out.oma" 2>/dev/null; then exit 1; fi
[[ ! -e "$pf_dir/nofonts/.omabrand" && ! -e "$pf_dir/nofonts/out.oma" ]]

# Malformed JSON & missing args.
printf '{broken' > "$pf_dir/bad.oma"
if "$node_bin" "$root/tests/project-fonts.mjs" "$pf_dir/bad.oma" "$pf_dir/bad-out.oma" 2>/dev/null; then exit 1; fi
if "$node_bin" "$root/tests/project-fonts.mjs" 2>/dev/null; then exit 1; fi
echo 'project-fonts.mjs tests passed.'

echo '=== 5. flea-toggle fd-9 release, non-blocking flock, Hyprland fallback & FLEA_BIN ==='
ft_dir="$tmp/flea-toggle"
mkdir -p "$ft_dir/home/.local/bin" "$ft_dir/bin" "$ft_dir/runtime"
chmod 700 "$ft_dir/runtime"

cat > "$ft_dir/home/.local/bin/flea" <<'EOF'
#!/usr/bin/env bash
if [[ -e /proc/$$/fd/9 ]]; then
  echo "LEAKED_FD_9" > "$TEST_FT_DIR/fd9-status"
else
  echo "CLOSED_FD_9" > "$TEST_FT_DIR/fd9-status"
fi
printf '%s\n' "$$" > "$TEST_FT_DIR/flea.pid"
printf '%s\n' "$*" > "$TEST_FT_DIR/flea.args"
sleep 30
EOF
chmod 0755 "$ft_dir/home/.local/bin/flea"

cat > "$ft_dir/bin/hyprctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_FT_DIR/hyprctl.log"
if [[ "$1" == "-j" && "$2" == "activewindow" ]]; then
  cat "$TEST_FT_DIR/active.json"
  exit 0
fi
if [[ "$1" == "-j" && "$2" == "clients" ]]; then
  cat "$TEST_FT_DIR/clients.json"
  exit 0
fi
if [[ "$1" == "eval" && "${TEST_HYPR_FAIL_EVAL:-0}" == "1" ]]; then
  exit 1
fi
exit 0
EOF
chmod 0755 "$ft_dir/bin/hyprctl"

printf '{}' > "$ft_dir/active.json"
printf '[]' > "$ft_dir/clients.json"
(
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle" /tmp/folder
)
for _ in {1..50}; do
  [[ -s "$ft_dir/flea.pid" && -s "$ft_dir/fd9-status" && -s "$ft_dir/flea.args" ]] && break
  sleep 0.05
done
flea_stub_pid=$(<"$ft_dir/flea.pid")
bg_pids+=("$flea_stub_pid")
kill -0 "$flea_stub_pid"
[[ $(<"$ft_dir/fd9-status") == "CLOSED_FD_9" ]]
[[ $(<"$ft_dir/flea.args") == "--gui /tmp/folder" ]]
flock -n "$ft_dir/runtime/flea-toggle.lock" true

# Non-blocking flock contention must exit 0 immediately without invoking hyprctl.
: > "$ft_dir/hyprctl.log"
(
  exec 8>"$ft_dir/runtime/flea-toggle.lock"
  flock 8
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
)
[[ ! -s "$ft_dir/hyprctl.log" ]]

# Missing dependency (hyprctl absent on restricted PATH) exits non-zero with clear stderr message.
mkdir -p "$ft_dir/empty-bin"
ln -sf "$(command -v jq)" "$ft_dir/empty-bin/jq"
ln -sf "$(command -v flock)" "$ft_dir/empty-bin/flock"
if (
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/empty-bin"
  /usr/bin/bash "$root/scripts/flea-toggle"
) 2>"$ft_dir/missing-dep.err"; then exit 1; fi
grep -Fq "missing required tool 'hyprctl'" "$ft_dir/missing-dep.err"

# Focus & close branches + classic Hyprland dispatch fallback when eval fails.
printf '{"address":"0xabc"}' > "$ft_dir/active.json"
printf '[{"class":"com.thisisgm.flea","address":"0x123"}]' > "$ft_dir/clients.json"
(
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir" TEST_HYPR_FAIL_EVAL=1
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
)
grep -Fq 'dispatch focuswindow address:0x123' "$ft_dir/hyprctl.log"

printf '{"address":"0x123"}' > "$ft_dir/active.json"
(
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir" TEST_HYPR_FAIL_EVAL=1
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
)
grep -Fq 'dispatch closewindow address:0x123' "$ft_dir/hyprctl.log"

# Explicit FLEA_BIN takes priority over ~/.local/bin/flea.
cat > "$ft_dir/custom-flea" <<'EOF'
#!/usr/bin/env bash
echo "CUSTOM_FLEA_BIN" > "$TEST_FT_DIR/custom.hit"
EOF
chmod 0755 "$ft_dir/custom-flea"
printf '{}' > "$ft_dir/active.json"
printf '[]' > "$ft_dir/clients.json"
(
  unset FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export FLEA_BIN="$ft_dir/custom-flea"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
)
for _ in {1..50}; do [[ -s "$ft_dir/custom.hit" ]] && break; sleep 0.05; done
[[ $(<"$ft_dir/custom.hit") == "CUSTOM_FLEA_BIN" ]]
[[ $(stat -c '%a' "$ft_dir/runtime/flea-toggle.lock") == "600" ]]

# Symlinked XDG_RUNTIME_DIR, symlinked/directory lock file, and bad HOME fail closed.
ln -s "$ft_dir/runtime" "$ft_dir/runtime-link"
if (
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime-link" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
) 2>/dev/null; then exit 1; fi

mkdir -p "$ft_dir/runtime-bad"
chmod 700 "$ft_dir/runtime-bad"
ln -s "$escape_sentinel" "$ft_dir/runtime-bad/flea-toggle.lock"
if (
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime-bad" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
) 2>/dev/null; then exit 1; fi
rm -f "$ft_dir/runtime-bad/flea-toggle.lock"
mkdir -p "$ft_dir/runtime-bad/flea-toggle.lock"
if (
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime-bad" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle"
) 2>/dev/null; then exit 1; fi

for bad_home in "/tmp/.." "///" "/." "/./" $'/tmp/bad\rhome'; do
  if (
    unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
    export HOME="$bad_home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
    export PATH="$ft_dir/bin:$PATH"
    "$root/scripts/flea-toggle"
  ) 2>/dev/null; then exit 1; fi
done

# Non-executable (0644) hyprctl on restricted PATH must be rejected by resolve_exec.
mkdir -p "$ft_dir/noexec-bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$ft_dir/noexec-bin/hyprctl"
chmod 0644 "$ft_dir/noexec-bin/hyprctl"
ln -sf "$(command -v jq)" "$ft_dir/noexec-bin/jq"
ln -sf "$(command -v flock)" "$ft_dir/noexec-bin/flock"
if (
  unset FLEA_BIN FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export PATH="$ft_dir/noexec-bin"
  /usr/bin/bash "$root/scripts/flea-toggle"
) 2>"$ft_dir/noexec-dep.err"; then exit 1; fi
grep -Fq "missing required tool 'hyprctl'" "$ft_dir/noexec-dep.err"

# Directory FLEA_BIN is ignored cleanly (falls back to launcher) and CDPATH does not break flea-toggle.
: > "$ft_dir/flea.pid"
: > "$ft_dir/flea.args"
mkdir -p "$ft_dir/dir-as-flea-bin"
(
  unset FLEA_UI FLEA_SYSTEM_BIN FLEA_PACKAGE_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$ft_dir/home" XDG_DATA_HOME="$ft_dir/data" XDG_RUNTIME_DIR="$ft_dir/runtime" TEST_FT_DIR="$ft_dir"
  export FLEA_BIN="$ft_dir/dir-as-flea-bin" CDPATH="/tmp:/"
  export PATH="$ft_dir/bin:$PATH"
  "$root/scripts/flea-toggle" --version
)
for _ in {1..50}; do
  [[ -s "$ft_dir/flea.pid" && -s "$ft_dir/flea.args" ]] && break
  sleep 0.05
done
flea_fallback_pid=$(<"$ft_dir/flea.pid")
bg_pids+=("$flea_fallback_pid")
[[ $(<"$ft_dir/flea.args") == "--gui --version" ]]
echo 'flea-toggle tests passed.'

echo '=== 6. Sandboxed install.sh, refresh.sh, scripts/flea, and uninstall.sh lifecycle ==='
sb="$tmp/sandbox"
mkdir -p "$sb/home" "$sb/data" "$sb/config" "$sb/cache" "$sb/shims" "$sb/sys"
printf '#!/usr/bin/env bash\nprintf "FLEA_UI=%%s\\n" "${FLEA_UI:-}" > "$TEST_SB/flea-exec.out"\n' > "$sb/sys/flea"
chmod 0755 "$sb/sys/flea"
printf '#!/usr/bin/env bash\necho fake-renderer\n' > "$sb/sys/oma-preview"
chmod 0755 "$sb/sys/oma-preview"

for shim in sudo systemctl dbus-update-activation-environment update-desktop-database update-mime-database ffmpeg; do
  cat > "$sb/shims/$shim" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "$shim" "\$*" >> "\$TEST_SB/calls.log"
if [[ "$shim" == "systemctl" || "$shim" == "dbus-update-activation-environment" ]]; then
  exit "\${TEST_BUS_EXIT:-0}"
fi
exit 0
EOF
  chmod 0755 "$sb/shims/$shim"
done

run_sb() {
  (
    unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
    export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
    export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$fake_ui" TEST_SB="$sb"
    export PATH="$sb/shims:$PATH"
    "$@"
  )
}

# 6pre. Early overlay dry-run against broken Flea UI exits 2 before creating $state or calling sudo.
: > "$sb/calls.log"
rc=0
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$broken_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
) || rc=$?
[[ "$rc" -eq 2 ]]
[[ ! -e "$sb/data/flea-omadesign" ]]
[[ ! -s "$sb/calls.log" ]]

# 6a. Fresh install with missing $data/applications succeeds, installs managed ~/.local/bin/flea.
run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
grep -Fqx '# Managed by flea-omadesign' "$sb/home/.local/bin/flea"
grep -Fq "FLEA_BIN=\"$sb/home/.local/bin/flea\"" "$sb/config/environment.d/90-flea-omadesign.conf"
grep -Fq 'Exec=/usr/bin/env RAYON_NUM_THREADS=2 MALLOC_ARENA_MAX=2 /usr/local/bin/oma-preview' "$sb/data/thumbnailers/omadesign.thumbnailer"
[[ ! -e "$sb/data/flea-omadesign/plugin/scripts/install.sh" ]]
[[ -f "$sb/data/flea-omadesign/ui/boot/shell.qml" ]]

# 6b. Running managed ~/.local/bin/flea exports FLEA_UI on hit; repeat refresh keeps same stage; plugin edit triggers rebuild.
stage_before=$(readlink "$sb/data/flea-omadesign/ui")
stamp_before=$(<"$sb/data/flea-omadesign/ui.stamp")
run_sb "$sb/home/.local/bin/flea"
grep -Fq "FLEA_UI=$sb/data/flea-omadesign/ui" "$sb/flea-exec.out"
[[ "$(readlink "$sb/data/flea-omadesign/ui")" == "$stage_before" ]]
printf '\n// touch\n' >> "$sb/data/flea-omadesign/plugin/ui/PreviewOma.qml"
run_sb "$sb/data/flea-omadesign/plugin/scripts/refresh.sh"
[[ "$(readlink "$sb/data/flea-omadesign/ui")" != "$stage_before" ]]
[[ "$(<"$sb/data/flea-omadesign/ui.stamp")" != "$stamp_before" ]]

# 6c. Breaking Flea UI triggers exit 2 from refresh.sh and scripts/flea unsets inherited FLEA_UI & clears session env.
rc=0
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$broken_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/data/flea-omadesign/plugin/scripts/refresh.sh" 2>/dev/null
) || rc=$?
[[ "$rc" -eq 2 ]]

: > "$sb/calls.log"
(
  unset FLEA_BIN OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export FLEA_UI="$sb/data/flea-omadesign/ui"
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$broken_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/home/.local/bin/flea" 2>/dev/null
)
grep -Fxq 'FLEA_UI=' "$sb/flea-exec.out"
grep -Fqx 'dbus-update-activation-environment FLEA_UI=' "$sb/calls.log"
grep -Fqx 'systemctl --user unset-environment FLEA_UI' "$sb/calls.log"

# 6d. Re-install cleans stale plugin artifacts; uninstall --keep-cache rejects bad flags (exit 2).
touch "$sb/data/flea-omadesign/plugin/stale-file"
run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
[[ ! -e "$sb/data/flea-omadesign/plugin/stale-file" ]]

rc=0
run_sb "$root/scripts/uninstall.sh" --keepcache 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]]

# 6e. Flat cache cleanup preserves unmanaged files while removing cached renders/manifests.
mkdir -p "$sb/cache/flea-omadesign"
touch "$sb/cache/flea-omadesign/abc.png" "$sb/cache/flea-omadesign/abc.json" "$sb/cache/flea-omadesign/keep-me.txt"
: > "$sb/calls.log"
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1
[[ ! -e "$sb/home/.local/bin/flea" ]]
[[ ! -e "$sb/cache/flea-omadesign/abc.png" && ! -e "$sb/cache/flea-omadesign/abc.json" ]]
[[ -f "$sb/cache/flea-omadesign/keep-me.txt" ]]
# Verify dbus-update-activation-environment (without --systemd) ran strictly BEFORE systemctl unset-environment.
dbus_line=$(grep -n '^dbus-update-activation-environment FLEA_UI= FLEA_BIN=$' "$sb/calls.log" | head -n 1 | cut -d: -f1)
sys_line=$(grep -n '^systemctl --user unset-environment FLEA_UI FLEA_BIN$' "$sb/calls.log" | head -n 1 | cut -d: -f1)
[[ -n "$dbus_line" && -n "$sys_line" && "$dbus_line" -lt "$sys_line" ]]

# 6f. Unmanaged user ~/.local/bin/flea is preserved across install & uninstall, and FLEA_BIN fallback launcher works.
mkdir -p "$sb/home/.local/bin"
printf '#!/usr/bin/env bash\necho custom-user-flea\n' > "$sb/home/.local/bin/flea"
chmod 0755 "$sb/home/.local/bin/flea"
TEST_BUS_EXIT=1 run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
grep -Fq 'custom-user-flea' "$sb/home/.local/bin/flea"
grep -Fq "FLEA_BIN=\"$sb/data/flea-omadesign/plugin/scripts/flea\"" "$sb/config/environment.d/90-flea-omadesign.conf"
run_sb "$sb/data/flea-omadesign/plugin/scripts/flea"
grep -Fq "FLEA_UI=$sb/data/flea-omadesign/ui" "$sb/flea-exec.out"

# 6g. --keep-cache preserves cache files, and headless uninstall succeeds even when bus exits 1.
touch "$sb/cache/flea-omadesign/keep.png"
TEST_BUS_EXIT=1 run_sb "$root/scripts/uninstall.sh" --keep-cache >/dev/null 2>&1
grep -Fq 'custom-user-flea' "$sb/home/.local/bin/flea"
[[ -f "$sb/cache/flea-omadesign/keep.png" ]]

# 6h. Legacy dad5b2d ~/.local/bin/flea (SHA-256 1df13acb...) is recognized as managed and cleaned on uninstall.
cat > "$sb/home/.local/bin/flea" <<'LEGACY'
#!/usr/bin/env bash
set -euo pipefail
plugin="${XDG_DATA_HOME:-$HOME/.local/share}/flea-omadesign/plugin"
if "$plugin/scripts/refresh.sh"; then
  export FLEA_UI="${XDG_DATA_HOME:-$HOME/.local/share}/flea-omadesign/ui"
else
  echo 'flea-omadesign: the installed Flea UI changed; opening the packaged UI until the adapter is updated.' >&2
  unset FLEA_UI
fi
exec /usr/bin/flea "$@"
LEGACY
chmod 0755 "$sb/home/.local/bin/flea"
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1
[[ ! -e "$sb/home/.local/bin/flea" ]]

# 6i. GPUI Flea 0.4+ (flea-gui sibling, direct or via symlink) exits 2 cleanly in install.sh/refresh.sh
#     and triggers clean fallback in scripts/flea even with cached ui.stamp or absent FLEA_PACKAGE_UI.
#     A directory named flea-gui must not false-positive.
mkdir -p "$sb/gpui-dir" "$sb/gpui-real" "$sb/gpui-link"
cp "$sb/sys/flea" "$sb/gpui-dir/flea"
mkdir -p "$sb/gpui-dir/flea-gui"
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/gpui-dir/flea" FLEA_PACKAGE_UI="$fake_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
)
[[ -f "$sb/data/flea-omadesign/ui/boot/shell.qml" ]]
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1

cp "$sb/sys/flea" "$sb/gpui-real/flea"
printf '#!/usr/bin/env bash\nexit 0\n' > "$sb/gpui-real/flea-gui"
chmod 0755 "$sb/gpui-real/flea-gui"
ln -s "$sb/gpui-real/flea" "$sb/gpui-link/flea"

for gpui_bin in "$sb/gpui-real/flea" "$sb/gpui-link/flea"; do
  : > "$sb/calls.log"
  rc=0
  (
    unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
    export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
    export FLEA_SYSTEM_BIN="$gpui_bin" FLEA_PACKAGE_UI="$tmp/nonexistent-ui" TEST_SB="$sb"
    export PATH="$sb/shims:$PATH"
    "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >"$sb/gpui-install.out" 2>"$sb/gpui-install.err"
  ) || rc=$?
  [[ "$rc" -eq 2 ]]
  grep -Fq 'GPUI' "$sb/gpui-install.err"
  [[ ! -e "$sb/data/flea-omadesign" ]]
  [[ ! -s "$sb/calls.log" ]]
done

# Simulate 0.3.x install followed by an in-place upgrade to GPUI 0.4+ (flea-gui appears beside flea
# while ui.stamp is still cached, and even after FLEA_PACKAGE_UI disappears).
run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
[[ -f "$sb/data/flea-omadesign/ui.stamp" ]]
printf '#!/usr/bin/env bash\nexit 0\n' > "$sb/sys/flea-gui"
chmod 0755 "$sb/sys/flea-gui"
rc=0
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$tmp/nonexistent-ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/data/flea-omadesign/plugin/scripts/refresh.sh" 2>"$sb/gpui-refresh.err"
) || rc=$?
[[ "$rc" -eq 2 ]]
grep -Fq 'GPUI' "$sb/gpui-refresh.err"

: > "$sb/calls.log"
: > "$sb/flea-exec.out"
(
  unset FLEA_BIN OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export FLEA_UI="$sb/data/flea-omadesign/ui"
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$tmp/nonexistent-ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/home/.local/bin/flea" 2>/dev/null
)
grep -Fxq 'FLEA_UI=' "$sb/flea-exec.out"
grep -Fqx 'dbus-update-activation-environment FLEA_UI=' "$sb/calls.log"
grep -Fqx 'systemctl --user unset-environment FLEA_UI' "$sb/calls.log"
rm -f "$sb/sys/flea-gui"
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1

# 6j. Path validation (CDPATH, bad HOME/XDG, --prebuilt-bin), symlinked target refusal,
#     atomic notified.stamp, and uninstall.sh .git symlink / temp cleanup guards.
for bad_home in "/tmp/.." "///" "/." "/./" $'/tmp/bad\rhome'; do
  for scr in "$root/scripts/install.sh" "$root/scripts/refresh.sh" "$root/scripts/flea" "$root/scripts/uninstall.sh"; do
    rc=0
    (
      unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
      export HOME="$bad_home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
      export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$fake_ui" TEST_SB="$sb"
      export PATH="$sb/shims:$PATH"
      if [[ "$scr" == *"/install.sh" ]]; then
        "$scr" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>"$sb/bad-home.err"
      else
        "$scr" >/dev/null 2>"$sb/bad-home.err"
      fi
    ) || rc=$?
    [[ "$rc" -ne 0 ]]
    grep -Fq 'HOME must be a valid absolute path' "$sb/bad-home.err"
  done
done

# --prebuilt-bin refuses symlink, directory, non-executable file, '..' path, and duplicate option.
ln -s "$sb/sys/oma-preview" "$sb/sys/oma-preview-link"
printf '#!/usr/bin/env bash\nexit 0\n' > "$sb/sys/oma-preview-noexec"
chmod 0644 "$sb/sys/oma-preview-noexec"
for bad_pre in "$sb/sys/oma-preview-link" "$sb/sys" "$sb/sys/oma-preview-noexec" "$sb/sys/../sys/oma-preview"; do
  rc=0
  run_sb "$root/scripts/install.sh" --prebuilt-bin "$bad_pre" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 1 ]]
done
rc=0
run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]]

# Bad XDG_DATA_HOME ('///' or '/tmp/..') falls back safely to $HOME/.local/share, and CDPATH is neutralized.
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home///" XDG_DATA_HOME="/tmp/.." XDG_CONFIG_HOME="///" XDG_CACHE_HOME="$sb/cache"
  export CDPATH="/tmp:/"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$fake_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
)
[[ -f "$sb/home/.local/share/flea-omadesign/ui/boot/shell.qml" ]]
[[ -f "$sb/home/.config/environment.d/90-flea-omadesign.conf" ]]
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY DISPLAY
  export HOME="$sb/home///" XDG_DATA_HOME="/tmp/.." XDG_CONFIG_HOME="///" XDG_CACHE_HOME="$sb/cache"
  export CDPATH="/tmp:/"
  export FLEA_SYSTEM_BIN="$sb/sys/flea" FLEA_PACKAGE_UI="$fake_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$root/scripts/uninstall.sh" >/dev/null 2>&1
)
[[ ! -e "$sb/home/.local/share/flea-omadesign" ]]

# Symlinked target files must be refused without overwriting the external sentinel.
sb_sentinel="$tmp/sb-sentinel.txt"
printf 'SB_UNTOUCHED\n' > "$sb_sentinel"
run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1
for sym_target in \
  "$sb/data/flea-omadesign/node.path" \
  "$sb/data/thumbnailers/omadesign.thumbnailer" \
  "$sb/config/environment.d/90-flea-omadesign.conf"; do
  rm -f -- "$sym_target"
  ln -s "$sb_sentinel" "$sym_target"
  rc=0
  run_sb "$root/scripts/install.sh" --prebuilt-bin "$sb/sys/oma-preview" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 1 ]]
  [[ "$(<"$sb_sentinel")" == "SB_UNTOUCHED" ]]
  rm -f -- "$sym_target"
done

# Symlinked ui.stamp in refresh.sh must fail closed without touching sentinel.
rm -f -- "$sb/data/flea-omadesign/ui.stamp"
ln -s "$sb_sentinel" "$sb/data/flea-omadesign/ui.stamp"
rc=0
run_sb "$sb/data/flea-omadesign/plugin/scripts/refresh.sh" --force >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]]
[[ "$(<"$sb_sentinel")" == "SB_UNTOUCHED" ]]
rm -f -- "$sb/data/flea-omadesign/ui.stamp"
run_sb "$sb/data/flea-omadesign/plugin/scripts/refresh.sh" --force >/dev/null 2>&1

# scripts/flea notification stamp refuses symlinked notified.stamp and writes atomically when regular.
cat > "$sb/shims/notify-send" <<'EOF'
#!/usr/bin/env bash
printf 'notify-send %s\n' "$*" >> "$TEST_SB/notify.log"
exit 0
EOF
chmod 0755 "$sb/shims/notify-send"
ln -s "$sb_sentinel" "$sb/data/flea-omadesign/notified.stamp"
ln -s "$sb/sys/flea" "$sb/sys/flea-symlink"
: > "$sb/notify.log"
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY
  export DISPLAY=":99"
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea-symlink" FLEA_PACKAGE_UI="$broken_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/home/.local/bin/flea" 2>/dev/null
)
[[ -L "$sb/data/flea-omadesign/notified.stamp" ]]
[[ "$(<"$sb_sentinel")" == "SB_UNTOUCHED" ]]
grep -Fq 'Omadesign preview adapter needs update' "$sb/notify.log"
rm -f -- "$sb/data/flea-omadesign/notified.stamp"
(
  unset FLEA_BIN FLEA_UI OMA_PREVIEW_BIN WAYLAND_DISPLAY
  export DISPLAY=":99"
  export HOME="$sb/home" XDG_DATA_HOME="$sb/data" XDG_CONFIG_HOME="$sb/config" XDG_CACHE_HOME="$sb/cache"
  export FLEA_SYSTEM_BIN="$sb/sys/flea-symlink" FLEA_PACKAGE_UI="$broken_ui" TEST_SB="$sb"
  export PATH="$sb/shims:$PATH"
  "$sb/home/.local/bin/flea" 2>/dev/null
)
[[ -f "$sb/data/flea-omadesign/notified.stamp" && ! -L "$sb/data/flea-omadesign/notified.stamp" ]]
[[ "$(<"$sb/data/flea-omadesign/notified.stamp")" == "$(stat -L -c '%Y:%s' -- "$sb/sys/flea")" ]]
[[ -z "$(find "$sb/data/flea-omadesign" -name '.notified.stamp.*' -print)" ]]
rm -f "$sb/sys/flea-symlink" "$sb/shims/notify-send"

# uninstall.sh refuses dangling .git symlink inside $state and cleans leftover mktemp artifacts.
ln -s "/nonexistent/git-dir" "$sb/data/flea-omadesign/.git"
rc=0
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]]
rm -f -- "$sb/data/flea-omadesign/.git"
touch "$sb/data/flea-omadesign/.ui.stamp.leftover" "$sb/data/flea-omadesign/.node.path.leftover" "$sb/data/flea-omadesign/.notified.stamp.leftover"
mkdir -p "$sb/data/flea-omadesign/.ui.link.leftover" "$sb/data/flea-omadesign/.plugin.link.leftover"
run_sb "$root/scripts/uninstall.sh" >/dev/null 2>&1
[[ ! -e "$sb/data/flea-omadesign" ]]
echo 'install.sh, refresh.sh, scripts/flea, and uninstall.sh lifecycle tests passed.'

echo '=== 7. portal.c strict compile & mock D-Bus test suite ==='
if command -v cc >/dev/null 2>&1 && command -v pkg-config >/dev/null 2>&1 && pkg-config --exists gio-2.0; then
  portal_bin="$tmp/portal"
  # shellcheck disable=SC2046
  cc -Wall -Wextra -Werror "$root/tests/portal.c" $(pkg-config --cflags --libs gio-2.0) -o "$portal_bin"

  # Bad args -> exit 2.
  rc=0; "$portal_bin" 2>/dev/null || rc=$?; [[ "$rc" -eq 2 ]]
  rc=0; "$portal_bin" a b c 2>/dev/null || rc=$?; [[ "$rc" -eq 2 ]]

  if command -v dbus-run-session >/dev/null 2>&1 && python3 -I -B -c 'import gi; gi.require_version("Gio", "2.0"); from gi.repository import Gio, GLib' 2>/dev/null; then
    dbus-run-session -- python3 -I -B - "$portal_bin" <<'PY'
import os, subprocess, sys, threading
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib

portal_bin = sys.argv[1]

IFACE_XML = """
<node>
  <interface name="org.freedesktop.portal.FileChooser">
    <method name="OpenFile">
      <arg type="s" name="parent_window" direction="in"/>
      <arg type="s" name="title" direction="in"/>
      <arg type="a{sv}" name="options" direction="in"/>
      <arg type="o" name="handle" direction="out"/>
    </method>
  </interface>
</node>
"""

mode = {"current": "race"}

def sanitize(sender):
    return sender.lstrip(":").replace(".", "_")

def on_method_call(conn, sender, obj_path, iface, method, params, invocation):
    _, _, opts = params.unpack()
    token = opts["handle_token"]
    expected = f"/org/freedesktop/portal/desktop/request/{sanitize(sender)}/{token}"
    m = mode["current"]

    def emit(path, code, uris):
        res = {"uris": GLib.Variant("as", uris)} if uris is not None else {}
        conn.emit_signal(
            sender, path, "org.freedesktop.portal.Request", "Response",
            GLib.Variant("(ua{sv})", (code, res))
        )

    if m == "race":
        # Emit Response BEFORE returning OpenFile handle (proves subscribe-before-call).
        emit(expected, 0, ["file:///tmp/Motion%20%26%20logo.oma"])
        invocation.return_value(GLib.Variant("(o)", (expected,)))
    elif m == "fallback":
        alt = f"/org/freedesktop/portal/desktop/request/alt/{token}"
        invocation.return_value(GLib.Variant("(o)", (alt,)))
        GLib.timeout_add(50, lambda: (emit(alt, 0, ["file:///tmp/chosen.oma"]), False)[1])
    elif m == "empty":
        invocation.return_value(GLib.Variant("(o)", (expected,)))
        GLib.timeout_add(20, lambda: (emit(expected, 0, []), False)[1])
    elif m == "cancel":
        invocation.return_value(GLib.Variant("(o)", (expected,)))
        GLib.timeout_add(20, lambda: (emit(expected, 1, []), False)[1])
    elif m == "error":
        invocation.return_value(GLib.Variant("(o)", (expected,)))
        GLib.timeout_add(20, lambda: (emit(expected, 2, []), False)[1])
    elif m == "timeout":
        invocation.return_value(GLib.Variant("(o)", (expected,)))

loop = GLib.MainLoop()
ready = threading.Event()
node = Gio.DBusNodeInfo.new_for_xml(IFACE_XML)

def on_name_acquired(conn, _name):
    conn.register_object("/org/freedesktop/portal/desktop", node.interfaces[0], on_method_call, None, None)
    ready.set()

owner_id = Gio.bus_own_name(
    Gio.BusType.SESSION, "org.freedesktop.portal.Desktop",
    Gio.BusNameOwnerFlags.NONE, None, on_name_acquired, None
)

failures = []

def run_cases():
    try:
        assert ready.wait(5), "mock portal failed to acquire D-Bus name"
        # 1a. Early signal race + 2-arg happy path (no expected filter)
        mode["current"] = "race"
        assert subprocess.run([portal_bin, "/tmp"], check=False).returncode == 0
        # 1b. Early signal race + exact URI match
        assert subprocess.run([portal_bin, "/tmp", "file:///tmp/Motion%20%26%20logo.oma"], check=False).returncode == 0
        # 2. Early signal race + URI mismatch -> non-zero
        assert subprocess.run([portal_bin, "/tmp", "file:///tmp/other.oma"], check=False).returncode != 0
        # 3. Fallback different request path + suffix match
        mode["current"] = "fallback"
        assert subprocess.run([portal_bin, "/tmp", "chosen.oma"], check=False).returncode == 0
        # 4. Response 0 with empty uris -> non-zero
        mode["current"] = "empty"
        assert subprocess.run([portal_bin, "/tmp"], check=False).returncode != 0
        # 5. Cancel (code 1) -> non-zero
        mode["current"] = "cancel"
        assert subprocess.run([portal_bin, "/tmp"], check=False).returncode != 0
        # 6. Error (code 2) -> non-zero
        mode["current"] = "error"
        assert subprocess.run([portal_bin, "/tmp"], check=False).returncode != 0
        # 7. Timeout (1s) -> non-zero
        mode["current"] = "timeout"
        env = dict(os.environ, PORTAL_TIMEOUT_SECONDS="1")
        assert subprocess.run([portal_bin, "/tmp"], env=env, check=False).returncode != 0
    except BaseException as exc:
        failures.append(exc)
    finally:
        GLib.idle_add(loop.quit)

t = threading.Thread(target=run_cases, daemon=True)
t.start()
loop.run()
t.join()
Gio.bus_unown_name(owner_id)
if failures:
    raise failures[0]
print("portal.c mock D-Bus tests passed.")
PY
  fi
fi

echo '=== 8. scripts/ci-local.sh & scripts/build.sh headless regression checks ==='
ci_home="$tmp/ci-home"
ci_repo="$ci_home/ci-repo"
ci_shims="$tmp/ci-shims"
mkdir -p "$ci_home/.cache" "$ci_repo/tests" "$ci_shims"

# Capture real user tools before isolating HOME inside $tmp.
real_gitleaks=""
if command -v gitleaks >/dev/null 2>&1; then
  real_gitleaks="$(command -v gitleaks)"
elif [[ -n "${HOME:-}" && -x "${HOME}/.local/bin/gitleaks" ]]; then
  real_gitleaks="${HOME}/.local/bin/gitleaks"
fi

real_rustfmt=""
if command -v rustfmt >/dev/null 2>&1 && rustfmt --version >/dev/null 2>&1; then
  real_rustfmt="$(command -v rustfmt)"
elif [[ -n "${HOME:-}" && -x "${HOME}/.cargo/bin/rustfmt" ]] && "${HOME}/.cargo/bin/rustfmt" --version >/dev/null 2>&1; then
  real_rustfmt="${HOME}/.cargo/bin/rustfmt"
fi

ci_test_path="$(dirname -- "$node_bin"):$PATH"
if [[ -n "$real_rustfmt" ]]; then
  ci_test_path="$(dirname -- "$real_rustfmt"):$ci_test_path"
fi
if [[ -n "$real_gitleaks" ]]; then
  ci_test_path="$(dirname -- "$real_gitleaks"):$ci_test_path"
else
  # Standalone host without gitleaks: shim answers version and fails loudly (99) if a scan runs.
  cat > "$ci_shims/gitleaks" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "version" ]]; then
  echo "0.0.0-shim"
  exit 0
fi
exit 99
EOF
  chmod 0755 "$ci_shims/gitleaks"
  ci_test_path="$ci_shims:$ci_test_path"
fi

# Populate an isolated non-git fixture repo with a 2-line stub tests/offline.sh (zero recursion).
cp -R -- "$root/scripts" "$ci_repo/scripts"
cp -R -- "$root/ui" "$ci_repo/ui"
cp -R -- "$root/renderer" "$ci_repo/renderer"
cp -R -- "$root/packaging" "$ci_repo/packaging"
cp -R -- "$root/docs" "$ci_repo/docs"
cp -- "$root/README.md" "$root/LICENSE" "$root/.gitignore" "$ci_repo/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$ci_repo/tests/offline.sh"
chmod 0755 "$ci_repo/tests/offline.sh"
printf 'export const ok = true;\n' > "$ci_repo/tests/stub.mjs"

run_ci_clean() {
  (
    unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
      FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
      GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
    export HOME="$ci_home"
    export PATH="$ci_test_path"
    "$@"
  )
}

# 8a. --help exits 0 (even with invalid FLEET_CI_STRICT) and documents usage & --strict.
run_ci_clean bash -- "$root/scripts/ci-local.sh" --help >"$tmp/ci-help.out" 2>"$tmp/ci-help.err"
grep -Fq 'Usage:' "$tmp/ci-help.out"
grep -Fq -- '--strict' "$tmp/ci-help.out"
run_ci_clean env FLEET_CI_STRICT=invalid bash -- "$root/scripts/ci-local.sh" --help >/dev/null 2>&1

# 8b. Unknown option exits 2 with usage error.
rc=0
run_ci_clean bash -- "$root/scripts/ci-local.sh" --definitely-unknown-opt >"$tmp/ci-unk.out" 2>"$tmp/ci-unk.err" || rc=$?
[[ "$rc" -eq 2 ]]
grep -Fq 'Unknown option' "$tmp/ci-unk.err"

# 8c. Invalid FLEET_CI_STRICT and FLEET_CI_SKIP_GITLEAKS=1 fail closed (exit 1).
rc=0
run_ci_clean env FLEET_CI_STRICT=invalid bash -- "$root/scripts/ci-local.sh" 2>"$tmp/ci-strict-bad.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'FLEET_CI_STRICT' "$tmp/ci-strict-bad.err"

rc=0
run_ci_clean env FLEET_CI_SKIP_GITLEAKS=1 bash -- "$root/scripts/ci-local.sh" 2>"$tmp/ci-skip-gl.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'FLEET_CI_SKIP_GITLEAKS' "$tmp/ci-skip-gl.err"

# 8d. Missing gitleaks fails closed even with isolated empty HOME + allowlisted PATH.
no_gl_home="$tmp/no-gl-home"
no_gl_bin="$tmp/no-gl-bin"
mkdir -p "$no_gl_home/.cache" "$no_gl_bin"
ln -s "$node_bin" "$no_gl_bin/node"
for tool in bash git jq flock python3 dirname basename mktemp mkdir rm find env sort chmod cat tr sed grep; do
  tool_path="$(command -v "$tool" 2>/dev/null || true)"
  if [[ -n "$tool_path" ]]; then
    ln -s "$tool_path" "$no_gl_bin/$tool"
  fi
done
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$no_gl_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$no_gl_bin/bash" -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-nogl.out" 2>"$tmp/ci-nogl.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'Required tool not found on PATH: gitleaks' "$tmp/ci-nogl.err"

# 8e. Injected root .gitleaksignore & nested docs/.gitleaks.toml fail closed.
: > "$ci_repo/.gitleaksignore"
rc=0
run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-ig.out" 2>"$tmp/ci-ig.err" || rc=$?
rm -f -- "$ci_repo/.gitleaksignore"
[[ "$rc" -eq 1 ]]
grep -Fq '.gitleaksignore' "$tmp/ci-ig.err"

: > "$ci_repo/docs/.gitleaks.toml"
rc=0
run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-toml.out" 2>"$tmp/ci-toml.err" || rc=$?
rm -f -- "$ci_repo/docs/.gitleaks.toml"
[[ "$rc" -eq 1 ]]
grep -Fq '.gitleaks.toml' "$tmp/ci-toml.err"

# 8f. Escaping symlink inside docs/ and top-level .build symlink fail closed.
ln -s /etc/hostname "$ci_repo/docs/escape.txt"
rc=0
run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-sym1.out" 2>"$tmp/ci-sym1.err" || rc=$?
rm -f -- "$ci_repo/docs/escape.txt"
[[ "$rc" -eq 1 ]]
grep -Fq 'Symlinks are forbidden' "$tmp/ci-sym1.err"

ln -s /tmp "$ci_repo/.build"
rc=0
run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-sym2.out" 2>"$tmp/ci-sym2.err" || rc=$?
rm -f -- "$ci_repo/.build"
[[ "$rc" -eq 1 ]]
grep -Fq 'Symlinks are forbidden' "$tmp/ci-sym2.err"

# 8g. Symlinked FLEET_CI_REPO_DIR (with and without trailing slash) fails closed.
ln -s "$ci_repo" "$tmp/ci-repo-link"
for bad_repo in "$tmp/ci-repo-link" "$tmp/ci-repo-link/"; do
  rc=0
  run_ci_clean env FLEET_CI_REPO_DIR="$bad_repo" bash -- "$ci_repo/scripts/ci-local.sh" 2>"$tmp/ci-repolink.err" || rc=$?
  [[ "$rc" -eq 1 ]]
  grep -Fq 'symlink' "$tmp/ci-repolink.err"
done

# 8h. Symlinked TMPDIR (direct, trailing slash, and ancestor symlink) & TMPDIR inside REPO_DIR fail closed.
mkdir -p "$ci_home/real-tmp/sub"
ln -s "$ci_home/real-tmp" "$ci_home/sym-tmp"
for bad_tmp in "$ci_home/sym-tmp" "$ci_home/sym-tmp/" "$ci_home/sym-tmp/sub"; do
  rc=0
  run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" TMPDIR="$bad_tmp" bash -- "$ci_repo/scripts/ci-local.sh" 2>"$tmp/ci-badtmp.err" || rc=$?
  [[ "$rc" -eq 1 ]]
  grep -Fq 'symlink' "$tmp/ci-badtmp.err"
done

rc=0
run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" TMPDIR="$ci_repo/docs" bash -- "$ci_repo/scripts/ci-local.sh" 2>"$tmp/ci-intmp.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'Refusing TMPDIR inside repository directory' "$tmp/ci-intmp.err"

# 8i. End-to-end clean pass + runtime-assembled synthetic secret rejection when real gitleaks is installed.
if [[ -n "$real_gitleaks" ]]; then
  run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-clean.out" 2>"$tmp/ci-clean.err"
  grep -Fq '[ci-local] ALL STAGES PASSED' "$tmp/ci-clean.out"

  p1="ghp"; p2="a1B2c3D4e5F6"; p3="g7H8i9J0k1L2"; p4="m3N4o5P6q7R8"
  printf 'synthetic_test_token=%s_%s%s%s\n' "$p1" "$p2" "$p3" "$p4" > "$ci_repo/docs/synthetic-leak.txt"
  rc=0
  run_ci_clean env FLEET_CI_REPO_DIR="$ci_repo" bash -- "$ci_repo/scripts/ci-local.sh" >"$tmp/ci-leak.out" 2>"$tmp/ci-leak.err" || rc=$?
  rm -f -- "$ci_repo/docs/synthetic-leak.txt"
  [[ "$rc" -ne 0 ]]
fi

# 8j. scripts/build.sh static pin/guard sanity + isolated runtime preflight checks (zero network/Cargo).
grep -Fqx 'OMADESIGN_REPO="https://github.com/HurleyUS/omadesign.git"' "$root/scripts/build.sh"
grep -Fqx 'OMADESIGN_TAG="v0.6.3"' "$root/scripts/build.sh"
grep -Fqx 'OMADESIGN_COMMIT="5f3958b3b088ec8168ec6b5e77aa97d7e19be7ef"' "$root/scripts/build.sh"
grep -Fqx 'CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}"' "$root/scripts/build.sh"
grep -Fq "trap cleanup EXIT" "$root/scripts/build.sh"
grep -Fq "trap 'on_signal 130' INT" "$root/scripts/build.sh"
grep -Fq "trap 'on_signal 143' TERM" "$root/scripts/build.sh"
grep -Fq "trap 'on_signal 129' HUP" "$root/scripts/build.sh"

build_repo="$tmp/build-check"
build_stubs="$tmp/build-stubs"
mkdir -p "$build_repo/scripts" "$build_stubs"
cp -- "$root/scripts/build.sh" "$build_repo/scripts/build.sh"
chmod 0755 "$build_repo/scripts/build.sh"
cp -R -- "$root/renderer" "$build_repo/renderer"
for stub in git cargo; do
  printf '#!/usr/bin/env bash\nexit 99\n' > "$build_stubs/$stub"
  chmod 0755 "$build_stubs/$stub"
done

run_build_clean() {
  (
    unset CARGO_BUILD_JOBS CARGO_HOME CARGO_TARGET_DIR TMPDIR TMP TEMP
    export PATH="$build_stubs:$PATH"
    "$@"
  )
}

for bad_jobs in 0 abc -1; do
  rc=0
  run_build_clean env CARGO_BUILD_JOBS="$bad_jobs" bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-jobs.err" || rc=$?
  [[ "$rc" -eq 1 ]]
  grep -Fq 'CARGO_BUILD_JOBS' "$tmp/build-jobs.err"
done

mkdir -p "$tmp/build-outside"

ln -s "$tmp/build-outside" "$build_repo/.build"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-sym1.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing symlinked path' "$tmp/build-sym1.err"

ln -s "$tmp/build-outside" "$build_repo/artifacts"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-sym2.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing symlinked path' "$tmp/build-sym2.err"

mkdir -p "$build_repo/artifacts"
ln -s "$tmp/build-outside" "$build_repo/artifacts/tmp"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-sym3.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing symlinked path' "$tmp/build-sym3.err"

mkdir -p "$build_repo/.build"
ln -s "$tmp/build-outside" "$build_repo/.build/omadesign"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-sym4.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing symlinked path' "$tmp/build-sym4.err"

mkdir -p "$build_repo/.build"
ln -s "$tmp/build-outside" "$build_repo/.build/target"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-sym5.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing symlinked path' "$tmp/build-sym5.err"

mkdir -p "$build_repo/.build"
: > "$build_repo/.build/cargo-home"
rc=0
run_build_clean bash -- "$build_repo/scripts/build.sh" 2>"$tmp/build-ch.err" || rc=$?
rm -rf -- "$build_repo/.build" "$build_repo/artifacts"
[[ "$rc" -eq 1 ]]
grep -Fq 'refusing non-directory path' "$tmp/build-ch.err"

# 8k. Deferred optional probes (ecc92cb): Stage 1 (symlink) & Stage 2 (.gitleaksignore) fail fast
#     under --strict BEFORE optional probes run (poison rustfmt shim must never execute).
probe_bin="$tmp/ci-probe-bin"
mkdir -p "$probe_bin"
ln -s "$node_bin" "$probe_bin/node"
if [[ -n "$real_gitleaks" ]]; then
  ln -s "$real_gitleaks" "$probe_bin/gitleaks"
else
  ln -s "$ci_shims/gitleaks" "$probe_bin/gitleaks"
fi
for tool in bash git jq flock python3 dirname basename mktemp mkdir rm find env sort chmod cat tr sed grep; do
  tool_path="$(command -v "$tool" 2>/dev/null || true)"
  if [[ -n "$tool_path" ]]; then
    ln -s "$tool_path" "$probe_bin/$tool"
  fi
done
cat > "$probe_bin/rustfmt" <<EOF
#!/usr/bin/env bash
echo PROBED >> "$tmp/rustfmt-probed.log"
exit 1
EOF
chmod 0755 "$probe_bin/rustfmt"

: > "$tmp/rustfmt-probed.log"
ln -s /etc/hostname "$ci_repo/docs/failfast-sym.txt"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$probe_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$probe_bin/bash" -- "$ci_repo/scripts/ci-local.sh" --strict
) >"$tmp/ci-ff1.out" 2>"$tmp/ci-ff1.err" || rc=$?
rm -f -- "$ci_repo/docs/failfast-sym.txt"
[[ "$rc" -eq 1 ]]
grep -Fq 'Symlinks are forbidden' "$tmp/ci-ff1.err"
[[ ! -s "$tmp/rustfmt-probed.log" ]]

: > "$tmp/rustfmt-probed.log"
: > "$ci_repo/.gitleaksignore"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$probe_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$probe_bin/bash" -- "$ci_repo/scripts/ci-local.sh" --strict
) >"$tmp/ci-ff2.out" 2>"$tmp/ci-ff2.err" || rc=$?
rm -f -- "$ci_repo/.gitleaksignore"
[[ "$rc" -eq 1 ]]
grep -Fq '.gitleaksignore' "$tmp/ci-ff2.err"
[[ ! -s "$tmp/rustfmt-probed.log" ]]

# 8l. After Stage 1 & Stage 2 pass on a clean repo, --strict / FLEET_CI_STRICT=1 fails closed
#     when an optional tool is broken (rustfmt shim exiting 1) or missing (xmllint absent).
: > "$tmp/rustfmt-probed.log"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$probe_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$probe_bin/bash" -- "$ci_repo/scripts/ci-local.sh" --strict
) >"$tmp/ci-strict-rf.out" 2>"$tmp/ci-strict-rf.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'gitleaks override preflight OK' "$tmp/ci-strict-rf.out"
grep -Fq 'Missing optional CI dependency (renderer/ formatting check) under --strict: rustfmt' "$tmp/ci-strict-rf.err"
[[ -s "$tmp/rustfmt-probed.log" ]]

cat > "$probe_bin/rustfmt" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "rustfmt 1.8.0-stub"
  exit 0
fi
exit 0
EOF
chmod 0755 "$probe_bin/rustfmt"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$probe_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  export FLEET_CI_STRICT=1
  "$probe_bin/bash" -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-strict-xml.out" 2>"$tmp/ci-strict-xml.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'gitleaks override preflight OK' "$tmp/ci-strict-xml.out"
grep -Fq 'Missing optional CI dependency (tests/offline.sh) under --strict: xmllint' "$tmp/ci-strict-xml.err"

# 8m. Exported bash functions (gitleaks, env, find) are scrubbed at startup and cannot bypass checks.
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$no_gl_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  gitleaks() { return 0; }
  export -f gitleaks
  "$no_gl_bin/bash" -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-fn-spoof.out" 2>"$tmp/ci-fn-spoof.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'Required tool not found on PATH: gitleaks' "$tmp/ci-fn-spoof.err"

ln -s /etc/hostname "$ci_repo/docs/fn-spoof-sym.txt"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$ci_home"
  export PATH="$ci_test_path"
  export FLEET_CI_REPO_DIR="$ci_repo"
  find() { return 0; }
  env() { return 0; }
  export -f find env
  bash -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-fn-find.out" 2>"$tmp/ci-fn-find.err" || rc=$?
rm -f -- "$ci_repo/docs/fn-spoof-sym.txt"
[[ "$rc" -eq 1 ]]
grep -Fq 'Symlinks are forbidden' "$tmp/ci-fn-find.err"

# 8n. Non-executable (0644) binaries on PATH are rejected by resolve_exec (required and --strict optional).
noexec_gl_bin="$tmp/ci-noexec-gl-bin"
mkdir -p "$noexec_gl_bin"
cp -P "$no_gl_bin/"* "$noexec_gl_bin/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$noexec_gl_bin/gitleaks"
chmod 0644 "$noexec_gl_bin/gitleaks"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$noexec_gl_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$noexec_gl_bin/bash" -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-noexec-gl.out" 2>"$tmp/ci-noexec-gl.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'Required tool not found on PATH: gitleaks' "$tmp/ci-noexec-gl.err"

printf '#!/usr/bin/env bash\nexit 0\n' > "$probe_bin/xmllint"
chmod 0644 "$probe_bin/xmllint"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$probe_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$probe_bin/bash" -- "$ci_repo/scripts/ci-local.sh" --strict
) >"$tmp/ci-noexec-xml.out" 2>"$tmp/ci-noexec-xml.err" || rc=$?
rm -f -- "$probe_bin/xmllint"
[[ "$rc" -eq 1 ]]
grep -Fq 'Missing optional CI dependency (tests/offline.sh) under --strict: xmllint' "$tmp/ci-noexec-xml.err"

# 8o. Relative HOME fails closed and cannot prepend ./.local/bin in bootstrap_path.
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="."
  export PATH="$ci_test_path"
  export FLEET_CI_REPO_DIR="$ci_repo"
  bash -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-relhome.out" 2>"$tmp/ci-relhome.err" || rc=$?
[[ "$rc" -eq 1 ]]
grep -Fq 'HOME must be an absolute path' "$tmp/ci-relhome.err"

# 8p. Broken node shim fails closed in Stage 3 (syntax checks) rather than silently passing.
bad_node_bin="$tmp/ci-bad-node-bin"
mkdir -p "$bad_node_bin"
cp -P "$probe_bin/"* "$bad_node_bin/"
rm -f "$bad_node_bin/node" "$bad_node_bin/rustfmt"
printf '#!/usr/bin/env bash\nexit 42\n' > "$bad_node_bin/node"
chmod 0755 "$bad_node_bin/node"
rc=0
(
  unset TMPDIR TMP TEMP FLEET_CI_REPO_DIR FLEET_CI_STRICT FLEET_CI_SKIP_GITLEAKS \
    FLEET_CI_TEMP_CLONE _FLEA_OMADESIGN_CI_ACTIVE_REPO \
    GITLEAKS_CONFIG GITLEAKS_CONFIG_TOML
  export HOME="$no_gl_home"
  export PATH="$bad_node_bin"
  export FLEET_CI_REPO_DIR="$ci_repo"
  "$bad_node_bin/bash" -- "$ci_repo/scripts/ci-local.sh"
) >"$tmp/ci-badnode.out" 2>"$tmp/ci-badnode.err" || rc=$?
[[ "$rc" -eq 42 ]]
grep -Fq '=== [ci-local] syntax checks (scripts/ and tests/) ===' "$tmp/ci-badnode.out"

# 8q-8t. Adversarial fleet-ci cdd632c parity regressions:
#        pre-set POSIXLY_CORRECT BASH_FUNC_* scrub (incl. exec), hostile
#        SHELLOPTS/BASHOPTS/TMOUT/IFS/GLOBIGNORE/FUNCNEST, Bash 5.3 open-FD
#        preserving unset BASH_XTRACEFD (2 & 1), closed stdin + SHELLOPTS=errexit,
#        /usr/bin/env -0 residual smuggling guard, dynamic/archive env scrub,
#        zero FD leaks, and hoisted colon/CR/LF/relative-PATH bootstrap_path() guard.
sec6_dir="$tmp/ci-sec6"
sec6_probe_cwd="$sec6_dir/probe-cwd"
sec6_colon_left="$sec6_dir/colon-left"
sec6_colon_right="$sec6_dir/colon-right"
sec6_colon_home="${sec6_colon_left}:${sec6_colon_right}"
sec6_hijack_log="$sec6_dir/hijack.log"
sec6_probe_ran="$sec6_dir/stage5-probe.ran"
sec6_out="$sec6_dir/out"
sec6_err="$sec6_dir/err"
sec6_allow_all_cfg="$sec6_dir/allow-all.toml"
mkdir -p -m 700 -- "$sec6_dir" "$sec6_probe_cwd" "$sec6_colon_left" \
  "$sec6_colon_right/.local/bin" "$sec6_colon_home/.local/bin" "$sec6_colon_home/.cache"
: > "$sec6_probe_cwd/a1b"
cat > "$sec6_allow_all_cfg" <<'EOF'
title = "allow-all-poison"
[allowlist]
regexes = ['.*']
paths = ['.*']
EOF

real_bash="${BASH:-$(command -v bash)}"
real_python3="$(command -v python3)"

# Usage: run_ci_hostile <mode:full|full_closed_stdin|smuggle_one|smuggle_empty|posix_valid|clean_env> <cwd> [KEY=VAL ...] -- <cmd> [args...]
run_ci_hostile() {
  local mode="$1" cwd="$2"
  shift 2
  rm -f -- "$sec6_hijack_log"
  "$real_python3" -I -B - "$mode" "$cwd" "$sec6_hijack_log" "$sec6_allow_all_cfg" "$@" <<'PY'
import os
import shutil
import subprocess
import sys

mode, cwd, hijack_log, allow_all_cfg = sys.argv[1:5]
rest = sys.argv[5:]
if "--" not in rest:
    sys.stderr.write("run_ci_hostile internal error: missing '--'\n")
    sys.exit(2)
sep = rest.index("--")
extra_kvs = rest[:sep]
cmd = rest[sep + 1 :]

printf_bin = shutil.which("printf") or "/usr/bin/printf"

def sh_single_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"

def make_func_body(name):
    q_name = sh_single_quote(name)
    q_log = sh_single_quote(hijack_log)
    q_pf = sh_single_quote(printf_bin)
    return (
        f"() {{ {q_pf} 'HIJACK_%s\\n' {q_name} >> {q_log}; "
        f"{q_pf} 'HIJACK_%s\\n' {q_name} >&2; return 0; }}"
    )

env = {}
close_stdin = False
if mode == "clean_env":
    pass
else:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", "/"),
        "LANG": os.environ.get("LANG", "C.UTF-8"),
    }

if mode in ("full", "full_closed_stdin"):
    shadow_names = [
        "set", "unset", "builtin", "command", "compgen", "read", "true", ":",
        "shopt", "export", "exec", "printf", "exit", "wait", "env", "find",
        "bash", "git", "python3", "node", "jq", "flock", "rustfmt", "gitleaks",
        "cat", "dirname", "type", "mktemp",
        "-f", "--", "-e", "-v", "a:b", "a*b",
    ]
    for name in shadow_names:
        env[f"BASH_FUNC_{name}%%"] = make_func_body(name)
    if mode == "full_closed_stdin":
        env["SHELLOPTS"] = "errexit:allexport:noclobber:noglob:keyword"
        close_stdin = True
    else:
        env["SHELLOPTS"] = "allexport:noclobber:noglob:keyword"
    env["BASHOPTS"] = "nocasematch:localvar_inherit:cdable_vars:nullglob:varredir_close"
    env["TMOUT"] = "1"
    env["IFS"] = "a:e:"
    env["GLOBIGNORE"] = "*"
    env["FUNCNEST"] = "2"
    env["BASH_COMPAT"] = "4.2"
    env["BASH_XTRACEFD"] = "2"
    env["PS4"] = "HOSTILE_PS4+"
    env["CDPATH"] = "/tmp:/"
    env["BASH_ENV"] = "/nonexistent/poison-bash-env"
    env["ENV"] = "/nonexistent/poison-env"
    env["TAR_OPTIONS"] = "--checkpoint=1 --checkpoint-action=exec=false"
    env["UNZIP"] = "-Z"
    env["UNZIPOPT"] = "-Z"
    env["GZIP"] = "--invalid-hostile-gzip-opt"
    env["BZIP"] = "-9"
    env["BZIP2"] = "-9"
    env["XZ_OPT"] = "-9"
    env["XZ_DEFAULTS"] = "-9"
    env["SHELLCHECK_OPTS"] = "--severity=error"
    env["NODE_OPTIONS"] = "--max-old-space-size=99999 --require=/nonexistent/node-poison.js"
    env["NODE_PATH"] = "/nonexistent/poison-node-path"
    env["EXECIGNORE"] = "*"
    env["DISPLAY"] = ":99"
    env["WAYLAND_DISPLAY"] = "wayland-poison"
    env["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=/nonexistent"
    env["HYPRLAND_INSTANCE_SIGNATURE"] = "poison"
    env["SWAYSOCK"] = "/nonexistent"
    env["FLEA_BIN"] = "/nonexistent/flea"
    env["FLEA_UI"] = "/nonexistent/ui"
    env["FLEA_SYSTEM_BIN"] = "/nonexistent/sys-flea"
    env["FLEA_PACKAGE_UI"] = "/nonexistent/pkg-ui"
    env["OMA_PREVIEW_BIN"] = "/nonexistent/oma-preview"
    env["TEST_BUS_EXIT"] = "99"
    env["TEST_HYPR_FAIL_EVAL"] = "1"
    env["TEST_FT_DIR"] = "/nonexistent"
    env["TEST_SB"] = "/nonexistent"
    env["PORTAL_TIMEOUT_SECONDS"] = "1"
    env["GIT_DIR"] = "/nonexistent/git"
    env["GIT_WORK_TREE"] = "/nonexistent/wt"
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "core.fsmonitor"
    env["GIT_CONFIG_VALUE_0"] = "false"
    env["GIT_CUSTOM_POISON"] = "1"
    env["GITLEAKS_CONFIG"] = allow_all_cfg
    env["GITLEAKS_CONFIG_TOML"] = allow_all_cfg
    env["GITLEAKS_CUSTOM_POISON"] = "1"
    env["PYTHONPATH"] = "/nonexistent/pypath"
    env["PYTHONSTARTUP"] = "/nonexistent/pystartup"
    env["PYTHONHASHSEED"] = "invalid"
    env["PYTHONINSPECT"] = "1"
    env["PYTHONCUSTOM_POISON"] = "1"
    env["_fleet_ci_fd0"] = "99"
    env["_fleet_ci_fd1"] = "99"
    env["_fleet_ci_fd2"] = "99"
elif mode == "smuggle_one":
    env["POSIXLY_CORRECT"] = "1"
    env["BASH_FUNC_my-cmd%%"] = make_func_body("my-cmd")
elif mode == "smuggle_empty":
    env["POSIXLY_CORRECT"] = ""
    env["BASH_FUNC_my-cmd%%"] = make_func_body("my-cmd")
elif mode == "posix_valid":
    env["POSIXLY_CORRECT"] = "1"
    for name in (
        "builtin", "command", "compgen", "read", "true", "shopt", "env",
        "find", "git", "python3", "node", "jq", "flock", "rustfmt",
        "gitleaks", "cat", "dirname", "type", "mktemp",
    ):
        env[f"BASH_FUNC_{name}%%"] = make_func_body(name)
elif mode == "clean_env":
    pass
else:
    sys.stderr.write(f"run_ci_hostile internal error: unknown mode {mode!r}\n")
    sys.exit(2)

for kv in extra_kvs:
    k, v = kv.split("=", 1)
    env[k] = v

def _close_fd0():
    try:
        os.close(0)
    except OSError:
        pass

if close_stdin:
    proc = subprocess.run(cmd, cwd=cwd, env=env, close_fds=True, preexec_fn=_close_fd0)
else:
    proc = subprocess.run(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, close_fds=True)
sys.exit(proc.returncode)
PY
}

assert_no_sec6_hijack() {
  if [[ -s "$sec6_hijack_log" ]]; then
    printf 'FAIL [Suite 8]: hostile BASH_FUNC_* executed! hijack_log=%s\n' "$(cat -- "$sec6_hijack_log")" >&2
    exit 1
  fi
}

# 8q. Positive control: confirm simultaneous BASH_FUNC_* shadows (incl. exec), hostile
#     SHELLOPTS/BASHOPTS/env vars, and (on Bash >= 5.3) bare unset BASH_XTRACEFD FD drop.
rc=0
run_ci_hostile full "$sec6_probe_cwd" -- "$real_bash" -c '
  set -e
  unset -f gitleaks
  builtin true
  command true
  compgen -A function
  shopt -q nocasematch
  exec /bin/false
  gitleaks_rc=0
  gitleaks || gitleaks_rc=$?
  find /tmp
  env
  /usr/bin/printf "GL_RC:%d\n" "$gitleaks_rc"
  /usr/bin/printf "OPTS:%s\n" "$-"
  /usr/bin/printf "TMOUT:%s\n" "$TMOUT"
  /usr/bin/printf "GLOBIGNORE:%s\n" "$GLOBIGNORE"
  /usr/bin/printf "FUNCNEST:%s\n" "$FUNCNEST"
  /usr/bin/printf "BASH_COMPAT:%s\n" "$BASH_COMPAT"
  /usr/bin/printf "BASH_XTRACEFD:%s\n" "$BASH_XTRACEFD"
  /usr/bin/printf "PS4:%s\n" "$PS4"
  /usr/bin/printf "TAR_OPTIONS:%s\n" "$TAR_OPTIONS"
  /usr/bin/printf "GZIP:%s\n" "$GZIP"
  /usr/bin/printf "NODE_OPTIONS:%s\n" "$NODE_OPTIONS"
  /usr/bin/printf "EXECIGNORE:%s\n" "$EXECIGNORE"
  POSIXLY_CORRECT=1
  unset -f -- unset builtin command compgen shopt
  set +o posix +o keyword
  if builtin shopt -q nocasematch; then /usr/bin/printf "NOCASEMATCH:on\n"; fi
  if builtin shopt -q localvar_inherit; then /usr/bin/printf "LOCALVAR_INHERIT:on\n"; fi
  if builtin shopt -q cdable_vars; then /usr/bin/printf "CDABLE_VARS:on\n"; fi
  if builtin shopt -q nullglob; then /usr/bin/printf "NULLGLOB:on\n"; fi
  if builtin shopt -q varredir_close; then /usr/bin/printf "VARREDIR_CLOSE:on\n"; fi
  /usr/bin/printf "FUNCS_START\n"
  builtin compgen -A function
  /usr/bin/printf "FUNCS_END\n"
' >"$sec6_out" 2>"$sec6_err" || rc=$?
[[ "$rc" -eq 0 ]]
! grep -Fq "error importing function definition" "$sec6_err"
[[ -s "$sec6_hijack_log" ]]
for expected_hit in \
  HIJACK_set HIJACK_unset HIJACK_builtin HIJACK_command HIJACK_compgen \
  HIJACK_shopt HIJACK_exec HIJACK_gitleaks HIJACK_find HIJACK_env; do
  grep -Fxq "$expected_hit" "$sec6_hijack_log"
done
grep -Fq "GL_RC:0" "$sec6_out"
grep -Fq "TMOUT:1" "$sec6_out"
grep -Fq "GLOBIGNORE:*" "$sec6_out"
grep -Fq "FUNCNEST:2" "$sec6_out"
grep -Fq "BASH_COMPAT:4.2" "$sec6_out"
grep -Fq "BASH_XTRACEFD:2" "$sec6_out"
grep -Fq "PS4:HOSTILE_PS4+" "$sec6_out"
grep -Fq "TAR_OPTIONS:--checkpoint=1 --checkpoint-action=exec=false" "$sec6_out"
grep -Fq "GZIP:--invalid-hostile-gzip-opt" "$sec6_out"
grep -Fq "NODE_OPTIONS:--max-old-space-size=99999 --require=/nonexistent/node-poison.js" "$sec6_out"
grep -Fq "EXECIGNORE:*" "$sec6_out"
grep -Fq "NOCASEMATCH:on" "$sec6_out"
grep -Fq "LOCALVAR_INHERIT:on" "$sec6_out"
grep -Fq "CDABLE_VARS:on" "$sec6_out"
grep -Fq "NULLGLOB:on" "$sec6_out"
grep -Fq "VARREDIR_CLOSE:on" "$sec6_out"
opts_line="$(grep -m1 '^OPTS:' "$sec6_out" || true)"
for flag_ch in a C f k; do
  [[ "$opts_line" == *"$flag_ch"* ]]
done
for expected_fn in set read true : export exec -f -- -e -v a:b 'a*b'; do
  grep -Fxq -- "$expected_fn" "$sec6_out"
done

if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
  rc=0
  env -i PATH="/usr/bin:/bin" BASH_XTRACEFD=2 \
    "$real_bash" -c 'builtin unset -v -- BASH_XTRACEFD; echo "OUT_OK"; echo "ERR_LOST" >&2' \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -ne 0 ]]
  grep -Fq "OUT_OK" "$sec6_out"
  [[ ! -s "$sec6_err" ]]

  rc=0
  env -i PATH="/usr/bin:/bin" BASH_XTRACEFD=1 \
    "$real_bash" -c 'builtin unset -v -- BASH_XTRACEFD; echo "ERR_OK" >&2; echo "OUT_LOST"' \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -ne 0 ]]
  grep -Fq "ERR_OK" "$sec6_err"
  [[ ! -s "$sec6_out" ]]
fi

# Install Stage 5 child-env & FD-leak probe into $ci_repo/tests/offline.sh across 8r, 8s, 8t;
# restore the 2-line stub after 8t.
cat > "$ci_repo/tests/offline.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "\$(compgen -A function || true)" ]]; then
  printf 'STAGE5_FUNC_LEAK:%s\n' "\$(compgen -A function | tr '\n' ',')" >&2
  exit 1
fi
for opt_ch in a C f k; do
  if [[ "\$-" == *"\$opt_ch"* ]]; then
    printf 'STAGE5_OPT_LEAK:%s (%s)\n' "\$opt_ch" "\$-" >&2
    exit 1
  fi
done
if [[ "\$IFS" != \$' \t\n' ]]; then
  printf 'STAGE5_IFS_LEAK\n' >&2
  exit 1
fi
for bad_shopt in nocasematch inherit_errexit localvar_inherit cdable_vars nullglob varredir_close; do
  if shopt -q "\$bad_shopt"; then
    printf 'STAGE5_SHOPT_LEAK:%s\n' "\$bad_shopt" >&2
    exit 1
  fi
done
"$real_python3" -I -B - <<'PY'
import fcntl
import os
import sys

banned = {
    "POSIXLY_CORRECT", "TMOUT", "SHELLOPTS", "BASHOPTS",
    "GLOBIGNORE", "FUNCNEST", "BASH_COMPAT", "BASH_XTRACEFD", "PS4",
    "CDPATH", "BASH_ENV", "ENV",
    "TAR_OPTIONS", "UNZIP", "UNZIPOPT", "GZIP", "BZIP", "BZIP2", "XZ_OPT", "XZ_DEFAULTS",
    "SHELLCHECK_OPTS", "NODE_PATH", "EXECIGNORE",
    "DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
    "HYPRLAND_INSTANCE_SIGNATURE", "SWAYSOCK",
    "FLEA_BIN", "FLEA_UI", "FLEA_SYSTEM_BIN", "FLEA_PACKAGE_UI", "OMA_PREVIEW_BIN",
    "TEST_BUS_EXIT", "TEST_HYPR_FAIL_EVAL", "TEST_FT_DIR", "TEST_SB", "PORTAL_TIMEOUT_SECONDS",
    "_fleet_ci_fd0", "_fleet_ci_fd1", "_fleet_ci_fd2",
}
bad = []
for k in os.environ:
    if k.startswith("BASH_FUNC_") or k in banned:
        bad.append(k)
    elif k.startswith("GIT_") or k.startswith("GITLEAKS_"):
        bad.append(k)
    elif k.startswith("PYTHON") and k != "PYTHONDONTWRITEBYTECODE":
        bad.append(k)
if bad:
    sys.stderr.write("STAGE5_ENV_LEAK:" + ",".join(sorted(bad)) + "\n")
    sys.exit(1)
if os.environ.get("PYTHONDONTWRITEBYTECODE") != "1":
    sys.stderr.write("STAGE5_PYTHONDONTWRITEBYTECODE_MISSING\n")
    sys.exit(1)
if os.environ.get("NODE_OPTIONS") != "--max-old-space-size=1024":
    sys.stderr.write(f"STAGE5_NODE_OPTIONS_BAD:{os.environ.get('NODE_OPTIONS')!r}\n")
    sys.exit(1)
path_parts = os.environ.get("PATH", "").split(":")
for forbidden_entry in (
    "",
    ".",
    "$sec6_colon_left",
    "$sec6_colon_right/.local/bin",
    "$sec6_colon_home/.local/bin",
):
    if forbidden_entry in path_parts:
        sys.stderr.write(f"STAGE5_PATH_LEAK:{forbidden_entry!r}\n")
        sys.exit(1)
extra_fds = []
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        extra_fds.append(fd)
    except OSError:
        pass
if extra_fds:
    sys.stderr.write("STAGE5_FD_LEAK:" + ",".join(map(str, extra_fds)) + "\n")
    sys.exit(1)
PY
printf 'OK\n' > "$sec6_probe_ran"
echo "SEC6_CHILD_PROBE_OK"
EOF
chmod 0755 "$ci_repo/tests/offline.sh"

# 8r. Simultaneous BASH_FUNC_* shadows, hostile SHELLOPTS/BASHOPTS/env, Bash 5.3 FD-preserving
#     unset BASH_XTRACEFD (2 & 1), closed stdin + SHELLOPTS=errexit, separate stdout/stderr
#     preservation, dynamic/archive env scrub, zero FD leaks, and dirty secret fail-closed check.
for case_spec in "full|2" "full_closed_stdin|2" "full|1"; do
  IFS='|' read -r h_mode xfd <<< "$case_spec"

  # --help preserves stdout and fires zero hijacked functions
  rc=0
  run_ci_hostile "$h_mode" "$sec6_probe_cwd" \
    "HOME=$ci_home" \
    "PATH=$ci_test_path" \
    "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -eq 0 ]]
  assert_no_sec6_hijack
  grep -Fq 'Usage:' "$sec6_out"

  # Fail-closed die() path preserves FD 2 stderr diagnostic under BASH_XTRACEFD=2 & 1
  rc=0
  run_ci_hostile "$h_mode" "$sec6_probe_cwd" \
    "HOME=$ci_home" \
    "PATH=$ci_test_path" \
    "BASH_XTRACEFD=$xfd" \
    "FLEET_CI_SKIP_GITLEAKS=1" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -eq 1 ]]
  assert_no_sec6_hijack
  grep -Fq 'ERROR [ci-local]: Refusing FLEET_CI_SKIP_GITLEAKS=1' "$sec6_err"

  # Full Stage 1-7 execution verifying Stage 5 clean child env, zero FD leaks, and stdout/stderr
  rm -f -- "$sec6_probe_ran"
  rc=0
  run_ci_hostile "$h_mode" "$sec6_probe_cwd" \
    "HOME=$ci_home" \
    "PATH=$ci_test_path" \
    "BASH_XTRACEFD=$xfd" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  assert_no_sec6_hijack
  [[ -s "$sec6_probe_ran" ]]
  grep -Fq 'SEC6_CHILD_PROBE_OK' "$sec6_out"
  if [[ -n "$real_gitleaks" ]]; then
    [[ "$rc" -eq 0 ]]
    grep -Fq '[ci-local] ALL STAGES PASSED' "$sec6_out"
    grep -Fq 'no leaks found' "$sec6_err"
  else
    [[ "$rc" -eq 99 ]]
  fi
done

if [[ -n "$real_gitleaks" ]]; then
  p1="ghp"; p2="k9L8m7N6p5Q4"; p3="r3S2t1U0v9W8"; p4="x7Y6z5A4b3C2"
  printf 'synthetic_sec6_token=%s_%s%s%s\n' "$p1" "$p2" "$p3" "$p4" > "$ci_repo/docs/sec6-synthetic-leak.txt"
  rc=0
  run_ci_hostile full "$sec6_probe_cwd" \
    "HOME=$ci_home" \
    "PATH=$ci_test_path" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  rm -f -- "$ci_repo/docs/sec6-synthetic-leak.txt"
  [[ "$rc" -ne 0 ]]
  assert_no_sec6_hijack
  grep -Fq 'leaks found' "$sec6_err"
fi

# 8s. POSIXLY_CORRECT non-identifier BASH_FUNC_* smuggling refused fail-closed on stderr
#     (both '1'+BASH_XTRACEFD=2 and ''), while valid POSIXLY_CORRECT=1 shadows pass cleanly.
for smuggle_mode in smuggle_one smuggle_empty; do
  rc=0
  run_ci_hostile "$smuggle_mode" "$sec6_probe_cwd" \
    "HOME=$ci_home" \
    "PATH=$ci_test_path" \
    "BASH_XTRACEFD=2" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -eq 1 ]]
  assert_no_sec6_hijack
  grep -Fq 'ERROR [ci-local]: refusing residual BASH_FUNC_* environment variable: BASH_FUNC_my-cmd%%' "$sec6_err"
done

rc=0
run_ci_hostile posix_valid "$sec6_probe_cwd" \
  "HOME=$ci_home" \
  "PATH=$ci_test_path" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help \
  >"$sec6_out" 2>"$sec6_err" || rc=$?
[[ "$rc" -eq 0 ]]
assert_no_sec6_hijack
grep -Fq 'Usage:' "$sec6_out"

rm -f -- "$sec6_probe_ran"
rc=0
run_ci_hostile posix_valid "$sec6_probe_cwd" \
  "HOME=$ci_home" \
  "PATH=$ci_test_path" \
  "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
  >"$sec6_out" 2>"$sec6_err" || rc=$?
assert_no_sec6_hijack
[[ -s "$sec6_probe_ran" ]]
grep -Fq 'SEC6_CHILD_PROBE_OK' "$sec6_out"
if [[ -n "$real_gitleaks" ]]; then
  [[ "$rc" -eq 0 ]]
  grep -Fq '[ci-local] ALL STAGES PASSED' "$sec6_out"
  grep -Fq 'no leaks found' "$sec6_err"
else
  [[ "$rc" -eq 99 ]]
fi

# 8t. Non-vacuous hoisted bootstrap_path() guard for colon-HOME, LF/CR HOME, and relative PATH.
sec6_decoy_hits="$sec6_dir/decoy.hits"
sec6_lf_home="$sec6_dir/lf"$'\n'"home"
sec6_cr_home="$sec6_dir/cr"$'\r'"home"
sec6_rel_cwd="$sec6_dir/rel-cwd"
mkdir -p -m 700 -- "$sec6_lf_home/.local/bin" "$sec6_cr_home/.local/bin" "$sec6_rel_cwd"

for decoy_dir in \
  "$sec6_colon_left" \
  "$sec6_colon_right/.local/bin" \
  "$sec6_colon_home/.local/bin" \
  "$sec6_lf_home/.local/bin" \
  "$sec6_cr_home/.local/bin" \
  "$sec6_rel_cwd"; do
  for decoy_tool in cat python3 git gitleaks node jq flock bash find dirname env; do
    cat > "$decoy_dir/$decoy_tool" <<EOF
#!/usr/bin/env bash
printf 'DECOY_%s\n' "$decoy_tool" >> "$sec6_decoy_hits"
exit 99
EOF
    chmod 0755 "$decoy_dir/$decoy_tool"
  done
done
rm -f -- "$sec6_decoy_hits"

# Colon-HOME + relative '.' PATH against --help (verifies hoisted bootstrap_path before usage/cat)
rc=0
run_ci_hostile clean_env "$sec6_rel_cwd" \
  "HOME=$sec6_colon_home" \
  "PATH=.:$ci_test_path" \
  "LANG=${LANG:-C.UTF-8}" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help \
  >"$sec6_out" 2>"$sec6_err" || rc=$?
[[ "$rc" -eq 0 ]]
[[ ! -s "$sec6_decoy_hits" ]]
grep -Fq 'Usage:' "$sec6_out"

# Colon-HOME + relative '.' PATH full run (verifies Stage 5 PATH excludes all 3 decoy paths & '.')
rm -f -- "$sec6_probe_ran"
rc=0
run_ci_hostile clean_env "$sec6_rel_cwd" \
  "HOME=$sec6_colon_home" \
  "PATH=.:$ci_test_path" \
  "LANG=${LANG:-C.UTF-8}" \
  "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
  >"$sec6_out" 2>"$sec6_err" || rc=$?
[[ ! -s "$sec6_decoy_hits" ]]
[[ -s "$sec6_probe_ran" ]]
grep -Fq 'SEC6_CHILD_PROBE_OK' "$sec6_out"
if [[ -n "$real_gitleaks" ]]; then
  [[ "$rc" -eq 0 ]]
  grep -Fq '[ci-local] ALL STAGES PASSED' "$sec6_out"
  grep -Fq 'no leaks found' "$sec6_err"
else
  [[ "$rc" -eq 99 ]]
fi

# Literal-LF and literal-CR HOME: --help succeeds without invoking cat decoy, non-help fails closed
# without invoking python3 decoy.
for bad_nl_home in "$sec6_lf_home" "$sec6_cr_home"; do
  rc=0
  run_ci_hostile clean_env "$sec6_probe_cwd" \
    "HOME=$bad_nl_home" \
    "PATH=$ci_test_path" \
    "LANG=${LANG:-C.UTF-8}" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ ! -s "$sec6_decoy_hits" ]]
  grep -Fq 'Usage:' "$sec6_out"

  rc=0
  run_ci_hostile clean_env "$sec6_probe_cwd" \
    "HOME=$bad_nl_home" \
    "PATH=$ci_test_path" \
    "LANG=${LANG:-C.UTF-8}" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" \
    >"$sec6_out" 2>"$sec6_err" || rc=$?
  [[ "$rc" -eq 1 ]]
  [[ ! -s "$sec6_decoy_hits" ]]
  grep -Fq 'refusing newline in HOME' "$sec6_err"
done

# Restore 2-line stub and confirm zero leaked temp dirs in isolated .cache directories.
printf '#!/usr/bin/env bash\nexit 0\n' > "$ci_repo/tests/offline.sh"
chmod 0755 "$ci_repo/tests/offline.sh"
[[ -z "$(ls -A "$sec6_colon_home/.cache")" ]]
[[ -z "$(ls -A "$ci_home/.cache")" ]]

echo 'ci-local.sh and build.sh regression checks passed.'

echo 'All offline checks passed.'
