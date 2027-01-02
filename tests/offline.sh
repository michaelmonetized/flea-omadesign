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
  if [[ -n "${tmp:-}" && -d "$tmp" ]]; then
    find "$tmp" -type d ! -perm -u+rwx -exec chmod u+rwx -- {} + 2>/dev/null || true
    rm -rf -- "$tmp"
  fi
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
for bad_shopt in nocasematch inherit_errexit localvar_inherit cdable_vars assoc_expand_once array_expand_once nullglob varredir_close bash_source_fullpath; do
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
    elif k.startswith("NODE_") and k != "NODE_OPTIONS":
        bad.append(k)
    elif k.startswith(("BUN_", "NPM_", "npm_", "FLEA_", "OMA_")):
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

# 8u-8ae. Adversarial fleet-ci 629c5c2 (29c78c9 + 3fed0a7 + 629c5c2) parity regressions:
#        - 8u: structural invariants (break unscrub, /proc/self/fdinfo/2 O_RDONLY +
#              builtin break ahead of BASH_XTRACEFD, export -n IFS, zero post-startup
#              procsubs, direct-child _mk_dir, direct os.write(2), pure-Bash git ls-files,
#              per-site GIT_BIN == /*/*, || true on all >&2), pre-set ':' + exec + EXECIGNORE +
#              pre-FD-save varredir_close/bash_source_fullpath, and 2>&- / 1>&- + BASH_XTRACEFD=1|2
#        - 8v: hoisted '//'-collapse caller & home_deferred_shims ordering, hostile/unset/
#              trailing-slash HOME, empty/relative PATH fallback, lstat('/sym/.') closure,
#              and Bash 5.3 BASHOPTS=bash_source_fullpath $0 guard + relative invocation
#        - 8w: timeout-guarded pure-Bash resolve_exec()/resolve_nonshim()/resolve_python3()
#              decoy rejection (nonexec, dir, 0755 FIFO without hang, mise/asdf/vp symlinks,
#              batched git-mode decoys, --strict optional decoys, env decoy resilience,
#              tracked .gitleaksignore index check, and git + non-git FIFO scan refusal)
#        - 8x: dynamic env scrub with BASH_XTRACEFD unset (IFS/NODE_*/BUN_*/NPM_*/npm_*/
#              SHELLCHECK_OPTS/FLEA_*/OMA_*/*_BIN/TMP/TEMP/CI_TMPDIR/CI_WORK/_mk_*/_py_rc/
#              SCRIPT_*/INVOKED_* sentinel survival, recursion guard, adopted caller TMPDIR)
#              + deterministic two-way handshake SIGTERM+SIGINT cleanup() tests
#        - 8y: BASH_FUNC_break%% + fdinfo/2 O_RDONLY builtin break & export -n IFS positive
#              controls + full 2>&- runs, POSIXLY_CORRECT smuggling + die/die_usage/warn under
#              2>&- & EPIPE, pure-Bash git ls-files -z / -z -s, & staged-only GIT_BIN prepend
#        - 8z: direct os.write(2, ...) CPython 120 positive controls & all inline Python blocks
#              + stderr error stages (incl. check_rustfmt & extracted copy_for_scan_batch)
#              under true Bash 5.3 2>&- (EBADF) and broken-pipe EPIPE
#        - 8aa: non-vacuous hostile mktemp _mk_dir validation (CI_TMPDIR + CI_WORK + call-2
#              cleanup), '..' symlink-traversal closure + clean ../ positive controls,
#              resolve_nonshim /./ & /../ end-to-end + extracted unit probe
#        - 8ab: bidirectional _mk_dir repo-overlap containment (CI_TMPDIR + CI_WORK) and
#              non-vacuous early GIT_BIN /*/* & run_gitleaks_git() validation
#        - 8ac: all-4-block 5-mode warnings.showwarning CPython 120 matrix + host-independent
#              probe_dbus_gi_py contract checks
#        - 8ad: BaseException/KeyboardInterrupt _safe_close() raw-FD ownership, simultaneous
#              multi-FD nested-finally cascade sweep, & depth-3 fail-closed leaf-symlink check
#        - 8ae: ast.parse() + compile() + comprehensive structural invariant audit & hygiene.
sec7_dir="$tmp/ci-sec7"
sec7_out="$sec7_dir/out"
sec7_err="$sec7_dir/err"
sec7_hijack="$sec7_dir/hijack.log"
sec7_fx_bin="$sec7_dir/fx-bin"
mkdir -p -m 700 -- "$sec7_dir" "$sec7_fx_bin"

real_printf="$(type -P -- printf)"
real_cat="$(type -P -- cat)"
real_rm="$(type -P -- rm)"
real_sleep="$(type -P -- sleep)"
real_mkfifo="$(type -P -- mkfifo)"
real_mktemp="$(type -P -- mktemp)"

# Isolated non-shim tool bin dir (zero host ~/.vite-plus or mise shims on PATH).
ln -s "$node_bin" "$sec7_fx_bin/node"
if [[ -n "$real_gitleaks" ]]; then
  ln -s "$real_gitleaks" "$sec7_fx_bin/gitleaks"
else
  ln -s "$ci_shims/gitleaks" "$sec7_fx_bin/gitleaks"
fi
for _t in bash git jq flock python3 dirname basename mktemp mkdir mv rm find env sort chmod cat tr sed grep readlink; do
  _tp="$(type -P -- "$_t" 2>/dev/null || true)"
  if [[ -n "$_tp" ]]; then
    ln -sf "$_tp" "$sec7_fx_bin/$_t"
  fi
done
unset -v -- _t _tp

# Timeout-guarded adversarial runners (setsid + killpg(SIGKILL) on timeout so FIFOs never hang).
SEC7_RC=0
run_sec7_adv() {
  local close_fds="$1" timeout_s="$2" cwd="$3" out_f="$4" err_f="$5"
  shift 5
  SEC7_RC=0
  "$real_python3" -I -B - "$close_fds" "$timeout_s" "$cwd" "$out_f" "$err_f" "$@" <<'PY' || SEC7_RC=$?
import os
import signal
import subprocess
import sys

close_spec, timeout_s, cwd, out_f, err_f = (
    sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5],
)
rest = sys.argv[6:]
if "--" not in rest:
    sys.stderr.write("run_sec7_adv internal error: missing '--'\n")
    sys.exit(2)
sep = rest.index("--")
env = {}
for kv in rest[:sep]:
    k, v = kv.split("=", 1)
    env[k] = v
cmd = rest[sep + 1 :]

fds_to_close = []
if close_spec != "none":
    for tok in close_spec.split(","):
        if tok:
            fds_to_close.append(int(tok))


def _preexec():
    os.setsid()
    for fd in fds_to_close:
        try:
            os.close(fd)
        except OSError:
            pass


with open(out_f, "wb") as fout, open(err_f, "wb") as ferr:
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdin=None if 0 in fds_to_close else subprocess.DEVNULL,
        stdout=fout,
        stderr=ferr,
        close_fds=True,
        preexec_fn=_preexec,
    )
    try:
        rc = proc.wait(timeout=timeout_s)
        sys.exit(128 - rc if rc < 0 else rc)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        ferr.write(f"\nRUN_SEC7_TIMEOUT_AFTER_{timeout_s}S\n".encode("ascii"))
        sys.exit(124)
PY
}

run_sec7_epipe() {
  local timeout_s="$1" cwd="$2" out_f="$3"
  shift 3
  SEC7_RC=0
  "$real_python3" -I -B - "$timeout_s" "$cwd" "$out_f" "$@" <<'PY' || SEC7_RC=$?
import os
import signal
import subprocess
import sys

timeout_s, cwd, out_f = float(sys.argv[1]), sys.argv[2], sys.argv[3]
rest = sys.argv[4:]
if "--" not in rest:
    sys.stderr.write("run_sec7_epipe internal error: missing '--'\n")
    sys.exit(2)
sep = rest.index("--")
env = {}
for kv in rest[:sep]:
    k, v = kv.split("=", 1)
    env[k] = v
cmd = rest[sep + 1 :]


def _preexec():
    os.setsid()
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)


r_fd, w_fd = os.pipe()
os.close(r_fd)
try:
    with open(out_f, "wb") as fout:
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=fout,
            stderr=w_fd,
            close_fds=True,
            preexec_fn=_preexec,
        )
        os.close(w_fd)
        w_fd = -1
        try:
            rc = proc.wait(timeout=timeout_s)
            sys.exit(128 - rc if rc < 0 else rc)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            sys.exit(124)
finally:
    if w_fd >= 0:
        os.close(w_fd)
PY
}

run_sec7_hostile() {
  local mode="$1" close_fds="$2" timeout_s="$3" cwd="$4" hijack_log="$5" out_f="$6" err_f="$7"
  shift 7
  rm -f -- "$hijack_log"
  SEC7_RC=0
  "$real_python3" -I -B - \
    "$mode" "$close_fds" "$timeout_s" "$cwd" "$hijack_log" "$out_f" "$err_f" "$real_printf" "$@" <<'PY' || SEC7_RC=$?
import os
import signal
import subprocess
import sys

mode, close_spec, timeout_s, cwd, hijack_log, out_f, err_f, printf_bin = (
    sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4],
    sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8],
)
rest = sys.argv[9:]
if "--" not in rest:
    sys.stderr.write("run_sec7_hostile internal error: missing '--'\n")
    sys.exit(2)
sep = rest.index("--")
extra_kvs = rest[:sep]
cmd = rest[sep + 1 :]


def sh_single_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"


def make_func_body(name):
    q_name = sh_single_quote(name)
    q_log = sh_single_quote(hijack_log)
    q_pf = sh_single_quote(printf_bin)
    return (
        f"() {{ {q_pf} 'HIJACK_%s\\n' {q_name} >> {q_log}; "
        f"{{ {q_pf} 'HIJACK_%s\\n' {q_name} >&2; }} 2>/dev/null || true; return 0; }}"
    )


env = {"LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"}
fds_to_close = []
if close_spec != "none":
    for tok in close_spec.split(","):
        if tok:
            fds_to_close.append(int(tok))

if mode in ("full", "full_closed_stdin"):
    shadow_names = [
        "set", "unset", "builtin", "command", "compgen", "read", "true", ":",
        "shopt", "export", "exec", "break", "printf", "exit", "wait", "env", "readlink",
        "dirname", "basename", "cd", "umask", "mkdir", "rm", "chmod", "bash",
        "git", "python3", "node", "jq", "flock", "rustfmt", "gitleaks",
        "find", "mktemp", "sort", "cat", "type",
        "-f", "--", "-e", "-v", "a:b", "a*b",
    ]
    for name in shadow_names:
        env[f"BASH_FUNC_{name}%%"] = make_func_body(name)
    if mode == "full_closed_stdin":
        env["SHELLOPTS"] = "errexit:allexport:noclobber:noglob:keyword"
        if 0 not in fds_to_close:
            fds_to_close.append(0)
    else:
        env["SHELLOPTS"] = "allexport:noclobber:noglob:keyword"
    env["BASHOPTS"] = "nocasematch:localvar_inherit:varredir_close:bash_source_fullpath"
    env["TMOUT"] = "1"
    env["IFS"] = "a:e:"
    env["GLOBIGNORE"] = "*"
    env["FUNCNEST"] = "2"
    env["EXECIGNORE"] = "*"
    env["BASH_COMPAT"] = "4.2"
    env["BASH_XTRACEFD"] = "2"
    env["PS4"] = "HOSTILE_PS4+"
    env["TAR_OPTIONS"] = "--checkpoint=1 --checkpoint-action=exec=false"
    env["GZIP"] = "--invalid-hostile-gzip-opt"
elif mode == "smuggle_one":
    env["POSIXLY_CORRECT"] = "1"
    env["BASH_FUNC_my-cmd%%"] = make_func_body("my-cmd")
elif mode == "smuggle_empty":
    env["POSIXLY_CORRECT"] = ""
    env["BASH_FUNC_my-cmd%%"] = make_func_body("my-cmd")
else:
    sys.stderr.write(f"run_sec7_hostile internal error: unknown mode {mode!r}\n")
    sys.exit(2)

for kv in extra_kvs:
    k, v = kv.split("=", 1)
    env[k] = v


def _preexec():
    os.setsid()
    for fd in fds_to_close:
        try:
            os.close(fd)
        except OSError:
            pass


with open(out_f, "wb") as fout, open(err_f, "wb") as ferr:
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdin=None if 0 in fds_to_close else subprocess.DEVNULL,
        stdout=fout,
        stderr=ferr,
        close_fds=True,
        preexec_fn=_preexec,
    )
    try:
        rc = proc.wait(timeout=timeout_s)
        sys.exit(128 - rc if rc < 0 else rc)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        ferr.write(f"\nRUN_SEC7_HOSTILE_TIMEOUT_AFTER_{timeout_s}S\n".encode("ascii"))
        sys.exit(124)
PY
}

make_sec7_decoy_dir() {
  local dir="$1" hits_file="$2" tag="$3"
  shift 3
  mkdir -p -m 700 -- "$dir"
  local t
  for t in "$@"; do
    cat > "$dir/$t" <<EOF
#!${real_bash}
${real_printf} '%s:%s\n' "${tag}" "${t}" >> "${hits_file}"
exit 98
EOF
    chmod 0755 "$dir/$t"
  done
}

make_sec7_bin_without() {
  local src="$1" dst="$2" drop="$3"
  mkdir -p -m 700 -- "$dst"
  cp -a -- "$src"/. "$dst/"
  rm -f -- "$dst/$drop"
}

assert_sec7_ci_ok() {
  local label="$1" out_f="$2" err_f="$3"
  if [[ -n "$real_gitleaks" ]]; then
    if (( SEC7_RC != 0 )); then
      printf 'FAIL [Suite 8 %s]: expected rc=0, got %d\nout=%s\nerr=%s\n' \
        "$label" "$SEC7_RC" "$(cat -- "$out_f")" "$(cat -- "$err_f")" >&2
      exit 1
    fi
    grep -Fq '[ci-local] ALL STAGES PASSED' "$out_f"
  else
    [[ "$SEC7_RC" -eq 99 ]]
  fi
}

# 8u. Structural invariants (fleet-ci 29c78c9 parity), pre-set ':' + exec + break +
#     EXECIGNORE + pre-FD-save varredir_close/bash_source_fullpath, and 2>&- / 1>&- + BASH_XTRACEFD=1|2.
"$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re
import sys

txt = open(sys.argv[1], encoding="utf-8").read()

m_unset = re.search(r"^unset -f -- ([^\n]+)$", txt, re.M)
assert m_unset, "8u missing pre-set unset -f line"
unset_tokens = m_unset.group(1).split()
for tok in (":", "exec", "break", "unset", "builtin", "shopt", "set", "export", "compgen", "read", "true", "command"):
    assert tok in unset_tokens, f"8u unset -f missing {tok!r}"

m_set = re.search(r"^set \+o posix [^\n]+$", txt, re.M)
assert m_set, "8u missing pre-set set +o posix line"
for flag in ("+o errexit", "+o nounset", "+o pipefail"):
    assert flag in m_set.group(0), f"8u pre-set set line missing {flag}"

m_pre_unset_v = re.search(r"^builtin unset -v -- POSIXLY_CORRECT[^\n]+$", txt, re.M)
assert m_pre_unset_v, "8u missing pre-set builtin unset -v line"
pre_vars = m_pre_unset_v.group(0).split()
for var in (
    "GLOBIGNORE", "FUNCNEST", "EXECIGNORE",
    "_fleet_ci_fd0", "_fleet_ci_fd1", "_fleet_ci_fd2", "_fleet_ci_fd2_closed",
    "_fleet_ci_fn", "_fleet_ci_env", "_fleet_ci_env_bin",
):
    assert var in pre_vars, f"8u pre-set unset -v missing {var}"

shopt_idx = txt.find("builtin shopt -u ")
fd2_idx = txt.find("_fleet_ci_fd2_closed=0")
fdinfo_idx = txt.find("/proc/self/fdinfo/2")
xtrace_idx = txt.find('if [[ -n "${BASH_XTRACEFD+x}" ]]')
assert 0 <= shopt_idx < fd2_idx < fdinfo_idx < xtrace_idx, (
    "8u strict startup order violated: shopt -u < _fleet_ci_fd2_closed=0 < /proc/self/fdinfo/2 < BASH_XTRACEFD"
)
shopt_line = txt[shopt_idx : txt.find("\n", shopt_idx)]
for opt in (
    "inherit_errexit", "nocasematch", "localvar_inherit", "cdable_vars",
    "assoc_expand_once", "array_expand_once", "varredir_close", "bash_source_fullpath",
    "compat31", "compat32", "compat40", "compat41", "compat42", "compat43", "compat44",
):
    assert opt in shopt_line, f"8u pre-FD-save shopt -u missing {opt}"

fdinfo_block = txt[fdinfo_idx:xtrace_idx]
bash_only = re.sub(r"<<'PY'\n.*?^PY$", "", txt, flags=re.M | re.S)
assert "builtin break" in fdinfo_block, "8u /proc/self/fdinfo/2 block missing builtin break"
assert not re.search(r"^\s*break\b", bash_only, re.M), "8u bare break found in scripts/ci-local.sh (must be builtin break)"
compgen_idx = txt.find("builtin compgen -A function")
xtrace_block = txt[xtrace_idx:compgen_idx]
assert "(( _fleet_ci_fd2_closed == 0 )) && { builtin true 9>&2; }" in xtrace_block, (
    "8u BASH_XTRACEFD FD-2 save must be gated on _fleet_ci_fd2_closed == 0"
)
assert "exec 2>&-" in txt, "8u missing closed FD 2 procsub teardown guard"

exp_ifs_idx = txt.find("builtin export -n -- IFS 2>/dev/null || builtin true")
ifs_idx = txt.find("IFS=$' \\t\\n'")
env_read_idx = txt.find('while IFS= builtin read -r -d \'\' _fleet_ci_env || [[ -n "$_fleet_ci_env" ]]; do')
env_done_idx = txt.find('done < <("$_fleet_ci_env_bin" -0)')
fd2_close_idx = txt.find("exec 2>&-")
assert 0 <= compgen_idx < exp_ifs_idx < ifs_idx < env_read_idx < env_done_idx < fd2_close_idx, (
    "8u startup order violated: compgen < export -n IFS < IFS reset < env -0 < exec 2>&-"
)
assert 'builtin wait "$!"' in txt[compgen_idx : compgen_idx + 250], "8u missing builtin wait after compgen"
env_wait_lines = txt[env_done_idx : env_done_idx + 120].splitlines()
assert len(env_wait_lines) >= 2 and env_wait_lines[1].strip() == 'builtin wait "$!"', (
    f"8u env -0 wait must be fail-closed builtin wait \"$!\", got {env_wait_lines[:3]!r}"
)
for snippet in (
    '[[ -f /usr/bin/env && -x /usr/bin/env ]]',
    '[[ -f /bin/env && -x /bin/env ]]',
    'builtin type -P -- env',
    '"$_fleet_ci_env_bin" != /*',
):
    assert snippet in txt[:env_done_idx], f"8u missing hardened env snippet: {snippet}"

# Zero post-startup process substitutions (only startup compgen & env -0 before exec 2>&-).
assert "< <(" not in txt[fd2_close_idx:], "8u found post-startup process substitution after exec 2>&-"
assert txt.count("< <(") == 2, f"8u expected exactly 2 startup procsubs, found {txt.count('< <(')}"

# Every diagnostic >&2 line must be guarded with || true or || builtin true.
for lineno, line in enumerate(txt.splitlines(), 1):
    if ">&2" in line:
        s = line.strip()
        if s.startswith("#") or "9>&2" in s or "{_fleet_ci_fd2}>&2" in s or ">/dev/null 2>&1" in s:
            continue
        assert s.endswith("|| true") or s.endswith("|| builtin true"), (
            f"8u unguarded >&2 diagnostic at line {lineno}: {line!r}"
        )

# Expanded post-startup static CDPATH unset block & direct-child _mk_dir validation (exact 2 sites).
m_post_static = re.search(r"^builtin unset -v -- CDPATH(?:[^\n]*\\\n)*[^\n]*$", txt, re.M)
assert m_post_static, "8u missing post-startup static builtin unset -v -- CDPATH block"
for req_var in (
    "SCRIPT_SOURCE", "INVOKED_SCRIPT", "SCRIPT_FILE", "INVOKED_FILE",
    "SCRIPT_REPO_PARENT", "CANON_HOME", "REPO_DIR",
    "_mk_dir", "_mk_rc", "_mk_canon", "_py_rc",
    "_fleet_ci_fd0", "_fleet_ci_fd1", "_fleet_ci_fd2", "_fleet_ci_fd2_closed",
    "_fleet_ci_fn", "_fleet_ci_env", "_fleet_ci_env_bin",
):
    assert re.search(rf"\b{re.escape(req_var)}\b", m_post_static.group(0)), (
        f"8u post-startup static CDPATH unset block missing {req_var}"
    )

assert len(re.findall(r'_mk_dir="\$\("\$MKTEMP_BIN" -d -- ', txt)) == 2, "8u expected exactly 2 _mk_dir mktemp -d sites"
assert not re.search(r'(?:CI_TMPDIR|CI_WORK)="\$\("\$MKTEMP_BIN"', txt), "8u direct mktemp assignment to cleanup var forbidden"
assert len(re.findall(r'"\$\{_mk_dir#"\$(?:cache_canon|BASE_TMPDIR)/"\}" == \*/\*', txt)) == 2, (
    "8u expected exactly 2 direct-child _mk_dir checks"
)
assert len(re.findall(r'\|\| "\$REPO_DIR" == "\$_mk_dir/"\*', txt)) == 2, (
    "8u expected exactly 2 bidirectional _mk_dir repo-overlap checks"
)
assert len(re.findall(r'\[\[ "\$copied" =~ \^\[0-9\]\+\$ \]\]', txt)) == 2, (
    "8u expected exactly 2 copied integer regex guards"
)

# Pure-Bash check_repo_symlinks & check_no_gitleaks_overrides (zero Python/subprocess).
for fn_name in ("check_repo_symlinks", "check_no_gitleaks_overrides"):
    m_fn = re.search(rf"^{fn_name}\(\)\s*\{{.*?^\}}", txt, re.M | re.S)
    assert m_fn, f"8u missing function {fn_name}"
    fn_body = m_fn.group(0)
    assert "PYTHON3_BIN" not in fn_body and "subprocess" not in fn_body, f"8u {fn_name} must be pure Bash"
assert '"$GIT_BIN" ls-files -z -s >' in txt, "8u missing pure-Bash git ls-files -z -s"
assert '"$GIT_BIN" ls-files -z >' in txt, "8u missing pure-Bash git ls-files -z"

# Exactly 4 inline Python blocks (validate_dir_py, validate_regular_file_py, probe_dbus_gi_py,
# copy_for_scan_batch), all bare <<'PY' heredocs matching total "$PYTHON3_BIN" -I -B invocations,
# with uniform direct-FD-2 warnings.showwarning hooks and zero sys.stderr or string exit/SystemExit.
py_blocks = re.findall(r"<<'PY'\n(.*?)^PY$", txt, re.M | re.S)
inv_count = len(re.findall(r'"\$PYTHON3_BIN"\s+-I\s+-B\b', txt))
assert len(py_blocks) == 4 and len(py_blocks) == inv_count, (
    f"8u expected 4 inline Python heredocs matching invocations, found blocks={len(py_blocks)} inv={inv_count}"
)
assert not re.search(r'"\$PYTHON3_BIN"\s+-I\s+-B\s+-c\b', txt), "8u unexpected -I -B -c inline Python invocation"
for idx, blk in enumerate(py_blocks, 1):
    assert "os.write(2," in blk, f"8u Python block #{idx} missing direct os.write(2, ...)"
    assert "sys.stderr" not in blk, f"8u Python block #{idx} must not touch sys.stderr"
    assert "raise SystemExit" not in blk, f"8u Python block #{idx} must not raise SystemExit"
    assert not re.search(r"SystemExit\s*\(\s*f?['\"]", blk), f"8u Python block #{idx} must not use string SystemExit"
    assert not re.search(r"sys\.exit\s*\(\s*f?['\"]", blk), f"8u Python block #{idx} must not use string sys.exit"
    hook_pos = blk.find("warnings.showwarning = _showwarning")
    assert hook_pos >= 0, f"8u Python block #{idx} missing warnings.showwarning = _showwarning"
    assert "sys.argv" not in blk[:hook_pos], f"8u Python block #{idx} accesses sys.argv before warnings.showwarning hook"
assert "sys.stderr" not in txt, "8u scripts/ci-local.sh must contain zero sys.stderr references"
assert "validate_regular_file_py()" in txt, "8u missing validate_regular_file_py()"
assert "probe_dbus_gi_py()" in txt, "8u missing probe_dbus_gi_py()"

# Per-site GIT_BIN /*/* proximity check on every resolve_nonshim git site + run_gitleaks_git().
txt_lines = txt.splitlines()
git_sites = [i for i, l in enumerate(txt_lines) if 'GIT_BIN="$(resolve_nonshim git)"' in l]
assert len(git_sites) == 1, f"8u expected 1 resolve_nonshim git site, found {len(git_sites)}"
for g_idx in git_sites:
    g_win = "\n".join(txt_lines[g_idx : min(len(txt_lines), g_idx + 3)])
    assert '[[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]]' in g_win, (
        f"8u line {g_idx + 1}: missing early GIT_BIN /*/* guard next to resolve_nonshim git"
    )
m_rgg = re.search(r"^run_gitleaks_git\(\)\s*\{.*?^\}", txt, re.M | re.S)
assert m_rgg and '[[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]]' in m_rgg.group(0), (
    "8u missing GIT_BIN /*/* guard in run_gitleaks_git"
)

assert 'INVOKED_SCRIPT="${0:-}"' in txt and '[[ "$INVOKED_DIR" == "$SCRIPT_DIR" ]]' in txt and '[[ "$INVOKED_FILE" == "$SCRIPT_FILE" ]]' in txt, (
    "8u missing Bash 5.3 bash_source_fullpath $0 validation"
)

cl_idx = txt.find("cleanup() {")
os_idx = txt.find("on_signal() {")
assert cl_idx >= 0 and os_idx >= 0, "8u missing cleanup() or on_signal()"
cl_body = txt[cl_idx : cl_idx + 350]
rc_idx = cl_body.find("local rc=$?")
t_idx = cl_body.find("trap '' INT TERM HUP")
se_idx = cl_body.find("set +e")
d_idx = cl_body.find("CLEANUP_DONE=1")
assert min(rc_idx, t_idx, se_idx, d_idx) >= 0 and rc_idx < t_idx < d_idx and se_idx < d_idx, (
    "8u cleanup() must mask signals + set +e strictly before CLEANUP_DONE=1"
)
os_body = txt[os_idx : os_idx + 200]
assert "trap '' INT TERM HUP" in os_body and "trap - INT" not in txt, (
    "8u on_signal() must use trap '' INT TERM HUP (never trap - INT)"
)
PY

# 8u positive controls: ':' shadow fires, EXECIGNORE=* hides env, Bash >= 5.3 shopts & 2>&-/1>&- FD drop.
run_sec7_hostile full none 10 "$sec7_dir" "$sec7_hijack" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" -- "$real_bash" -c ':; exec /bin/false'
[[ "$SEC7_RC" -eq 0 ]]
grep -Fxq 'HIJACK_:' "$sec7_hijack"
grep -Fxq 'HIJACK_exec' "$sec7_hijack"

run_sec7_adv none 10 "$sec7_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" "EXECIGNORE=*" \
  -- "$real_bash" -c '[[ "${EXECIGNORE:-}" == "*" ]] || exit 0; EXECIGNORE="$EXECIGNORE"; type -P env'
[[ "$SEC7_RC" -ne 0 ]]

if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
  run_sec7_adv none 10 "$sec7_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" "BASHOPTS=varredir_close:bash_source_fullpath" \
    -- "$real_bash" -c 'shopt -q varredir_close && echo "VR_ON"; shopt -q bash_source_fullpath && echo "BSF_ON"'
  [[ "$SEC7_RC" -eq 0 ]]
  grep -Fq 'VR_ON' "$sec7_out"
  grep -Fq 'BSF_ON' "$sec7_out"

  run_sec7_adv 2 10 "$sec7_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" "BASH_XTRACEFD=1" \
    -- "$real_bash" -c 'builtin unset -v -- BASH_XTRACEFD; echo "LOST_STDOUT"'
  [[ "$SEC7_RC" -ne 0 ]]
  [[ ! -s "$sec7_out" ]]

  run_sec7_adv 1 10 "$sec7_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" "BASH_XTRACEFD=2" \
    -- "$real_bash" -c 'builtin unset -v -- BASH_XTRACEFD; echo "LOST_STDERR" >&2'
  [[ "$SEC7_RC" -ne 0 ]]
  [[ ! -s "$sec7_err" ]]
fi

# 8u child probe: verify all hostile shopts OFF, EXECIGNORE unset, zero extra FDs 3..1023.
cat > "$ci_repo/tests/offline.sh" <<EOF
#!${real_bash}
set -euo pipefail
for opt_name in cdable_vars assoc_expand_once array_expand_once varredir_close bash_source_fullpath; do
  if shopt -q "\$opt_name"; then
    echo "8U_SHOPT_LEAK:\$opt_name" >&2
    exit 1
  fi
done
if [[ -n "\${EXECIGNORE+x}" ]]; then
  echo "8U_EXECIGNORE_LEAK:\$EXECIGNORE" >&2
  exit 1
fi
"${real_python3}" -I -B -c '
import fcntl, sys
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.stderr.write(f"8U_FD_LEAK:{fd}\n")
        sys.exit(1)
    except OSError:
        pass
'
echo "8U_CHILD_OK"
EOF
chmod 0755 "$ci_repo/tests/offline.sh"

for case_spec in "full_closed_stdin|2" "full|1"; do
  IFS='|' read -r h_mode xfd <<< "$case_spec"
  run_sec7_hostile "$h_mode" none 30 "$ci_repo" "$sec7_hijack" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "FLEET_CI_REPO_DIR=$ci_repo" "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ ! -s "$sec7_hijack" ]]
  grep -Fq '8U_CHILD_OK' "$sec7_out"
  assert_sec7_ci_ok "8u-hostile-$h_mode-$xfd" "$sec7_out" "$sec7_err"
done

# 8u closed stderr (2>&-) + BASH_XTRACEFD=1|2 + varredir_close + bash_source_fullpath + errexit.
# Probe direct non-cmdsub children (cat in --help, node in Stage 3) for TRUE closed FD 2 (EBADF,
# absent /proc/self/fd/2 — neither Bash 5.3's O_RDONLY script leak nor procsub pipe:).
sec7_cat_fd2="$sec7_dir/cat-fd2-bin"
sec7_node_fd2="$sec7_dir/node-fd2-bin"
mkdir -p -m 700 -- "$sec7_cat_fd2" "$sec7_node_fd2"
cat > "$sec7_cat_fd2/cat" <<EOF
#!${real_python3}
import errno, fcntl, os, sys
try:
    fcntl.fcntl(2, fcntl.F_GETFD)
    sys.exit(92)
except OSError as exc:
    if exc.errno != errno.EBADF:
        sys.exit(92)
try:
    os.readlink("/proc/self/fd/2")
    sys.exit(94)
except OSError:
    pass
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.exit(93)
    except OSError:
        pass
with open("${sec7_dir}/cat-fd2.ran", "wb"):
    pass
os.execv("${real_cat}", ["${real_cat}"] + sys.argv[1:])
EOF
chmod 0755 "$sec7_cat_fd2/cat"

cat > "$sec7_node_fd2/node" <<EOF
#!${real_python3}
import errno, fcntl, os, sys
try:
    fcntl.fcntl(2, fcntl.F_GETFD)
    sys.exit(92)
except OSError as exc:
    if exc.errno != errno.EBADF:
        sys.exit(92)
try:
    os.readlink("/proc/self/fd/2")
    sys.exit(94)
except OSError:
    pass
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.exit(93)
    except OSError:
        pass
with open("${sec7_dir}/node-fd2.ran", "wb"):
    pass
os.execv("${node_bin}", ["${node_bin}"] + sys.argv[1:])
EOF
chmod 0755 "$sec7_node_fd2/node"

for xfd in 1 2; do
  rm -f -- "$sec7_dir/cat-fd2.ran"
  run_sec7_adv 2 15 "$sec7_dir" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_cat_fd2:$sec7_fx_bin" "LANG=C.UTF-8" \
    "SHELLOPTS=errexit:allexport:noclobber:noglob" \
    "BASHOPTS=varredir_close:bash_source_fullpath" \
    "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
  [[ "$SEC7_RC" -eq 0 ]]
  [[ -f "$sec7_dir/cat-fd2.ran" ]]
  grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"

  rm -f -- "$sec7_dir/node-fd2.ran"
  run_sec7_adv 2 30 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_node_fd2:$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    "SHELLOPTS=errexit:allexport:noclobber:noglob" \
    "BASHOPTS=varredir_close:bash_source_fullpath" \
    "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ -f "$sec7_dir/node-fd2.ran" ]]
  grep -Fq '8U_CHILD_OK' "$sec7_out"
  assert_sec7_ci_ok "8u-fd2-closed-$xfd" "$sec7_out" "$sec7_err"
done

# 8u closed stdout (1>&-) + BASH_XTRACEFD=2|1 + varredir_close + bash_source_fullpath + errexit.
for xfd in 2 1; do
  run_sec7_adv 1 15 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" "FLEET_CI_SKIP_GITLEAKS=1" \
    "SHELLOPTS=errexit:allexport:noclobber:noglob" \
    "BASHOPTS=varredir_close:bash_source_fullpath" \
    "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'ERROR [ci-local]: Refusing FLEET_CI_SKIP_GITLEAKS=1' "$sec7_err"
  ! grep -Eiq 'bad file descriptor|ambiguous redirect' "$sec7_err"
  if [[ "$xfd" == "2" ]]; then
    ! grep -Eiq 'invalid.*file descriptor' "$sec7_err"
  fi

  run_sec7_adv 1 15 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    "SHELLOPTS=errexit:allexport:noclobber:noglob" \
    "BASHOPTS=varredir_close:bash_source_fullpath" \
    "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --bogus-flag
  [[ "$SEC7_RC" -eq 2 ]]
  grep -Fq 'ERROR [ci-local]: Unknown option: --bogus-flag' "$sec7_err"
  ! grep -Eiq 'bad file descriptor|ambiguous redirect' "$sec7_err"
  if [[ "$xfd" == "2" ]]; then
    ! grep -Eiq 'invalid.*file descriptor' "$sec7_err"
  fi
done

# 8v. Hoisted '//'-collapse caller & home_deferred_shims ordering, hostile/unset/
#     trailing-slash HOME, empty/relative PATH fallback, lstat('/sym/.') closure,
#     and Bash 5.3 BASHOPTS=bash_source_fullpath $0 guard + relative invocation.
cat > "$ci_repo/tests/offline.sh" <<EOF
#!${real_bash}
set -euo pipefail
if [[ -n "\${SEC7_ASSERT_DEFERRED:-}" ]]; then
  "${real_python3}" -I -B - "${sec7_fx_bin}" "\$SEC7_ASSERT_DEFERRED" <<'PY'
import os, sys

fx_bin, expected_raw = sys.argv[1], sys.argv[2]
parts = [p for p in os.environ.get("PATH", "").split(":") if p]
assert fx_bin in parts, f"8V_MISSING_FX_BIN:{fx_bin} in {parts}"
fx_idx = parts.index(fx_bin)
for shim in expected_raw.split(":"):
    if not shim:
        continue
    assert shim in parts, f"8V_MISSING_DEFERRED_SHIM:{shim} in {parts}"
    assert parts.index(shim) > fx_idx, f"8V_SHIM_NOT_DEFERRED:{shim} idx={parts.index(shim)} <= fx_idx={fx_idx}"
PY
fi
echo "8V_CHILD_OK"
EOF
chmod 0755 "$ci_repo/tests/offline.sh"

sec7_shim_hits="$sec7_dir/shim.hits"
sec7_fake_mise="$sec7_dir/fake/mise/shims"
sec7_fake_dotasdf="$sec7_dir/fake/.asdf/shims"
sec7_fake_asdf="$sec7_dir/fake/asdf/shims"
sec7_fake_vp="$sec7_dir/fake/.vite-plus/bin"
make_sec7_decoy_dir "$sec7_fake_mise" "$sec7_shim_hits" "CALLER_MISE" python3 git gitleaks node jq flock find
make_sec7_decoy_dir "$sec7_fake_dotasdf" "$sec7_shim_hits" "CALLER_DOTASDF" python3 git gitleaks node jq flock find
make_sec7_decoy_dir "$sec7_fake_asdf" "$sec7_shim_hits" "CALLER_ASDF" python3 git gitleaks node jq flock find
make_sec7_decoy_dir "$sec7_fake_vp" "$sec7_shim_hits" "CALLER_VP" python3 git gitleaks node jq flock find

# Caller PATH duplicate-slash shims placed BEFORE sec7_fx_bin.
rm -f -- "$sec7_shim_hits"
sec7_caller_prefix="$sec7_dir/fake/mise//shims///:$sec7_dir/fake/.asdf//shims///:$sec7_dir/fake/asdf//shims:$sec7_dir/fake/.vite-plus//bin//"
sec7_caller_expect="$sec7_fake_mise:$sec7_fake_dotasdf:$sec7_fake_asdf:$sec7_fake_vp"
run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=${sec7_caller_prefix}:${sec7_fx_bin}" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$ci_repo" "SEC7_ASSERT_DEFERRED=$sec7_caller_expect" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ ! -s "$sec7_shim_hits" ]]
grep -Fq '8V_CHILD_OK' "$sec7_out"
assert_sec7_ci_ok "8v-caller-shims" "$sec7_out" "$sec7_err"

# home_deferred_shims: valid HOME with decoys in .vite-plus/bin, .local/share/mise/shims, .asdf/shims.
sec7_shim_home="$sec7_dir/shim-home"
mkdir -p -m 700 -- "$sec7_shim_home/.cache"
make_sec7_decoy_dir "$sec7_shim_home/.vite-plus/bin" "$sec7_shim_hits" "HOME_VP" python3 git gitleaks node jq flock find
make_sec7_decoy_dir "$sec7_shim_home/.local/share/mise/shims" "$sec7_shim_hits" "HOME_MISE" python3 git gitleaks node jq flock find
make_sec7_decoy_dir "$sec7_shim_home/.asdf/shims" "$sec7_shim_hits" "HOME_ASDF" python3 git gitleaks node jq flock find
sec7_home_expect="$sec7_shim_home/.vite-plus/bin:$sec7_shim_home/.local/share/mise/shims:$sec7_shim_home/.asdf/shims"
rm -f -- "$sec7_shim_hits"
run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$sec7_shim_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$ci_repo" "SEC7_ASSERT_DEFERRED=$sec7_home_expect" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ ! -s "$sec7_shim_hits" ]]
grep -Fq '8V_CHILD_OK' "$sec7_out"
assert_sec7_ci_ok "8v-home-deferred-shims" "$sec7_out" "$sec7_err"
[[ -z "$(ls -A "$sec7_shim_home/.cache")" ]]

# Shim-only PATH fails closed at resolve_python3 without invoking decoy.
sec7_no_py_bin="$sec7_dir/no-py-bin"
make_sec7_bin_without "$sec7_fx_bin" "$sec7_no_py_bin" python3
for shim_only_path in "$sec7_dir/fake/mise//shims" "$sec7_dir/fake/mise//shims:$sec7_no_py_bin"; do
  rm -f -- "$sec7_shim_hits"
  run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$shim_only_path" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  [[ ! -s "$sec7_shim_hits" ]]
  grep -Fq 'Required non-shim tool not found on PATH: python3' "$sec7_err"
done

# Hostile / unset / trailing-slash HOME + lstat('/sym/.') closure + bash_source_fullpath $0 guard.
sec7_home_hits="$sec7_dir/home-decoy.hits"
sec7_bad_home_dir="$sec7_dir/hostile-home-target"
sec7_bad_home_sub="$sec7_bad_home_dir/sub"
sec7_bad_home_sym="$sec7_dir/hostile-home-sym"
sec7_bad_home_file="$sec7_dir/hostile-home-file"
sec7_bad_colon_dir="$sec7_dir/hostile-colon-direct"
sec7_bad_colon_home="${sec7_bad_colon_dir}:tail"
mkdir -p -m 700 -- "$sec7_bad_home_sub" "$sec7_bad_colon_dir" "$sec7_bad_colon_home/.cache"
ln -s "$sec7_bad_home_dir" "$sec7_bad_home_sym"
: > "$sec7_bad_home_file"
make_sec7_decoy_dir "$sec7_bad_home_dir/.local/bin" "$sec7_home_hits" "BAD_HOME" python3 git gitleaks node cat
make_sec7_decoy_dir "$sec7_bad_colon_dir" "$sec7_home_hits" "BAD_COLON_DIRECT" python3 git gitleaks node cat
make_sec7_decoy_dir "$sec7_bad_colon_home/.local/bin" "$sec7_home_hits" "BAD_COLON_LOCAL" python3 git gitleaks node cat
rm -f -- "$sec7_home_hits"

# Unset HOME: --help passes, non-help fails closed on HOME is empty.
run_sec7_adv none 10 "$sec7_dir" "$sec7_out" "$sec7_err" \
  "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
[[ "$SEC7_RC" -eq 0 ]]
grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"

run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
  "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'HOME is empty' "$sec7_err"

# Hostile HOME variants: --help passes without hitting decoys; invalid non-colon variants fail closed on non-help.
for h_spec in \
  "|$sec7_dir" \
  ".|$sec7_bad_home_dir" \
  "..|$sec7_bad_home_sub" \
  "$sec7_bad_home_dir/.|$sec7_dir" \
  "$sec7_bad_home_dir//./|$sec7_dir" \
  "$sec7_bad_home_sub/..|$sec7_dir" \
  "$sec7_bad_home_sub//../|$sec7_dir" \
  "$sec7_bad_home_sym|$sec7_dir" \
  "$sec7_bad_home_sym/|$sec7_dir" \
  "$sec7_bad_home_sym/.|$sec7_dir" \
  "$sec7_bad_home_sym/./|$sec7_dir" \
  "$sec7_dir//hostile-home-sym|$sec7_dir" \
  "//|$sec7_dir" \
  "$sec7_bad_home_file|$sec7_dir" \
  "$sec7_bad_colon_home|$sec7_dir" \
  "${sec7_bad_home_dir}"$'\r'"|$sec7_dir" \
  "${sec7_bad_home_dir}"$'\n'"|$sec7_dir"; do
  bad_home="${h_spec%%|*}"
  run_cwd="${h_spec#*|}"
  run_sec7_adv none 10 "$run_cwd" "$sec7_out" "$sec7_err" \
    "HOME=$bad_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
  [[ "$SEC7_RC" -eq 0 ]]
  [[ ! -s "$sec7_home_hits" ]]
  grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"

  if [[ "$bad_home" != "$sec7_bad_colon_home" ]]; then
    run_sec7_adv none 15 "$run_cwd" "$sec7_out" "$sec7_err" \
      "HOME=$bad_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    [[ "$SEC7_RC" -eq 1 ]]
    [[ ! -s "$sec7_home_hits" ]]
    grep -Fq 'HOME' "$sec7_err"
    if [[ "$bad_home" == "$sec7_bad_home_sym/." || "$bad_home" == "$sec7_bad_home_sym/./" ]]; then
      grep -Fq "refusing '.' component in HOME" "$sec7_err"
    fi
  fi
done
[[ ! -e "$sec7_bad_home_dir/.cache" ]]

# Valid trailing-slash HOME/ and HOME/// with TMPDIR unset pass cleanly and leave .cache empty.
sec7_valid_home="$sec7_dir/valid-slash-home"
mkdir -p -m 700 -- "$sec7_valid_home"
for vhome_arg in "${sec7_valid_home}/" "${sec7_valid_home}///"; do
  run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$vhome_arg" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  grep -Fq "tmpdir=${sec7_valid_home}/.cache/flea-omadesign-ci." "$sec7_out"
  assert_sec7_ci_ok "8v-slash-home" "$sec7_out" "$sec7_err"
  [[ -z "$(ls -A "$sec7_valid_home/.cache")" ]]
done

# Dedicated lstat('/sym/.') & '/sym/./' closure across TMPDIR and FLEET_CI_REPO_DIR.
sec7_real_tmp="$ci_home/sec7-real-tmp"
sec7_sym_tmp="$ci_home/sec7-sym-tmp"
sec7_sym_repo="$sec7_dir/sec7-sym-repo"
mkdir -p -m 700 -- "$sec7_real_tmp"
ln -s "$sec7_real_tmp" "$sec7_sym_tmp"
ln -s "$ci_repo" "$sec7_sym_repo"

for dot_cand in "$sec7_sym_tmp/." "$sec7_sym_tmp/./"; do
  run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "TMPDIR=$dot_cand" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq "refusing '.' component in TMPDIR" "$sec7_err"
done

for dot_cand in "$sec7_sym_repo/." "$sec7_sym_repo/./" "./sec7-sym-repo/."; do
  run_sec7_adv none 15 "$sec7_dir" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$dot_cand" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq "refusing '.' component in FLEET_CI_REPO_DIR" "$sec7_err"
done

# Bash 5.3 BASHOPTS=bash_source_fullpath $0 symlink & symlink-dir guard (incl. /sym-scripts/./ci-local.sh).
ln -s "$ci_repo/scripts/ci-local.sh" "$sec7_dir/sym-ci-local.sh"
ln -s "$ci_repo/scripts" "$sec7_dir/sym-scripts"
run_sec7_adv none 15 "$sec7_dir" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "BASHOPTS=bash_source_fullpath" "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$sec7_dir/sym-ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'Refusing missing or symlinked' "$sec7_err"

run_sec7_adv none 15 "$sec7_dir" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "BASHOPTS=bash_source_fullpath" "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$sec7_dir/sym-scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'refusing symlink' "$sec7_err"

run_sec7_adv none 15 "$sec7_dir" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "BASHOPTS=bash_source_fullpath" "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$sec7_dir/sym-scripts/./ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq "refusing '.' component in invoked script path parent directory" "$sec7_err"

# Relative ./scripts/ci-local.sh from cwd=$ci_repo with FLEET_CI_REPO_DIR UNSET (no recursion; tests $0 & SCRIPT_REPO_DIR).
run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  -- "$real_bash" -- ./scripts/ci-local.sh
grep -Fq '8V_CHILD_OK' "$sec7_out"
grep -Fq "repo=$ci_repo" "$sec7_out"
assert_sec7_ci_ok "8v-relative-script" "$sec7_out" "$sec7_err"

# Hoisted bootstrap_path() unset/empty/relative/leading-colon/'/.'/'/..' PATH fallback to /usr/bin:/bin.
sec7_rel_cwd="$sec7_dir/rel-path-cwd"
sec7_rel_hits="$sec7_dir/rel-path.hits"
make_sec7_decoy_dir "$sec7_rel_cwd" "$sec7_rel_hits" "CWD_DECOY" cat
make_sec7_decoy_dir "$sec7_rel_cwd/relative_bin" "$sec7_rel_hits" "REL_DECOY" cat
rm -f -- "$sec7_rel_hits"

run_sec7_adv none 10 "$sec7_rel_cwd" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "LANG=C.UTF-8" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
[[ "$SEC7_RC" -eq 0 ]]
[[ ! -s "$sec7_rel_hits" ]]
grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"

for bad_path in \
  "" \
  ".:..:relative_bin" \
  ".:..:relative_bin:/usr/bin:/bin" \
  ":/usr/bin:/bin" \
  "$sec7_rel_cwd/." \
  "$sec7_rel_cwd/relative_bin/.."; do
  run_sec7_adv none 10 "$sec7_rel_cwd" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$bad_path" "LANG=C.UTF-8" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
  [[ "$SEC7_RC" -eq 0 ]]
  [[ ! -s "$sec7_rel_hits" ]]
  grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"
done

# 8w. Timeout-guarded pure-Bash resolve_exec()/resolve_nonshim()/resolve_python3()
#     decoy rejection (nonexec, dir, 0755 FIFO without hang, mise/asdf/vp symlinks),
#     batched git-mode decoys, --strict optional decoys, env decoy resilience,
#     tracked .gitleaksignore index check, and git + non-git FIFO scan refusal.
printf '#!/usr/bin/env bash\necho "8W_CHILD_OK"\n' > "$ci_repo/tests/offline.sh"
chmod 0755 "$ci_repo/tests/offline.sh"

sec7_shim_real="$sec7_dir/fake-shim-real"
sec7_shim_link_hits="$sec7_dir/shim-link.hits"
mkdir -p -m 700 -- "$sec7_shim_real"
for sname in mise asdf vp; do
  cat > "$sec7_shim_real/$sname" <<EOF
#!${real_bash}
${real_printf} 'SHIM_LINK_HIT:%s:%s\n' "${sname}" "\$0" >> "${sec7_shim_link_hits}"
exit 98
EOF
  chmod 0755 "$sec7_shim_real/$sname"
done
rm -f -- "$sec7_shim_link_hits"

# Decoy-only fail-closed across required tools (no FIFO hangs).
for tool_spec in \
  "python3|Required non-shim tool not found on PATH: python3" \
  "gitleaks|Required tool not found on PATH: gitleaks" \
  "git|Required tool not found on PATH: git" \
  "node|Required tool not found on PATH: node" \
  "jq|Required tool not found on PATH: jq" \
  "flock|Required tool not found on PATH: flock" \
  "find|Required tool not found on PATH: find" \
  "bash|Required tool not found on PATH: bash"; do
  tool_name="${tool_spec%%|*}"
  err_expect="${tool_spec#*|}"
  base_no_tool="$sec7_dir/no-${tool_name}-bin"
  make_sec7_bin_without "$sec7_fx_bin" "$base_no_tool" "$tool_name"

  kinds=(nonexec dir fifo mise)
  if [[ "$tool_name" == "python3" || "$tool_name" == "gitleaks" || "$tool_name" == "node" || "$tool_name" == "git" ]]; then
    kinds+=(asdf vp shimdir)
  fi

  for kind in "${kinds[@]}"; do
    if [[ "$kind" == "shimdir" ]]; then
      d_dir="$sec7_dir/only-${tool_name}-shimdir/mise/shims"
    else
      d_dir="$sec7_dir/only-${tool_name}-${kind}"
    fi
    mkdir -p -m 700 -- "$d_dir"
    dst="$d_dir/$tool_name"
    case "$kind" in
      nonexec)
        printf '#!%s\nexit 97\n' "$real_bash" > "$dst"
        chmod 0644 "$dst"
        ;;
      dir)
        mkdir -p -m 755 -- "$dst"
        ;;
      fifo)
        "$real_mkfifo" -m 0755 "$dst"
        ;;
      mise|asdf|vp)
        ln -s "$sec7_shim_real/$kind" "$dst"
        ;;
      shimdir)
        ln -s "$(readlink -f -- "$sec7_fx_bin/$tool_name")" "$dst"
        ;;
    esac

    run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$d_dir:$base_no_tool" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    [[ "$SEC7_RC" -ne 124 ]]
    [[ "$SEC7_RC" -eq 1 ]]
    [[ ! -s "$sec7_shim_link_hits" ]]
    grep -Fq "$err_expect" "$sec7_err"
  done
done

# Isolated 1-commit git fixture repo for batched git-mode decoys (tests GIT_BIN dir prepend),
# deleted-from-WT tracked .gitleaksignore check, and git-mode FIFO scan refusal.
sec7_git_repo="$sec7_dir/git-repo"
cp -R -- "$ci_repo" "$sec7_git_repo"
(
  cd -- "$sec7_git_repo"
  git init -q
  git config user.name "Test User"
  git config user.email "test@example.invalid"
  git add -A
  git commit -q -m "Initial test fixture"
)

# Batched leading decoys (fifo + nonexec + dir + mise-symlink BEFORE sec7_fx_bin) in git mode.
sec7_lead_fifo="$sec7_dir/lead-fifo"
sec7_lead_nonexec="$sec7_dir/lead-nonexec"
sec7_lead_dir="$sec7_dir/lead-dir"
sec7_lead_mise="$sec7_dir/lead-mise"
mkdir -p -m 700 -- "$sec7_lead_fifo" "$sec7_lead_nonexec" "$sec7_lead_dir" "$sec7_lead_mise"
for lt in python3 gitleaks git node jq flock find env; do
  "$real_mkfifo" -m 0755 "$sec7_lead_fifo/$lt"
  printf '#!%s\nexit 97\n' "$real_bash" > "$sec7_lead_nonexec/$lt"
  chmod 0644 "$sec7_lead_nonexec/$lt"
  mkdir -p -m 755 -- "$sec7_lead_dir/$lt"
  ln -s "$sec7_shim_real/mise" "$sec7_lead_mise/$lt"
done

run_sec7_adv none 30 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" \
  "PATH=$sec7_lead_fifo:$sec7_lead_nonexec:$sec7_lead_dir:$sec7_lead_mise:$sec7_fx_bin" \
  "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -ne 124 ]]
[[ ! -s "$sec7_shim_link_hits" ]]
grep -Fq '8W_CHILD_OK' "$sec7_out"
grep -Fq 'Scanning HEAD commit history with gitleaks...' "$sec7_out"
assert_sec7_ci_ok "8w-batched-git-decoys" "$sec7_out" "$sec7_err"

# Tracked .gitleaksignore deleted from working tree must still be caught via git ls-files -z (Stage 2).
: > "$sec7_git_repo/docs/.gitleaksignore"
git -C "$sec7_git_repo" add -- docs/.gitleaksignore
rm -f -- "$sec7_git_repo/docs/.gitleaksignore"
run_sec7_adv none 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
git -C "$sec7_git_repo" reset -q -- docs/.gitleaksignore
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'Unexpected tracked gitleaks override file in git index' "$sec7_err"

# FIFO inside repo must fail closed without hanging in BOTH git mode and non-git mode (Stage 7).
"$real_mkfifo" -m 0600 "$sec7_git_repo/docs/scan-fifo"
run_sec7_adv none 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
rm -f -- "$sec7_git_repo/docs/scan-fifo"
[[ "$SEC7_RC" -ne 124 ]]
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'refusing non-regular file during secret scan' "$sec7_err"

"$real_mkfifo" -m 0600 "$ci_repo/docs/scan-fifo"
run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
rm -f -- "$ci_repo/docs/scan-fifo"
[[ "$SEC7_RC" -ne 124 ]]
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'refusing non-regular file during secret scan' "$sec7_err"

# --strict optional tool decoys (0755 FIFO & mise symlink) with valid stubs for all earlier checks.
sec7_opt_base="$sec7_dir/opt-base-bin"
mkdir -p -m 700 -- "$sec7_opt_base"
cp -a -- "$sec7_fx_bin"/. "$sec7_opt_base/"
printf '#!%s\nexit 0\n' "$real_bash" > "$sec7_opt_base/qmllint6"
chmod 0755 "$sec7_opt_base/qmllint6"
for opt_spec in \
  "rustfmt|Missing optional CI dependency (renderer/ formatting check) under --strict: rustfmt" \
  "xmllint|Missing optional CI dependency (tests/offline.sh) under --strict: xmllint" \
  "cc|Missing optional CI dependency (tests/offline.sh) under --strict: cc + gio-2.0" \
  "pkg-config|Missing optional CI dependency (tests/offline.sh) under --strict: cc + gio-2.0" \
  "dbus-run-session|Missing optional CI dependency (tests/offline.sh) under --strict: dbus-run-session + python3 gi"; do
  opt_tool="${opt_spec%%|*}"
  opt_expect="${opt_spec#*|}"
  for opt_kind in fifo mise; do
    opt_dir="$sec7_dir/opt-decoy-${opt_tool}-${opt_kind}"
    mkdir -p -m 700 -- "$opt_dir"
    if [[ "$opt_kind" == "fifo" ]]; then
      "$real_mkfifo" -m 0755 "$opt_dir/$opt_tool"
    else
      ln -s "$sec7_shim_real/mise" "$opt_dir/$opt_tool"
    fi
    run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$opt_dir:$sec7_opt_base" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --strict
    [[ "$SEC7_RC" -ne 124 ]]
    [[ "$SEC7_RC" -eq 1 ]]
    [[ ! -s "$sec7_shim_link_hits" ]]
    grep -Fq "$opt_expect" "$sec7_err"
  done
  # Install valid stub for $opt_tool so the next optional tool check is reached non-vacuously.
  if [[ "$opt_tool" == "rustfmt" ]]; then
    printf '#!%s\necho "rustfmt 1.8.0-stub"\n' "$real_bash" > "$sec7_opt_base/$opt_tool"
  else
    printf '#!%s\nexit 0\n' "$real_bash" > "$sec7_opt_base/$opt_tool"
  fi
  chmod 0755 "$sec7_opt_base/$opt_tool"
done

# env decoy resilience: /usr/bin/env beats missing, nonexec, FIFO, dir, mise-symlink, and silent-0 env decoys.
sec7_no_env="$sec7_dir/no-env-bin"
sec7_env_nonexec="$sec7_dir/env-nonexec"
sec7_env_fifo="$sec7_dir/env-fifo"
sec7_env_dir="$sec7_dir/env-dir"
sec7_env_mise="$sec7_dir/env-mise"
sec7_env_silent="$sec7_dir/env-silent"
sec7_env_hits="$sec7_dir/env-decoy.hits"
make_sec7_bin_without "$sec7_fx_bin" "$sec7_no_env" env
mkdir -p -m 700 -- "$sec7_env_nonexec" "$sec7_env_fifo" "$sec7_env_dir" "$sec7_env_mise" "$sec7_env_silent"
printf '#!%s\nexit 0\n' "$real_bash" > "$sec7_env_nonexec/env"
chmod 0644 "$sec7_env_nonexec/env"
"$real_mkfifo" -m 0755 "$sec7_env_fifo/env"
mkdir -p -m 755 -- "$sec7_env_dir/env"
ln -s "$sec7_shim_real/mise" "$sec7_env_mise/env"
cat > "$sec7_env_silent/env" <<EOF
#!${real_bash}
${real_printf} 'ENV_SILENT_HIT\n' >> "${sec7_env_hits}"
exit 0
EOF
chmod 0755 "$sec7_env_silent/env"
rm -f -- "$sec7_env_hits"

for e_spec in \
  "no_env|$sec7_no_env" \
  "nonexec|$sec7_env_nonexec:$sec7_no_env" \
  "fifo|$sec7_env_fifo:$sec7_no_env" \
  "dir|$sec7_env_dir:$sec7_no_env" \
  "mise|$sec7_env_mise:$sec7_no_env" \
  "silent|$sec7_env_silent:$sec7_no_env"; do
  IFS='|' read -r e_lbl e_path <<< "$e_spec"
  run_sec7_hostile smuggle_one none 15 "$ci_repo" "$sec7_hijack" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$e_path" "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -ne 124 ]]
  [[ "$SEC7_RC" -eq 1 ]]
  [[ ! -s "$sec7_hijack" && ! -s "$sec7_env_hits" && ! -s "$sec7_shim_link_hits" ]]
  grep -Fq 'ERROR [ci-local]: refusing residual BASH_FUNC_* environment variable: BASH_FUNC_my-cmd%%' "$sec7_err"
done

# 8x. Dynamic/static env scrub with BASH_XTRACEFD UNSET (NODE_*/BUN_*/NPM_*/npm_*/
#     SHELLCHECK_OPTS/FLEA_*/OMA_*/*_BIN/TMP/TEMP/CI_TMPDIR/CI_WORK sentinel survival,
#     recursion guard unaffected by FLEA_* scrub, adopted caller TMPDIR preservation)
#     and zero-race double-signal SIGTERM+SIGINT cleanup() hygiene (unset & adopted TMPDIR).
sec7_sent_tmp="$sec7_dir/caller-ci-tmpdir"
sec7_sent_work="$sec7_dir/caller-ci-work"
sec7_adopted_tmp="$ci_home/caller-adopted-tmp"
mkdir -p -m 700 -- "$sec7_sent_tmp" "$sec7_sent_work" "$sec7_adopted_tmp"
printf 'keep-tmp\n' > "$sec7_sent_tmp/keep.txt"
printf 'keep-work\n' > "$sec7_sent_work/keep.txt"
printf 'keep-caller\n' > "$sec7_adopted_tmp/caller-keep.txt"

cat > "$ci_repo/tests/offline.sh" <<EOF
#!${real_bash}
set -euo pipefail
"${real_python3}" -I -B - "${sec7_adopted_tmp}" <<'PY'
import os, sys

adopted_tmp = sys.argv[1]
banned = {
    "IFS", "EXECIGNORE", "BASH_COMPAT", "SHELLCHECK_OPTS",
    "_fleet_ci_fd0", "_fleet_ci_fd1", "_fleet_ci_fd2", "_fleet_ci_fd2_closed",
    "_fleet_ci_fn", "_fleet_ci_env", "_fleet_ci_env_bin",
    "_mk_dir", "_mk_rc", "_mk_canon", "_py_rc",
    "SCRIPT_SOURCE", "INVOKED_SCRIPT", "SCRIPT_FILE", "INVOKED_FILE",
    "SCRIPT_PARENT", "INVOKED_PARENT", "SCRIPT_DIR", "INVOKED_DIR",
    "SCRIPT_REPO_PARENT", "SCRIPT_REPO_DIR", "CANON_HOME", "REPO_DIR",
    "CI_TMPDIR", "CI_WORK", "BASE_TMPDIR", "CLEANUP_DONE", "EMPTY_IGNORE", "EMPTY_RUSTFMT",
    "READLINK_BIN", "PYTHON3_BIN", "ENV_BIN", "FIND_BIN", "MKTEMP_BIN", "DIRNAME_BIN", "SORT_BIN",
    "BASH_BIN", "NODE_BIN", "GIT_BIN", "JQ_BIN", "FLOCK_BIN", "GITLEAKS_BIN",
    "RUSTFMT_BIN", "XMLLINT_BIN", "QMLLINT_BIN", "CC_BIN", "PKG_CONFIG_BIN", "DBUS_RUN_SESSION_BIN",
    "TAR_OPTIONS", "UNZIP", "UNZIPOPT", "GZIP", "BZIP", "BZIP2", "XZ_OPT", "XZ_DEFAULTS",
    "DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
    "HYPRLAND_INSTANCE_SIGNATURE", "SWAYSOCK",
    "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE", "DESKTOP_SESSION",
    "TEST_BUS_EXIT", "TEST_HYPR_FAIL_EVAL", "TEST_FT_DIR", "TEST_SB", "PORTAL_TIMEOUT_SECONDS",
}
leaked = []
for k in os.environ:
    if k in banned or k.startswith(("GIT_", "GITLEAKS_", "BUN_", "NPM_", "npm_", "FLEA_", "OMA_")):
        leaked.append(k)
    elif k.startswith("PYTHON") and k != "PYTHONDONTWRITEBYTECODE":
        leaked.append(k)
    elif k.startswith("NODE_") and k != "NODE_OPTIONS":
        leaked.append(k)
assert not leaked, f"8X_ENV_LEAK:{','.join(sorted(leaked))}"
assert os.environ.get("PYTHONDONTWRITEBYTECODE") == "1", "8X_PYDWB_MISSING"
assert os.environ.get("NODE_OPTIONS") == "--max-old-space-size=1024", f"8X_NODE_OPTS:{os.environ.get('NODE_OPTIONS')!r}"
tmpdir = os.environ.get("TMPDIR", "")
assert tmpdir.startswith(adopted_tmp + "/flea-ci-work.") and tmpdir.endswith("/tmp"), f"8X_TMPDIR_NOT_ADOPTED:{tmpdir!r}"
assert os.environ.get("TMP") == tmpdir and os.environ.get("TEMP") == tmpdir, "8X_TMP_TEMP_MISMATCH"
print("8X_ENV_PROBE_OK")
PY
EOF
chmod 0755 "$ci_repo/tests/offline.sh"

run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "TMPDIR=$sec7_adopted_tmp" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$ci_repo" \
  "IFS=a:e:" \
  "TMP=/bad/tmp" "TEMP=/bad/temp" \
  "CI_TMPDIR=$sec7_sent_tmp" "CI_WORK=$sec7_sent_work" "BASE_TMPDIR=/bad/base" \
  "CLEANUP_DONE=1" "EMPTY_IGNORE=/bad/ig" "EMPTY_RUSTFMT=/bad/rf" \
  "SCRIPT_SOURCE=/bad/ss" "INVOKED_SCRIPT=/bad/is" "SCRIPT_FILE=/bad/sf" "INVOKED_FILE=/bad/if" \
  "SCRIPT_PARENT=/bad/sp" "INVOKED_PARENT=/bad/ip" "SCRIPT_DIR=/bad/sd" "INVOKED_DIR=/bad/id" \
  "SCRIPT_REPO_PARENT=/bad/srp" "SCRIPT_REPO_DIR=/bad/srd" "CANON_HOME=/bad/ch" "REPO_DIR=/bad/rd" \
  "_mk_dir=/bad/mk" "_mk_rc=9" "_mk_canon=/bad/mkc" "_py_rc=9" \
  "_fleet_ci_fn=badfn" "_fleet_ci_env=badenv" "_fleet_ci_env_bin=/bad/env" \
  "READLINK_BIN=/bad/rl" "PYTHON3_BIN=/bad/py" "ENV_BIN=/bad/env" "FIND_BIN=/bad/find" \
  "MKTEMP_BIN=/bad/mktemp" "DIRNAME_BIN=/bad/dirname" "SORT_BIN=/bad/sort" \
  "BASH_BIN=/bad/bash" "NODE_BIN=/bad/node" "GIT_BIN=/bad/git" "JQ_BIN=/bad/jq" \
  "FLOCK_BIN=/bad/flock" "GITLEAKS_BIN=/bad/gl" "RUSTFMT_BIN=/bad/rf" \
  "XMLLINT_BIN=/bad/xml" "QMLLINT_BIN=/bad/qml" "CC_BIN=/bad/cc" \
  "PKG_CONFIG_BIN=/bad/pc" "DBUS_RUN_SESSION_BIN=/bad/dbus" \
  "EXECIGNORE=*" "BASH_COMPAT=4.2" "SHELLCHECK_OPTS=--severity=error" \
  "_fleet_ci_fd0=99" "_fleet_ci_fd1=99" "_fleet_ci_fd2=99" "_fleet_ci_fd2_closed=1" \
  "NODE_OPTIONS=--max-old-space-size=99999" "NODE_PATH=/bad/np" "NODE_EXTRA_CA_CERTS=/bad/ca" "NODE_POISON=1" \
  "BUN_INSTALL=/bad/bun" "BUN_POISON=1" "NPM_CONFIG_REGISTRY=http://bad" "npm_config_cache=/bad/npm" \
  "FLEA_BIN=/bad/flea" "FLEA_POISON=1" "OMA_PREVIEW_BIN=/bad/oma" "OMA_POISON=1" \
  "XDG_CURRENT_DESKTOP=bad" "XDG_SESSION_TYPE=bad" "DESKTOP_SESSION=bad" \
  "TAR_OPTIONS=--checkpoint=1" "GZIP=--bad" "UNZIP=-Z" "UNZIPOPT=-Z" "BZIP=-9" "BZIP2=-9" "XZ_OPT=-9" "XZ_DEFAULTS=-9" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
grep -Fq '8X_ENV_PROBE_OK' "$sec7_out"
assert_sec7_ci_ok "8x-env-scrub" "$sec7_out" "$sec7_err"
[[ -f "$sec7_sent_tmp/keep.txt" && -f "$sec7_sent_work/keep.txt" ]]
[[ -f "$sec7_adopted_tmp/caller-keep.txt" ]]
[[ "$(ls -A "$sec7_adopted_tmp")" == "caller-keep.txt" ]]

# Recursion guard (_FLEA_OMADESIGN_CI_ACTIVE_REPO) must remain intact despite FLEA_* scrub.
run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$ci_repo" \
  "_FLEA_OMADESIGN_CI_ACTIVE_REPO=$(readlink -f -- "$ci_repo")" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'Refusing nested recursive invocation' "$sec7_err"

# Deterministic zero-race two-way handshake double-signal (SIGTERM + SIGINT storm during cleanup())
# for BOTH unset caller TMPDIR (cleans CI_WORK + CI_TMPDIR) and adopted caller TMPDIR
# (cleans CI_WORK, preserves caller TMPDIR).
sec7_sig_bin="$sec7_dir/sig-bin"
mkdir -p -m 700 -- "$sec7_sig_bin"
cp -a -- "$sec7_fx_bin"/. "$sec7_sig_bin/"
rm -f -- "$sec7_sig_bin/rm"
sec7_in_cleanup="$sec7_dir/in-cleanup.ready"
sec7_sigint_go="$sec7_dir/sigint-go.ready"
cat > "$sec7_sig_bin/rm" <<EOF
#!${real_bash}
set -euo pipefail
_pause=0
for _a in "\$@"; do
  case "\${_a##*/}" in
    flea-ci-work.*) _pause=1 ;;
  esac
done
if (( _pause == 1 )); then
  : > "${sec7_in_cleanup}.tmp"
  mv -- "${sec7_in_cleanup}.tmp" "${sec7_in_cleanup}"
  _w=0
  while [[ ! -e "${sec7_sigint_go}" ]] && (( _w < 100 )); do
    "${real_sleep}" 0.05
    _w=\$((_w + 1))
  done
fi
exec "${real_rm}" "\$@"
EOF
chmod 0755 "$sec7_sig_bin/rm"

for sig_mode in unset adopted; do
  sec7_sig_home="$sec7_dir/sig-home-${sig_mode}"
  sec7_sig_stage="$sec7_dir/sig-stage-${sig_mode}.ready"
  sec7_sig_caller_tmp="$sec7_sig_home/caller-tmp"
  mkdir -p -m 700 -- "$sec7_sig_home/.cache/keep-sentinel" "$sec7_sig_caller_tmp"
  printf 'keep-cache\n' > "$sec7_sig_home/.cache/keep-sentinel/ok.txt"
  printf 'keep-fifo\n' > "$sec7_sig_caller_tmp/output.fifo"

  cat > "$ci_repo/tests/offline.sh" <<EOF
#!${real_bash}
set -euo pipefail
mkdir -p -m 700 -- "\$TMPDIR/ro-sub"
: > "\$TMPDIR/ro-sub/pinned"
chmod 0500 -- "\$TMPDIR/ro-sub"
${real_printf} '%s\n' "\$TMPDIR" > "${sec7_sig_stage}.tmp"
mv -- "${sec7_sig_stage}.tmp" "${sec7_sig_stage}"
exec "${real_sleep}" 30
EOF
  chmod 0755 "$ci_repo/tests/offline.sh"
  rm -f -- "$sec7_sig_stage" "${sec7_sig_stage}.tmp" \
    "$sec7_in_cleanup" "${sec7_in_cleanup}.tmp" \
    "$sec7_sigint_go" "${sec7_sigint_go}.tmp"

  "$real_python3" -I -B - \
    "$sig_mode" "$real_bash" "$ci_repo/scripts/ci-local.sh" "$sec7_sig_home" \
    "$sec7_sig_bin" "$ci_repo" "$sec7_sig_caller_tmp" "$sec7_sig_stage" \
    "$sec7_in_cleanup" "$sec7_sigint_go" "$sec7_out" "$sec7_err" <<'PY'
import os
import signal
import subprocess
import sys
import time

(
    sig_mode, bash_bin, ci_local, sig_home, sig_bin, ci_repo,
    caller_tmp, stage_ready, in_cleanup_ready, sigint_go, out_path, err_path,
) = sys.argv[1:13]

env = {
    "HOME": sig_home,
    "PATH": sig_bin,
    "LANG": "C.UTF-8",
    "LC_ALL": "C.UTF-8",
    "FLEET_CI_REPO_DIR": ci_repo,
}
if sig_mode == "adopted":
    env["TMPDIR"] = caller_tmp

work_tmp = ""
proc = None
try:
    with open(out_path, "wb") as fout, open(err_path, "wb") as ferr:
        proc = subprocess.Popen(
            [bash_bin, "--", ci_local],
            cwd=ci_repo,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=fout,
            stderr=ferr,
            close_fds=True,
            start_new_session=True,
        )
        deadline = time.monotonic() + 20.0
        while time.monotonic() < deadline:
            if os.path.exists(stage_ready):
                break
            if proc.poll() is not None:
                fout.flush()
                ferr.flush()
                out_s = open(out_path, encoding="utf-8", errors="replace").read()
                err_s = open(err_path, encoding="utf-8", errors="replace").read()
                sys.stderr.write(f"8x({sig_mode}) exited early before Stage 5 ready (rc={proc.returncode})\nout={out_s}\nerr={err_s}\n")
                sys.exit(1)
            time.sleep(0.05)

        if not os.path.exists(stage_ready):
            sys.stderr.write(f"8x({sig_mode}) timed out waiting for Stage 5 ready\n")
            sys.exit(1)

        work_tmp = open(stage_ready, encoding="utf-8").read().strip()
        ci_work = os.path.dirname(work_tmp)
        ro_pinned = os.path.join(work_tmp, "ro-sub", "pinned")
        cache_dir = os.path.join(sig_home, ".cache")
        keep_sentinel = os.path.join(cache_dir, "keep-sentinel", "ok.txt")
        caller_keep = os.path.join(caller_tmp, "output.fifo")

        assert os.path.isdir(ci_work) and os.path.basename(ci_work).startswith("flea-ci-work."), f"bad ci_work={ci_work}"
        assert os.path.isfile(ro_pinned), f"missing ro_pinned={ro_pinned}"
        if sig_mode == "adopted":
            assert ci_work.startswith(caller_tmp + "/flea-ci-work."), f"adopted ci_work mismatch: {ci_work}"
            ci_tmpdirs = []
        else:
            ci_tmpdirs = [
                os.path.join(cache_dir, e)
                for e in os.listdir(cache_dir)
                if e.startswith("flea-omadesign-ci.")
            ]
            assert len(ci_tmpdirs) == 1, f"expected 1 CI_TMPDIR, got {ci_tmpdirs}"

        os.killpg(proc.pid, signal.SIGTERM)

        c_deadline = time.monotonic() + 10.0
        while time.monotonic() < c_deadline:
            if os.path.exists(in_cleanup_ready) or proc.poll() is not None:
                break
            time.sleep(0.01)

        assert os.path.exists(in_cleanup_ready), f"8x({sig_mode}) in-cleanup sentinel never observed"

        # Deliver SIGINT storm while cleanup()'s rm is blocked on the two-way handshake, then release rm.
        for _ in range(2):
            try:
                os.killpg(proc.pid, signal.SIGINT)
            except OSError:
                pass
            time.sleep(0.02)

        with open(sigint_go + ".tmp", "wb"):
            pass
        os.replace(sigint_go + ".tmp", sigint_go)

        rc = proc.wait(timeout=15)
        proc = None

    assert rc == 143, f"8x({sig_mode}) expected exit 143 under SIGTERM+SIGINT, got {rc}"
    for p in ci_tmpdirs + [ci_work]:
        assert not os.path.lexists(p), f"8x({sig_mode}) leaked temp dir: {p}"
    assert sorted(os.listdir(cache_dir)) == ["keep-sentinel"], f"8x({sig_mode}) cache drift: {os.listdir(cache_dir)}"
    assert os.path.isfile(keep_sentinel), f"8x({sig_mode}) keep-sentinel deleted!"
    assert os.path.isdir(caller_tmp) and os.path.isfile(caller_keep), f"8x({sig_mode}) caller TMPDIR mutated!"
    assert sorted(os.listdir(caller_tmp)) == ["output.fifo"], f"8x({sig_mode}) caller TMPDIR drift: {os.listdir(caller_tmp)}"
finally:
    try:
        with open(sigint_go + ".tmp", "wb"):
            pass
        os.replace(sigint_go + ".tmp", sigint_go)
    except OSError:
        pass
    if proc is not None and proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
    if work_tmp and os.path.isdir(os.path.join(work_tmp, "ro-sub")):
        try:
            os.chmod(os.path.join(work_tmp, "ro-sub"), 0o700)
        except OSError:
            pass
PY
done

# Restore 2-line stub before 8y-8aa.
printf '#!/usr/bin/env bash\nexit 0\n' > "$ci_repo/tests/offline.sh"
chmod 0755 "$ci_repo/tests/offline.sh"

# 8y. BASH_FUNC_break%% + /proc/self/fdinfo/2 O_RDONLY FD-2 builtin break,
#     builtin export -n -- IFS, POSIXLY_CORRECT smuggling + die/die_usage/warn under
#     2>&- & EPIPE, pure-Bash git ls-files -z / -z -s, and staged-only GIT_BIN PATH prepend.
sec8_dir="$tmp/ci-sec8"
mkdir -p -m 700 -- "$sec8_dir"

# Silent verifying gitleaks stub for EPIPE tests (avoids Go gitleaks EPIPE exit while verifying
# zero symlinks and staged file contents in gitleaks dir mode).
sec8_epipe_bin="$sec8_dir/epipe-bin"
sec8_epipe_gl_log="$sec8_dir/epipe-gl.log"
make_sec7_bin_without "$sec7_fx_bin" "$sec8_epipe_bin" gitleaks
cat > "$sec8_epipe_bin/gitleaks" <<EOF
#!${real_python3}
import os, sys
if len(sys.argv) >= 2 and sys.argv[1] == "dir":
    scan_root = sys.argv[-1]
    found = []
    for dp, dns, fns in os.walk(scan_root, followlinks=False):
        for n in dns + fns:
            if os.path.islink(os.path.join(dp, n)):
                sys.exit(97)
        for fn in fns:
            found.append(os.path.relpath(os.path.join(dp, fn), scan_root))
    with open("${sec8_epipe_gl_log}", "w", encoding="utf-8") as f:
        f.write("\\n".join(sorted(found)) + "\\n")
sys.exit(0)
EOF
chmod 0755 -- "$sec8_epipe_bin/gitleaks"

# 8y.0a Positive control (Bash >= 5.3): script file (not bash -c) under 2>&- enters
#       /proc/self/fdinfo/2 and bare break is hijacked by BASH_FUNC_break%%.
sec8_pc_break_log="$sec8_dir/pc-break.log"
sec8_pc_break_sh="$sec8_dir/pc-break-fdinfo.sh"
cat > "$sec8_pc_break_sh" <<'EOF'
#!/usr/bin/env bash
saw_flags=0
saw_after=0
if ! { builtin true 9>&2; }; then
  printf 'SKIPPED_FDINFO\n'
elif [[ -r /proc/self/fdinfo/2 ]]; then
  while IFS=$' \t' builtin read -r k v _r; do
    if (( saw_flags == 1 )); then saw_after=1; fi
    if [[ "$k" == "flags:" ]]; then
      saw_flags=1
      break
    fi
  done < /proc/self/fdinfo/2
fi
printf 'FLAGS=%d AFTER=%d\n' "$saw_flags" "$saw_after"
EOF
chmod 0755 -- "$sec8_pc_break_sh"
rm -f -- "$sec8_pc_break_log"
if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
  run_sec7_adv 2 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" \
    "BASH_FUNC_break%%=() { ${real_printf} 'HIJACK_break\n' >> '${sec8_pc_break_log}'; return 0; }" \
    -- "$real_bash" -- "$sec8_pc_break_sh"
  [[ "$SEC7_RC" -eq 0 ]]
  grep -Fxq 'HIJACK_break' "$sec8_pc_break_log"
  grep -Fq 'FLAGS=1 AFTER=1' "$sec7_out"
fi

# 8y.0b Positive control: bare IFS=$' \t\n' retains export attribute when caller exported IFS.
run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" "IFS=a:e:" \
  -- "$real_bash" -c "IFS=\$' \\t\\n'; \"${real_python3}\" -I -B -c 'import os; print(\"IFS_LEAKED=\" + str(\"IFS\" in os.environ))'"
[[ "$SEC7_RC" -eq 0 ]]
grep -Fq 'IFS_LEAKED=True' "$sec7_out"

# 8y.1 Direct #!python3 cat probe (--help) & direct #!python3 node probe (full git-mode CI)
#      under 2>&- + BASH_FUNC_break%% + IFS=a:e: + BASH_XTRACEFD=2|1.
sec8_probe_bin="$sec8_dir/probe-bin"
sec8_cat_ran="$sec8_dir/cat.ran"
sec8_node_ran="$sec8_dir/node.ran"
sec8_child_ran="$sec8_dir/child.ran"
cp -a -- "$sec7_fx_bin" "$sec8_probe_bin"
rm -f -- "$sec8_probe_bin/cat" "$sec8_probe_bin/node"
cat > "$sec8_probe_bin/cat" <<EOF
#!${real_python3}
import errno, fcntl, os, sys
try:
    fcntl.fcntl(2, fcntl.F_GETFD)
    sys.exit(91)
except OSError as exc:
    if exc.errno != errno.EBADF:
        sys.exit(92)
try:
    os.readlink("/proc/self/fd/2")
    sys.exit(93)
except OSError:
    pass
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.exit(94)
    except OSError:
        pass
if "IFS" in os.environ:
    sys.exit(95)
open("${sec8_cat_ran}", "wb").close()
os.execv("${real_cat}", ["${real_cat}"] + sys.argv[1:])
EOF
chmod 0755 -- "$sec8_probe_bin/cat"

cat > "$sec8_probe_bin/node" <<EOF
#!${real_python3}
import errno, fcntl, os, sys
try:
    fcntl.fcntl(2, fcntl.F_GETFD)
    sys.exit(91)
except OSError as exc:
    if exc.errno != errno.EBADF:
        sys.exit(92)
try:
    os.readlink("/proc/self/fd/2")
    sys.exit(93)
except OSError:
    pass
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.exit(94)
    except OSError:
        pass
if "IFS" in os.environ:
    sys.exit(95)
open("${sec8_node_ran}", "wb").close()
os.execv("${node_bin}", ["${node_bin}"] + sys.argv[1:])
EOF
chmod 0755 -- "$sec8_probe_bin/node"

for xfd in 2 1; do
  rm -f -- "$sec8_cat_ran"
  run_sec7_hostile full 2 15 "$sec8_dir" "$sec7_hijack" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec8_probe_bin" "BASH_XTRACEFD=$xfd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --help
  [[ "$SEC7_RC" -ne 124 && "$SEC7_RC" -eq 0 ]]
  [[ ! -s "$sec7_hijack" ]]
  [[ -f "$sec8_cat_ran" ]]
  grep -Fq 'Usage: scripts/ci-local.sh' "$sec7_out"
done

# Commit a benign tracked file with spaces and glob characters in $sec7_git_repo
# to prove pure-Bash git ls-files -z / -z -s handles special characters cleanly.
printf 'benign glob-name file\n' > "$sec7_git_repo/docs/keep * [1].txt"
git -C "$sec7_git_repo" add -- "docs/keep * [1].txt"
git -C "$sec7_git_repo" commit -q -m "Add benign space-glob tracked file"

cat > "$sec7_git_repo/tests/offline.sh" <<EOF
#!${real_bash}
set -euo pipefail
"${real_python3}" -I -B - <<'PY'
import fcntl, os, sys
for fd in range(3, 1024):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        sys.exit(94)
    except OSError:
        pass
if "IFS" in os.environ:
    sys.exit(95)
open("${sec8_child_ran}", "wb").close()
PY
echo "8Y_CHILD_OK"
EOF
chmod 0755 -- "$sec7_git_repo/tests/offline.sh"
rm -f -- "$sec8_node_ran" "$sec8_child_ran"
run_sec7_hostile full 2 30 "$sec7_git_repo" "$sec7_hijack" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec8_probe_bin" "FLEET_CI_REPO_DIR=$sec7_git_repo" "BASH_XTRACEFD=2" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
git -C "$sec7_git_repo" checkout -q -- tests/offline.sh
[[ "$SEC7_RC" -ne 124 ]]
[[ ! -s "$sec7_hijack" ]]
[[ -f "$sec8_node_ran" ]]
[[ -f "$sec8_child_ran" ]]
grep -Fq '8Y_CHILD_OK' "$sec7_out"
assert_sec7_ci_ok "8y-full-fd2-break-ifs" "$sec7_out" "$sec7_err"

# 8y.2 POSIXLY_CORRECT smuggling (1 & ""), die, die_usage, and warn under 2>&- & EPIPE.
for m_mode in fd2 epipe; do
  for sm_mode in smuggle_one smuggle_empty; do
    if [[ "$m_mode" == "fd2" ]]; then
      run_sec7_hostile "$sm_mode" 2 15 "$ci_repo" "$sec7_hijack" "$sec7_out" "$sec7_err" \
        "HOME=$ci_home" "PATH=$sec7_fx_bin" "FLEET_CI_REPO_DIR=$ci_repo" \
        -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    else
      pc_val="1"
      [[ "$sm_mode" == "smuggle_empty" ]] && pc_val=""
      run_sec7_epipe 15 "$ci_repo" "$sec7_out" \
        "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
        "POSIXLY_CORRECT=$pc_val" \
        "BASH_FUNC_my-cmd%%=() { return 0; }" \
        "FLEET_CI_REPO_DIR=$ci_repo" \
        -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    fi
    [[ "$SEC7_RC" -eq 1 ]]
    [[ ! -s "$sec7_out" ]]
  done

  # die (FLEET_CI_SKIP_GITLEAKS=1 -> rc=1) & die_usage (--bogus-flag -> rc=2)
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" "FLEET_CI_SKIP_GITLEAKS=1" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" "FLEET_CI_SKIP_GITLEAKS=1" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  fi
  [[ "$SEC7_RC" -eq 1 ]]

  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --bogus-flag
  else
    run_sec7_epipe 15 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh" --bogus-flag
  fi
  [[ "$SEC7_RC" -eq 2 ]]

  # warn() path (missing optional rustfmt/xmllint/etc. without --strict -> rustfmt=0 & ALL STAGES PASSED)
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 30 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    grep -Fq 'rustfmt=0' "$sec7_out"
    assert_sec7_ci_ok "8y-warn-fd2" "$sec7_out" "$sec7_err"
  else
    run_sec7_epipe 30 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    [[ "$SEC7_RC" -eq 0 ]]
    grep -Fq 'rustfmt=0' "$sec7_out"
    grep -Fq '[ci-local] ALL STAGES PASSED' "$sec7_out"
  fi
done

# 8y.3 Pure-Bash git ls-files -z (pruned .build/.gitleaksignore) & git ls-files -z -s
#      (staged mode-120000 symlink deleted from working tree) under normal, 2>&-, and EPIPE.
mkdir -p -m 700 -- "$sec7_git_repo/.build"
printf 'fake:fp:1\n' > "$sec7_git_repo/.build/.gitleaksignore"
git -C "$sec7_git_repo" add -f -- .build/.gitleaksignore
run_sec7_adv none 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'Unexpected tracked gitleaks override file in git index' "$sec7_err"
for m_mode in fd2 epipe; do
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$sec7_git_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  fi
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'gitleaks override preflight' "$sec7_out"
done
git -C "$sec7_git_repo" rm -q -f -- .build/.gitleaksignore
rm -rf -- "$sec7_git_repo/.build"

# Staged mode-120000 symlink deleted from WT (invisible to find -type l; caught only by git ls-files -z -s).
ln -s /etc/hostname "$sec7_git_repo/docs/tracked-idx-sym"
git -C "$sec7_git_repo" add -- docs/tracked-idx-sym
rm -f -- "$sec7_git_repo/docs/tracked-idx-sym"
run_sec7_adv none 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
grep -Fq 'Tracked git symlinks (mode 120000) are forbidden' "$sec7_err"
for m_mode in fd2 epipe; do
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$sec7_git_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  fi
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'repo symlink hygiene' "$sec7_out"
done
git -C "$sec7_git_repo" reset -q -- docs/tracked-idx-sym

# Non-vacuous ${GIT_BIN%/*} PATH prepend: stage synthetic token ONLY in git index
# (working tree overwritten with benign text so ONLY gitleaks git --staged catches it),
# with a leading silent exit-0 mise-symlinked git decoy ahead of $sec7_fx_bin on PATH.
sec8_decoy_git_real="$sec8_dir/decoy-git-real"
sec8_decoy_git_dir="$sec8_dir/decoy-git-ahead"
sec8_decoy_git_hits="$sec8_dir/decoy-git.hits"
mkdir -p -m 700 -- "$sec8_decoy_git_real" "$sec8_decoy_git_dir"
cat > "$sec8_decoy_git_real/mise" <<EOF
#!${real_bash}
${real_printf} 'GIT_DECOY_HIT:%s\n' "\$*" >> "${sec8_decoy_git_hits}"
exit 0
EOF
chmod 0755 -- "$sec8_decoy_git_real/mise"
ln -s "$sec8_decoy_git_real/mise" "$sec8_decoy_git_dir/git"
rm -f -- "$sec8_decoy_git_hits"

p1="ghp"; p2="q8R7s6T5u4V3"; p3="w2X1y0Z9a8B7"; p4="c6D5e4F3g2H1"
printf 'staged_only_token=%s_%s%s%s\n' "$p1" "$p2" "$p3" "$p4" > "$sec7_git_repo/docs/staged-only-secret.txt"
git -C "$sec7_git_repo" add -- docs/staged-only-secret.txt
printf 'benign working tree text\n' > "$sec7_git_repo/docs/staged-only-secret.txt"
if [[ -n "$real_gitleaks" ]]; then
  run_sec7_adv none 30 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec8_decoy_git_dir:$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$sec7_git_repo" \
    -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  git -C "$sec7_git_repo" reset -q HEAD -- docs/staged-only-secret.txt
  rm -f -- "$sec7_git_repo/docs/staged-only-secret.txt"
  [[ "$SEC7_RC" -eq 1 ]]
  [[ ! -s "$sec8_decoy_git_hits" ]]
  grep -Fq 'Scanning staged changes with gitleaks...' "$sec7_out"
  grep -Fq 'leaks found' "$sec7_err"
else
  sec8_verify_gl_bin="$sec8_dir/verify-gl-path-bin"
  make_sec7_bin_without "$sec7_fx_bin" "$sec8_verify_gl_bin" gitleaks
  cat > "$sec8_verify_gl_bin/gitleaks" <<EOF
#!${real_python3}
import os, sys
if len(sys.argv) >= 2 and sys.argv[1] == "git":
    first_dir = os.environ.get("PATH", "").split(":")[0]
    if first_dir != "${sec8_verify_gl_bin}":
        sys.exit(96)
sys.exit(0)
EOF
  chmod 0755 -- "$sec8_verify_gl_bin/gitleaks"
  run_sec7_adv none 30 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec8_decoy_git_dir:$sec8_verify_gl_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$sec7_git_repo" \
    -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  git -C "$sec7_git_repo" reset -q HEAD -- docs/staged-only-secret.txt
  rm -f -- "$sec7_git_repo/docs/staged-only-secret.txt"
  [[ "$SEC7_RC" -eq 0 ]]
  [[ ! -s "$sec8_decoy_git_hits" ]]
  grep -Fq 'Scanning staged changes with gitleaks...' "$sec7_out"
fi

# 8z. Direct os.write(2, ...) CPython 120 hardening across ALL inline Python blocks
#     and stderr error stages under BOTH true Bash 5.3 2>&- (EBADF) AND broken-pipe EPIPE.
if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
  sec8_pc_120_sh="$sec8_dir/pc-120-cmdsub.sh"
  cat > "$sec8_pc_120_sh" <<EOF
#!${real_bash}
exec 2>&-
out="\$("${real_python3}" -I -B -c 'import sys; sys.stderr.write("boom\\n"); sys.exit(1)')"
EOF
  chmod 0755 -- "$sec8_pc_120_sh"
  run_sec7_adv 2 10 "$sec8_dir" "$sec7_out" "$sec7_err" "PATH=/usr/bin:/bin" \
    -- "$real_bash" -- "$sec8_pc_120_sh"
  [[ "$SEC7_RC" -eq 120 ]]
fi

run_sec7_epipe 10 "$sec8_dir" "$sec7_out" "PATH=/usr/bin:/bin" \
  -- "$real_python3" -I -B -c 'import sys
try:
    sys.stderr.write("boom\n")
    sys.stderr.flush()
except OSError:
    pass
sys.exit(1)'
[[ "$SEC7_RC" -eq 120 ]]

# Helper fixture for validate_regular_file_py (passes fast Bash -f && ! -L, rejected in Python).
sec8_rf_dir="$sec8_dir/rf-dd"
mkdir -p -m 700 -- "$sec8_rf_dir/real_sub" "$sec8_rf_dir/dd-scripts"
cp -- "$ci_repo/scripts/ci-local.sh" "$sec8_rf_dir/dd-scripts/ci-local.sh"
chmod 0755 -- "$sec8_rf_dir/dd-scripts/ci-local.sh"
ln -s "$sec8_rf_dir/real_sub" "$sec8_rf_dir/sym_sub"

# Dedicated rustfmt-stub overlays so Stage 4 check_rustfmt runs non-vacuously under 2>&- & EPIPE.
sec8_rfmt_fd2_bin="$sec8_dir/rfmt-fd2-bin"
sec8_rfmt_epipe_bin="$sec8_dir/rfmt-epipe-bin"
cp -a -- "$sec7_fx_bin" "$sec8_rfmt_fd2_bin"
cp -a -- "$sec8_epipe_bin" "$sec8_rfmt_epipe_bin"
for rbin in "$sec8_rfmt_fd2_bin" "$sec8_rfmt_epipe_bin"; do
  cat > "$rbin/rustfmt" <<EOF
#!${real_bash}
if [[ "\${1:-}" == "--version" ]]; then
  echo "rustfmt 1.8.0-stub"
fi
exit 0
EOF
  chmod 0755 -- "$rbin/rustfmt"
done

# Direct extracted production copy_for_scan_batch() wrapper (tests zero-symlink leaf refusal,
# symlinked ancestor dir, FIFO, and clean file under 2>&- & EPIPE).
sec8_cb_wrap="$sec8_dir/copy-batch-wrap.sh"
{
  printf '#!%s\nset -euo pipefail\nPYTHON3_BIN="%s"\nREPO_DIR="$1"\nCI_WORK="$2"\nshift 2\n' \
    "$real_bash" "$real_python3"
  "$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^copy_for_scan_batch\(\)\s*\{.*?^PY\n\}", txt, re.M | re.S)
assert m, "copy_for_scan_batch not found"
sys.stdout.write(m.group(0) + "\n")
PY
  printf 'copy_for_scan_batch "$@"\n'
} > "$sec8_cb_wrap"
chmod 0755 -- "$sec8_cb_wrap"

sec8_cb_ext="$sec8_dir/cb-ext"
sec8_cb_repo="$sec8_dir/cb-repo"
sec8_cb_work="$sec8_dir/cb-work"
mkdir -p -m 700 -- "$sec8_cb_ext" "$sec8_cb_repo/realdir" "$sec8_cb_work/wt-scan"
printf 'outside\n' > "$sec8_cb_ext/outside.txt"
printf 'clean\n' > "$sec8_cb_repo/clean.txt"
printf 'inside\n' > "$sec8_cb_repo/realdir/f.txt"
ln -s "$sec8_cb_ext/outside.txt" "$sec8_cb_repo/leaf.link"
ln -s "$sec8_cb_repo/realdir" "$sec8_cb_repo/symdir"
"$real_mkfifo" -m 0600 "$sec8_cb_repo/cb.fifo"

for m_mode in fd2 epipe; do
  # (1) validate_dir_py: TMPDIR=/ and FLEET_CI_REPO_DIR=/ -> exact rc=1 (never 120)
  for bad_pair in "TMPDIR=/|FLEET_CI_REPO_DIR=$ci_repo" "HOME=/|FLEET_CI_REPO_DIR=$ci_repo" "HOME=$ci_home|FLEET_CI_REPO_DIR=/"; do
    kv1="${bad_pair%%|*}"
    kv2="${bad_pair#*|}"
    if [[ "$m_mode" == "fd2" ]]; then
      run_sec7_adv 2 15 "$sec8_dir" "$sec7_out" "$sec7_err" \
        "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "$kv1" "$kv2" \
        -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    else
      run_sec7_epipe 15 "$sec8_dir" "$sec7_out" \
        "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "$kv1" "$kv2" \
        -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    fi
    [[ "$SEC7_RC" -eq 1 ]]
  done

  # (2) validate_regular_file_py: sym_sub/../dd-scripts/ci-local.sh -> exact rc=1 (never 120)
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$sec8_rf_dir" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$sec8_rf_dir/sym_sub/../dd-scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$sec8_rf_dir" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$sec8_rf_dir/sym_sub/../dd-scripts/ci-local.sh"
  fi
  [[ "$SEC7_RC" -eq 1 ]]

  # (3) copy_for_scan_batch end-to-end non-git FIFO -> exact rc=1 (never 120, never 124)
  "$real_mkfifo" -m 0600 "$ci_repo/docs/py120-fifo"
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 20 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 20 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  fi
  rm -f -- "$ci_repo/docs/py120-fifo"
  [[ "$SEC7_RC" -ne 124 && "$SEC7_RC" -eq 1 ]]
  grep -Fq 'gitleaks secret scan' "$sec7_out"
  ! grep -Fq 'with gitleaks dir' "$sec7_out"

  # (4) copy_for_scan_batch end-to-end git FIFO -> exact rc=1 (never 120, never 124)
  "$real_mkfifo" -m 0600 "$sec7_git_repo/docs/py120-fifo"
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 20 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 20 "$sec7_git_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$sec7_git_repo" \
      -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
  fi
  rm -f -- "$sec7_git_repo/docs/py120-fifo"
  [[ "$SEC7_RC" -ne 124 && "$SEC7_RC" -eq 1 ]]
  grep -Fq 'gitleaks secret scan' "$sec7_out"
  ! grep -Fq 'with gitleaks dir' "$sec7_out"

  # (5) Direct extracted copy_for_scan_batch unit probe: leaf symlink, ancestor symlink, FIFO -> rc=1; clean -> rc=0 stdout '1'
  for cb_case in "leaf.link|1" "symdir/f.txt|1" "cb.fifo|1" "clean.txt|0"; do
    cb_rel="${cb_case%%|*}"
    cb_exp="${cb_case#*|}"
    rm -rf -- "$sec8_cb_work/wt-scan" && mkdir -p -m 700 -- "$sec8_cb_work/wt-scan"
    printf '%s\0' "$cb_rel" > "$sec8_cb_work/list.nul"
    if [[ "$m_mode" == "fd2" ]]; then
      run_sec7_adv 2 10 "$sec8_cb_repo" "$sec7_out" "$sec7_err" \
        "PATH=/usr/bin:/bin" \
        -- "$real_bash" -- "$sec8_cb_wrap" "$sec8_cb_repo" "$sec8_cb_work" "" "$sec8_cb_work/list.nul"
    else
      run_sec7_epipe 10 "$sec8_cb_repo" "$sec7_out" \
        "PATH=/usr/bin:/bin" \
        -- "$real_bash" -- "$sec8_cb_wrap" "$sec8_cb_repo" "$sec8_cb_work" "" "$sec8_cb_work/list.nul"
    fi
    [[ "$SEC7_RC" -ne 124 && "$SEC7_RC" -eq "$cb_exp" ]]
    if [[ "$cb_exp" -eq 0 ]]; then
      [[ "$(<"$sec7_out")" == "1" ]]
    fi
  done

  # (6) check_repo_symlinks (untracked symlink) under 2>&- & EPIPE -> exact rc=1
  ln -s /etc/hostname "$ci_repo/docs/py120-sym.txt"
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  fi
  rm -f -- "$ci_repo/docs/py120-sym.txt"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'repo symlink hygiene' "$sec7_out"

  # (7) check_no_gitleaks_overrides (nested .gitleaks.toml) under 2>&- & EPIPE -> exact rc=1
  : > "$ci_repo/docs/.gitleaks.toml"
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 15 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  fi
  rm -f -- "$ci_repo/docs/.gitleaks.toml"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'gitleaks override preflight' "$sec7_out"

  # (8) check_rustfmt (unexpected renderer/extra.rs with rustfmt-stub overlay) under 2>&- & EPIPE -> exact rc=1
  printf 'fn extra() {}\n' > "$ci_repo/renderer/extra.rs"
  if [[ "$m_mode" == "fd2" ]]; then
    run_sec7_adv 2 20 "$ci_repo" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec8_rfmt_fd2_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  else
    run_sec7_epipe 20 "$ci_repo" "$sec7_out" \
      "HOME=$ci_home" "PATH=$sec8_rfmt_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  fi
  rm -f -- "$ci_repo/renderer/extra.rs"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'rustfmt --edition 2024 --check (renderer/)' "$sec7_out"
done

# Clean full CI pass under EPIPE (verifying stub confirms README.md staged & zero symlinks)
# and under 2>&- (real gitleaks on git repo).
rm -f -- "$sec8_epipe_gl_log"
run_sec7_epipe 30 "$ci_repo" "$sec7_out" \
  "HOME=$ci_home" "PATH=$sec8_epipe_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 0 ]]
[[ -s "$sec8_epipe_gl_log" ]]
grep -Fq 'README.md' "$sec8_epipe_gl_log"
grep -Fq '[ci-local] ALL STAGES PASSED' "$sec7_out"

run_sec7_adv 2 30 "$sec7_git_repo" "$sec7_out" "$sec7_err" \
  "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$sec7_git_repo" \
  -- "$real_bash" -- "$sec7_git_repo/scripts/ci-local.sh"
assert_sec7_ci_ok "8z-clean-git-fd2" "$sec7_out" "$sec7_err"

# 8aa. Non-vacuous hostile mktemp _mk_dir validation (CI_TMPDIR + CI_WORK + call-2 cleanup),
#      '..' symlink-traversal closure (validate_dir_py + validate_regular_file_py) + clean ../
#      positive controls, resolve_nonshim /./ & /../ end-to-end + extracted unit probe, & hygiene.
sec8_mk_dir="$sec8_dir/mktemp-tests"
sec8_mk_bin="$sec8_mk_dir/mk-bin"
sec8_mk_home="$sec8_mk_dir/home"
sec8_mk_adopted="$sec8_mk_home/adopted-tmp"
sec8_mk_sent="$sec8_mk_dir/sentinel"
sec8_mk_counter="$sec8_mk_dir/mk.count"
mkdir -p -m 700 -- "$sec8_mk_dir" "$sec8_mk_home/.cache" "$sec8_mk_adopted" "$sec8_mk_sent"
printf 'KEEP_SENTINEL\n' > "$sec8_mk_sent/keep.txt"
make_sec7_bin_without "$sec7_fx_bin" "$sec8_mk_bin" mktemp
cat > "$sec8_mk_bin/mktemp" <<EOF
#!${real_bash}
set -euo pipefail
n=0
if [[ -f "${sec8_mk_counter}" ]]; then
  read -r n < "${sec8_mk_counter}" || n=0
fi
n=\$((n + 1))
printf '%d\n' "\$n" > "${sec8_mk_counter}"
if (( n != \${SEC8_MK_TARGET_CALL:-1} )); then
  exec "${real_mktemp}" "\$@"
fi
if [[ "\${SEC8_MK_MODE:-}" == "fail_after_create" ]]; then
  mkdir -p -m 700 -- "\${SEC8_MK_OUT}"
  printf '%s\n' "\${SEC8_MK_OUT}"
  exit 1
fi
printf '%s\n' "\${SEC8_MK_OUT}"
exit 0
EOF
chmod 0755 -- "$sec8_mk_bin/mktemp"

run_sec8_mk_case() {
  local label="$1" parent="$2" prefix="$3" target_call="$4"
  shift 4
  local -a extra_env=("$@")

  local p_x="$parent/${prefix}x"
  local p_sym="$parent/${prefix}sym"
  local p_nl="$parent/${prefix}a"$'\n'"b"
  local p_fail="$parent/${prefix}failrc"
  local p_sent_local="$parent/keep-local"
  mkdir -p -m 700 -- "$p_x" "$p_nl" "$p_sent_local"
  printf 'KEEP_LOCAL\n' > "$p_sent_local/keep.txt"
  ln -sfn "$sec8_mk_sent" "$p_sym"

  local p_spec p_name rest_p mk_mode payload got_n
  for p_spec in \
    "sentinel|normal|$sec8_mk_sent" \
    "traversal|normal|${p_x}/../keep-local" \
    "trailing_slash_sym|normal|${p_sym}/" \
    "embedded_nl|normal|${p_nl}" \
    "fail_rc|fail_after_create|${p_fail}"; do
    p_name="${p_spec%%|*}"
    rest_p="${p_spec#*|}"
    mk_mode="${rest_p%%|*}"
    payload="${rest_p#*|}"
    rm -f -- "$sec8_mk_counter"
    rm -rf -- "$p_fail"
    run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
      "PATH=$sec8_mk_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
      "SEC8_MK_TARGET_CALL=$target_call" \
      "SEC8_MK_MODE=$mk_mode" \
      "SEC8_MK_OUT=$payload" \
      "${extra_env[@]}" \
      -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
    [[ "$SEC7_RC" -eq 1 ]]
    got_n="$(cat -- "$sec8_mk_counter" 2>/dev/null || echo 0)"
    [[ "$got_n" -eq "$target_call" ]]
    [[ -f "$sec8_mk_sent/keep.txt" ]]
    [[ -f "$p_sent_local/keep.txt" ]]
    rm -rf -- "$p_fail"
  done
  rm -f -- "$p_sym"
  rm -rf -- "$p_x" "$p_nl" "$p_sent_local"
}

# Site 1: CI_TMPDIR (TMPDIR unset, call 1)
run_sec8_mk_case "CI_TMPDIR" "$sec8_mk_home/.cache" "flea-omadesign-ci." 1 "HOME=$sec8_mk_home"
[[ -z "$(ls -A -- "$sec8_mk_home/.cache")" ]]

# Site 2: CI_WORK (adopted TMPDIR inside HOME, call 1)
run_sec8_mk_case "CI_WORK" "$sec8_mk_adopted" "flea-ci-work." 1 "HOME=$sec8_mk_home" "TMPDIR=$sec8_mk_adopted"
[[ -z "$(ls -A -- "$sec8_mk_adopted")" ]]
[[ -z "$(ls -A -- "$sec8_mk_home/.cache")" ]]

# Site 2 Call-2 failure (unset TMPDIR, target_call=2): Call 1 CI_TMPDIR must still be cleaned by cleanup()
# while external sentinel returned on Call 2 survives untouched.
rm -f -- "$sec8_mk_counter"
run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
  "HOME=$sec8_mk_home" "PATH=$sec8_mk_bin" "LANG=C.UTF-8" "FLEET_CI_REPO_DIR=$ci_repo" \
  "SEC8_MK_TARGET_CALL=2" "SEC8_MK_MODE=normal" "SEC8_MK_OUT=$sec8_mk_sent" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
[[ "$(cat -- "$sec8_mk_counter" 2>/dev/null || echo 0)" -eq 2 ]]
[[ -f "$sec8_mk_sent/keep.txt" ]]
[[ -z "$(ls -A -- "$sec8_mk_home/.cache")" ]]

# 8aa.2 '..' symlink-traversal closure (validate_dir_py + validate_regular_file_py) & clean ../ controls.
sec8_dd="$sec8_dir/dotdot"
mkdir -p -m 700 -- "$sec8_dd/real_sub" "$sec8_dd/other_sub" "$sec8_dd/dd-scripts"
ln -s "$sec8_dd/real_sub" "$sec8_dd/sym_sub"
cp -- "$ci_repo/scripts/ci-local.sh" "$sec8_dd/dd-scripts/ci-local.sh"
chmod 0755 -- "$sec8_dd/dd-scripts/ci-local.sh"
sec8_dd_repo="$sec8_dd/repo"
cp -R -- "$sec7_git_repo" "$sec8_dd_repo"
printf '#!/usr/bin/env bash\nexit 0\n' > "$sec8_dd_repo/tests/offline.sh"
chmod 0755 -- "$sec8_dd_repo/tests/offline.sh"
git -C "$sec8_dd_repo" add -- tests/offline.sh
git -C "$sec8_dd_repo" commit -q -m "Use 2-line offline stub"

for bad_dd in "$sec8_dd/sym_sub/../repo" "sym_sub/../repo" "./sym_sub/../repo"; do
  run_sec7_adv none 15 "$sec8_dd" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$bad_dd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq "refusing '..' component" "$sec7_err"
done

for bad_scr in \
  "$sec8_dd/sym_sub/../dd-scripts/ci-local.sh" \
  "sym_sub/../dd-scripts/ci-local.sh" \
  "./sym_sub/../dd-scripts/ci-local.sh"; do
  for bopts in "" "bash_source_fullpath"; do
    bopts_env=()
    [[ -n "$bopts" ]] && bopts_env=("BASHOPTS=$bopts")
    run_sec7_adv none 15 "$sec8_dd" "$sec7_out" "$sec7_err" \
      "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
      "FLEET_CI_REPO_DIR=$sec8_dd_repo" \
      "${bopts_env[@]+"${bopts_env[@]}"}" \
      -- "$real_bash" -- "$bad_scr"
    [[ "$SEC7_RC" -eq 1 ]]
    grep -Fq "refusing '..' component" "$sec7_err"
  done
done

# Clean leading ../ and ./../ positive controls from sibling other_sub MUST pass.
for good_dd in "../repo" "./../repo"; do
  run_sec7_adv none 30 "$sec8_dd/other_sub" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$good_dd" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  assert_sec7_ci_ok "8aa-clean-rel-repo" "$sec7_out" "$sec7_err"
done
for good_dd in "../dd-scripts/ci-local.sh" "./../dd-scripts/ci-local.sh"; do
  run_sec7_adv none 30 "$sec8_dd/other_sub" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=$sec7_fx_bin" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$sec8_dd_repo" \
    -- "$real_bash" -- "$good_dd"
  assert_sec7_ci_ok "8aa-clean-rel-script" "$sec7_out" "$sec7_err"
done

# 8aa.3 resolve_nonshim /./ & /../ rejection: BOTH end-to-end (fail-closed & skip-to-real)
#       AND direct extracted-function unit probe bypassing bootstrap_path().
sec8_dot_hits="$sec8_dir/dot-decoy.hits"
sec8_dot_decoy="$sec8_dir/dot-decoy/sub"
make_sec7_decoy_dir "$sec8_dot_decoy" "$sec8_dot_hits" "DOT_DECOY" python3 git gitleaks node jq flock find
rm -f -- "$sec8_dot_hits"

for dot_path_seg in "$sec8_dir/dot-decoy/./sub" "$sec8_dir/dot-decoy/sub/../sub"; do
  run_sec7_adv none 15 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=${dot_path_seg}:${sec7_no_py_bin}" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq 'Required non-shim tool not found on PATH: python3' "$sec7_err"
  [[ ! -s "$sec8_dot_hits" ]]

  run_sec7_adv none 30 "$ci_repo" "$sec7_out" "$sec7_err" \
    "HOME=$ci_home" "PATH=${dot_path_seg}:${sec7_fx_bin}" "LANG=C.UTF-8" \
    "FLEET_CI_REPO_DIR=$ci_repo" \
    -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
  [[ ! -s "$sec8_dot_hits" ]]
  assert_sec7_ci_ok "8aa-dot-path-skip" "$sec7_out" "$sec7_err"
done

sec8_res_probe="$sec8_dir/resolver-unit.sh"
{
  printf '#!%s\nset -euo pipefail\n' "$real_bash"
  "$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
for fn in ("_init_readlink_bin", "is_valid_nonshim_bin", "resolve_nonshim"):
    m = re.search(rf"^{fn}\(\)\s*\{{.*?^\}}", txt, re.M | re.S)
    assert m, f"{fn} not found"
    sys.stdout.write(m.group(0) + "\n")
PY
  cat <<EOF
_init_readlink_bin
PATH="${sec8_dir}/dot-decoy/./sub:${sec8_dir}/dot-decoy/sub/../sub:${sec7_fx_bin}"
got="\$(resolve_nonshim python3)"
[[ "\$got" == "${sec7_fx_bin}/python3" ]] || { echo "BAD_SKIP:\$got" >&2; exit 1; }
PATH="${sec8_dir}/dot-decoy/./sub:${sec8_dir}/dot-decoy/sub/../sub"
if resolve_nonshim python3 >/dev/null 2>&1; then
  echo "BAD_ALLOW_DOT" >&2
  exit 1
fi
if is_valid_nonshim_bin "${sec8_dir}/dot-decoy/./sub/python3" || is_valid_nonshim_bin "${sec8_dir}/dot-decoy/sub/../sub/python3"; then
  echo "BAD_IS_VALID" >&2
  exit 1
fi
echo "RESOLVER_DOT_OK"
EOF
} > "$sec8_res_probe"
chmod 0755 -- "$sec8_res_probe"
run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" "PATH=/usr/bin:/bin" \
  -- "$real_bash" -- "$sec8_res_probe"
[[ "$SEC7_RC" -eq 0 ]]
grep -Fq 'RESOLVER_DOT_OK' "$sec7_out"
[[ ! -s "$sec8_dot_hits" ]]

# Restore 2-line stub before 8ab-8ae regressions.
printf '#!/usr/bin/env bash\nexit 0\n' > "$ci_repo/tests/offline.sh"
chmod 0755 "$ci_repo/tests/offline.sh"

# 8ab. Bidirectional _mk_dir repo-overlap containment across BOTH cleanup-owned mktemp -d sites
#      (CI_TMPDIR & CI_WORK) and non-vacuous early GIT_BIN /*/* + run_gitleaks_git() validation.
# 8ab.1 Site 1 (CI_TMPDIR, unset TMPDIR, call 1): pre-created wrapper dir containing nested repo.
sec8_ov_tmp_wrap="$sec8_mk_home/.cache/flea-omadesign-ci.wrap"
sec8_ov_tmp_repo="$sec8_ov_tmp_wrap/repo"
mkdir -p -m 700 -- "$sec8_ov_tmp_wrap"
cp -R -- "$ci_repo" "$sec8_ov_tmp_repo"
printf 'KEEP_SITE1_REPO\n' > "$sec8_ov_tmp_repo/keep-repo.txt"
rm -f -- "$sec8_mk_counter"
run_sec7_adv none 15 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "HOME=$sec8_mk_home" "PATH=$sec8_mk_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec8_ov_tmp_repo" \
  "SEC8_MK_TARGET_CALL=1" "SEC8_MK_MODE=normal" "SEC8_MK_OUT=$sec8_ov_tmp_wrap" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
[[ "$(cat -- "$sec8_mk_counter" 2>/dev/null || echo 0)" -eq 1 ]]
grep -Fq 'Refusing TMPDIR overlapping repository directory' "$sec7_err"
[[ -f "$sec8_ov_tmp_repo/keep-repo.txt" ]]
rm -rf -- "$sec8_ov_tmp_wrap"
[[ -z "$(ls -A -- "$sec8_mk_home/.cache")" ]]

# 8ab.1 Site 2 (CI_WORK, adopted TMPDIR inside HOME, call 1): pre-created wrapper dir containing nested repo.
sec8_ov_wrk_wrap="$sec8_mk_adopted/flea-ci-work.wrap"
sec8_ov_wrk_repo="$sec8_ov_wrk_wrap/repo"
mkdir -p -m 700 -- "$sec8_ov_wrk_wrap"
cp -R -- "$ci_repo" "$sec8_ov_wrk_repo"
printf 'KEEP_SITE2_REPO\n' > "$sec8_ov_wrk_repo/keep-repo.txt"
rm -f -- "$sec8_mk_counter"
run_sec7_adv none 15 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "HOME=$sec8_mk_home" "TMPDIR=$sec8_mk_adopted" "PATH=$sec8_mk_bin" "LANG=C.UTF-8" \
  "FLEET_CI_REPO_DIR=$sec8_ov_wrk_repo" \
  "SEC8_MK_TARGET_CALL=1" "SEC8_MK_MODE=normal" "SEC8_MK_OUT=$sec8_ov_wrk_wrap" \
  -- "$real_bash" -- "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 1 ]]
[[ "$(cat -- "$sec8_mk_counter" 2>/dev/null || echo 0)" -eq 1 ]]
grep -Fq 'Refusing CI work directory overlapping repository directory' "$sec7_err"
[[ -f "$sec8_ov_wrk_repo/keep-repo.txt" ]]
rm -rf -- "$sec8_ov_wrk_wrap"
[[ -z "$(ls -A -- "$sec8_mk_adopted")" ]]
[[ -z "$(ls -A -- "$sec8_mk_home/.cache")" ]]

# 8ab.2 Non-vacuous early GIT_BIN /*/* validation on verbatim extracted lines + run_gitleaks_git() spy probe.
sec8_early_git_probe="$sec8_dir/sec8ab-early-git.sh"
{
  printf '#!%s\nset -euo pipefail\n' "$real_bash"
  "$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
m_die = re.search(r"^die\(\)\s*\{.*?^\}", txt, re.M | re.S)
assert m_die, "die() not found"
sys.stdout.write(m_die.group(0) + "\n")
lines = txt.splitlines()
sites = [i for i, l in enumerate(lines) if 'GIT_BIN="$(resolve_nonshim git)"' in l]
assert len(sites) == 1 and sites[0] + 1 < len(lines), f"unexpected resolve_nonshim git sites: {sites}"
sys.stdout.write('resolve_nonshim() {\n  [[ "${1:-}" == "git" ]] || return 1\n  printf "%s" "$PROBE_GIT_RETURN"\n}\n')
sys.stdout.write(lines[sites[0]] + "\n")
sys.stdout.write(lines[sites[0] + 1] + "\n")
sys.stdout.write('printf "EARLY_GIT_OK=%s\\n" "$GIT_BIN"\n')
PY
} > "$sec8_early_git_probe"
chmod 0755 -- "$sec8_early_git_probe"

for bad_git in "/git" "git" ""; do
  run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" "PROBE_GIT_RETURN=$bad_git" \
    -- "$real_bash" -- "$sec8_early_git_probe"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq "Invalid GIT_BIN path: $bad_git" "$sec7_err"
  ! grep -Fq 'EARLY_GIT_OK' "$sec7_out"
done
run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" "PROBE_GIT_RETURN=$sec7_fx_bin/git" \
  -- "$real_bash" -- "$sec8_early_git_probe"
[[ "$SEC7_RC" -eq 0 ]]
grep -Fxq "EARLY_GIT_OK=$sec7_fx_bin/git" "$sec7_out"
rm -f -- "$sec8_early_git_probe"

sec8_rgg_work="$sec8_dir/rgg-work"
sec8_rgg_spy="$sec8_dir/rgg-spy-gitleaks"
sec8_rgg_log="$sec8_dir/rgg-spy.log"
sec8_rgg_probe="$sec8_dir/sec8ab-rgg-probe.sh"
mkdir -p -m 700 -- "$sec8_rgg_work/tmp"
: > "$sec8_rgg_work/empty.gitleaksignore"
cat > "$sec8_rgg_spy" <<EOF
#!${real_bash}
${real_printf} 'PATH=%s ARGS=%s\n' "\${PATH:-}" "\$*" >> "${sec8_rgg_log}"
exit 0
EOF
chmod 0755 -- "$sec8_rgg_spy"
{
  printf '#!%s\nset -euo pipefail\n' "$real_bash"
  "$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
for fn in ("die", "run_gitleaks_git"):
    m = re.search(rf"^{fn}\(\)\s*\{{.*?^\}}", txt, re.M | re.S)
    assert m, f"{fn}() not found"
    sys.stdout.write(m.group(0) + "\n")
PY
  cat <<EOF
ENV_BIN="$sec7_fx_bin/env"
CI_WORK="$sec8_rgg_work"
EMPTY_IGNORE="$sec8_rgg_work/empty.gitleaksignore"
GITLEAKS_BIN="$sec8_rgg_spy"
GIT_BIN="\$PROBE_GIT_BIN"
run_gitleaks_git --staged
EOF
} > "$sec8_rgg_probe"
chmod 0755 -- "$sec8_rgg_probe"

for bad_git in "/git" "git" ""; do
  rm -f -- "$sec8_rgg_log"
  run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
    "PATH=/usr/bin:/bin" "PROBE_GIT_BIN=$bad_git" \
    -- "$real_bash" -- "$sec8_rgg_probe"
  [[ "$SEC7_RC" -eq 1 ]]
  grep -Fq "Invalid GIT_BIN path: $bad_git" "$sec7_err"
  [[ ! -s "$sec8_rgg_log" ]]
done
rm -f -- "$sec8_rgg_log"
run_sec7_adv none 10 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" "PROBE_GIT_BIN=$sec7_fx_bin/git" \
  -- "$real_bash" -- "$sec8_rgg_probe"
[[ "$SEC7_RC" -eq 0 ]]
[[ -s "$sec8_rgg_log" ]]
grep -Fq "PATH=${sec7_fx_bin}:" "$sec8_rgg_log"
rm -rf -- "$sec8_rgg_work" "$sec8_rgg_spy" "$sec8_rgg_log" "$sec8_rgg_probe"

# 8ac. All-4-block 5-mode warnings.showwarning CPython 120 regression matrix +
#      host-independent probe_dbus_gi_py contract verification (epipe, rdonly_fd2, 2>&-, open_fd2).
sec8_warn_driver="$sec8_dir/sec8ac-warn-driver.py"
cat > "$sec8_warn_driver" <<'PY'
import os
import re
import signal
import subprocess
import sys

py_bin, ci_local = sys.argv[1], sys.argv[2]


def fail(msg):
    sys.stderr.write(f"8ac failure: {msg}\n")
    sys.exit(1)


def extract_blocks(path):
    text = open(path, encoding="utf-8").read()
    blocks = []
    for m in re.finditer(r"<<'PY'[^\n]*\n(.*?)\nPY(?=\n|\Z)", text, re.S):
        blocks.append((m.start(), "PY", m.group(1)))
    for m in re.finditer(r"-I -B -c(?:\s*\\\n)?\s+'(.*?)'", text, re.S):
        blocks.append((m.start(), "-c", m.group(1)))
    blocks.sort(key=lambda item: item[0])
    inv_count = len(re.findall(r'"\$PYTHON3_BIN"\s+-I\s+-B\b', text))
    if len(blocks) != 4 or len(blocks) != inv_count:
        fail(f"extracted {len(blocks)} blocks, expected 4, PYTHON3_BIN invocations={inv_count}")
    if any(tag == "-c" for _, tag, _ in blocks):
        fail("unexpected -I -B -c inline Python invocation in scripts/ci-local.sh")
    return [(tag, body) for _, tag, body in blocks]


def run_py(code, mode):
    r_fd = w_fd = rdonly_fd = -1
    stderr_arg = subprocess.PIPE
    preexec = None
    if mode == "epipe":
        r_fd, w_fd = os.pipe()
        os.close(r_fd)
        r_fd = -1
        stderr_arg = w_fd

        def _pre():
            signal.signal(signal.SIGPIPE, signal.SIG_IGN)

        preexec = _pre
    elif mode == "rdonly_fd2":
        rdonly_fd = os.open("/dev/null", os.O_RDONLY)
        stderr_arg = rdonly_fd
    elif mode == "closed_fd2":
        stderr_arg = None

        def _pre():
            try:
                os.close(2)
            except OSError:
                pass

        preexec = _pre
    elif mode == "open_fd2":
        stderr_arg = subprocess.PIPE
    else:
        fail(f"unknown mode: {mode}")

    try:
        proc = subprocess.Popen(
            [py_bin, "-I", "-B", "-c", code],
            env={"PATH": "/usr/bin:/bin"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=stderr_arg,
            close_fds=True,
            start_new_session=True,
            preexec_fn=preexec,
        )
        if w_fd >= 0:
            os.close(w_fd)
            w_fd = -1
        if rdonly_fd >= 0:
            os.close(rdonly_fd)
            rdonly_fd = -1
        try:
            out, err = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            proc.communicate(timeout=5)
            return 124, b"", b"TIMEOUT"
        rc = 128 - proc.returncode if proc.returncode < 0 else proc.returncode
        return rc, out or b"", err or b""
    finally:
        for fd in (r_fd, w_fd, rdonly_fd):
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass


# Positive controls: unhooked warnings.warn() MUST exit 120 under BOTH EPIPE and O_RDONLY FD 2.
pc_code = 'import warnings\nwarnings.simplefilter("always")\nwarnings.warn("unhooked-pc", UserWarning)\n'
for pc_mode in ("epipe", "rdonly_fd2"):
    rc, _, _ = run_py(pc_code, pc_mode)
    if rc != 120:
        fail(f"positive control ({pc_mode}) expected rc=120, got {rc}")

hook_marker = "warnings.showwarning = _showwarning"
blocks = extract_blocks(ci_local)
gi_block = None
for idx, (tag, block) in enumerate(blocks, 1):
    if 'gi.require_version("Gio", "2.0")' in block:
        gi_block = block
    pos = block.find(hook_marker)
    if pos < 0:
        fail(f"block #{idx} ({tag}): missing '{hook_marker}'")
    preamble = block[: pos + len(hook_marker)] + "\n"
    if "sys.argv" in preamble:
        fail(f"block #{idx} ({tag}): sys.argv referenced before warnings.showwarning hook")

    warn_payload = (
        preamble
        + 'warnings.simplefilter("always")\n'
        + 'warnings.warn("flea-ci-warn-probe", UserWarning)\n'
    )
    # Mode 1: EPIPE -> rc == 0 (never 120)
    rc, _, _ = run_py(warn_payload, "epipe")
    if rc != 0:
        fail(f"block #{idx} ({tag}, epipe) expected rc=0, got {rc}")
    # Mode 2: O_RDONLY FD 2 -> rc == 0 (never 120)
    rc, _, _ = run_py(warn_payload, "rdonly_fd2")
    if rc != 0:
        fail(f"block #{idx} ({tag}, rdonly_fd2) expected rc=0, got {rc}")
    # Mode 3: 2>&- (closed FD 2) -> rc == 0 (EBADF caught)
    rc, _, _ = run_py(warn_payload, "closed_fd2")
    if rc != 0:
        fail(f"block #{idx} ({tag}, closed_fd2) expected rc=0, got {rc}")
    # Mode 4: open FD 2 -> rc == 0 & warning emitted on stderr
    rc, _, err = run_py(warn_payload, "open_fd2")
    if rc != 0 or b"flea-ci-warn-probe" not in err:
        fail(f"block #{idx} ({tag}, open_fd2) expected rc=0 & probe on stderr, got rc={rc} err={err!r}")
    # Mode 5: explicit file=io.StringIO() under BOTH open FD 2 (stderr == b"") and EPIPE (rc == 0)
    explicit_payload = (
        preamble
        + "import io as _io\n"
        + "_buf = _io.StringIO()\n"
        + 'warnings.showwarning("flea-ci-explicit-probe", UserWarning, "probe.py", 1, file=_buf)\n'
        + 'assert "flea-ci-explicit-probe" in _buf.getvalue(), f"missing explicit warning: {_buf.getvalue()!r}"\n'
    )
    rc, _, err = run_py(explicit_payload, "open_fd2")
    if rc != 0 or err != b"":
        fail(f"block #{idx} ({tag}, explicit/open_fd2) expected rc=0 & empty stderr, got rc={rc} err={err!r}")
    rc, _, _ = run_py(explicit_payload, "epipe")
    if rc != 0:
        fail(f"block #{idx} ({tag}, explicit/epipe) expected rc=0, got {rc}")

# Host-independent probe_dbus_gi_py contract checks across all 4 FD-2 modes.
if gi_block is None:
    fail("probe_dbus_gi_py block not found among extracted blocks")
base_rc, _, _ = run_py('import gi; gi.require_version("Gio", "2.0"); from gi.repository import Gio, GLib', "open_fd2")
host_gi_expected = 0 if base_rc == 0 else 1
for m_fd2 in ("open_fd2", "epipe", "rdonly_fd2", "closed_fd2"):
    rc, _, _ = run_py(gi_block, m_fd2)
    if rc != host_gi_expected:
        fail(f"probe_dbus_gi_py host parity ({m_fd2}) expected rc={host_gi_expected}, got {rc}")

pos_gi = gi_block.find(hook_marker) + len(hook_marker)
# Missing gi module -> exact rc=1 (never 120) and zero stderr traceback.
missing_gi_code = gi_block[:pos_gi] + '\nsys.modules["gi"] = None\n' + gi_block[pos_gi:]
for m_fd2 in ("open_fd2", "epipe", "rdonly_fd2", "closed_fd2"):
    rc, _, err = run_py(missing_gi_code, m_fd2)
    if rc != 1:
        fail(f"probe_dbus_gi_py missing-gi ({m_fd2}) expected rc=1, got {rc}")
    if m_fd2 == "open_fd2" and err != b"":
        fail(f"probe_dbus_gi_py missing-gi (open_fd2) unexpected stderr={err!r}")

# Warning-emitting fake gi raising ValueError in require_version -> exact rc=1 (never 120),
# warning emitted via direct FD 2 on open_fd2, zero Python traceback.
warn_fail_inject = (
    "\nimport types as _types\n"
    'warnings.simplefilter("always")\n'
    '_fake_gi = _types.ModuleType("gi")\n'
    "def _fake_req(ns, ver):\n"
    '    warnings.warn("flea-gi-probe-warn", DeprecationWarning)\n'
    '    raise ValueError(f"Namespace {ns} not available")\n'
    "_fake_gi.require_version = _fake_req\n"
    'sys.modules["gi"] = _fake_gi\n'
)
warn_fail_gi_code = gi_block[:pos_gi] + warn_fail_inject + gi_block[pos_gi:]
for m_fd2 in ("open_fd2", "epipe", "rdonly_fd2", "closed_fd2"):
    rc, _, err = run_py(warn_fail_gi_code, m_fd2)
    if rc != 1:
        fail(f"probe_dbus_gi_py warn+fail ({m_fd2}) expected rc=1, got {rc}")
    if m_fd2 == "open_fd2":
        if b"flea-gi-probe-warn" not in err or b"Traceback" in err:
            fail(f"probe_dbus_gi_py warn+fail (open_fd2) bad stderr={err!r}")
PY

run_sec7_adv none 45 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" \
  -- "$real_python3" -I -B -- "$sec8_warn_driver" "$real_python3" "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 0 ]]
rm -f -- "$sec8_warn_driver"

# Verbatim extracted probe_dbus_gi_py() shell wrapper with python3 -S (site-packages disabled)
# under 2>&- and EPIPE -> exact rc=1 (never 120).
sec8_py_nosite="$sec8_dir/py-no-site"
sec8_gi_wrap="$sec8_dir/probe-gi-wrap.sh"
cat > "$sec8_py_nosite" <<EOF
#!${real_bash}
exec "${real_python3}" -S "\$@"
EOF
chmod 0755 -- "$sec8_py_nosite"
{
  printf '#!%s\nset -euo pipefail\nPYTHON3_BIN="%s"\n' "$real_bash" "$sec8_py_nosite"
  "$real_python3" -I -B - "$ci_repo/scripts/ci-local.sh" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^probe_dbus_gi_py\(\)\s*\{.*?^PY\n\}", txt, re.M | re.S)
assert m, "probe_dbus_gi_py() not found"
sys.stdout.write(m.group(0) + "\n")
PY
  printf 'probe_dbus_gi_py\n'
} > "$sec8_gi_wrap"
chmod 0755 -- "$sec8_gi_wrap"
if ! "$real_python3" -S -I -B -c 'import gi' >/dev/null 2>&1; then
  run_sec7_adv 2 10 "$sec8_dir" "$sec7_out" "$sec7_err" "PATH=/usr/bin:/bin" \
    -- "$real_bash" -- "$sec8_gi_wrap"
  [[ "$SEC7_RC" -eq 1 ]]
  run_sec7_epipe 10 "$sec8_dir" "$sec7_out" "PATH=/usr/bin:/bin" \
    -- "$real_bash" -- "$sec8_gi_wrap"
  [[ "$SEC7_RC" -eq 1 ]]
fi
rm -f -- "$sec8_py_nosite" "$sec8_gi_wrap"

# 8ad. BaseException/KeyboardInterrupt _safe_close() raw-FD ownership, simultaneous multi-FD
#      nested-finally cascade sweep, and depth-3 fail-closed leaf-symlink verification.
sec8_fd_dir="$sec8_dir/fd-ownership"
mkdir -p -m 700 -- "$sec8_fd_dir"
sec8_fd_driver="$sec8_dir/sec8ad-fd-driver.py"
cat > "$sec8_fd_driver" <<'PY'
import errno
import io
import os
import re
import shutil
import sys
import warnings

fd_dir, ci_local = sys.argv[1], sys.argv[2]


def fail(msg):
    sys.stderr.write(f"8ad failure: {msg}\n")
    sys.exit(1)


def open_fds():
    return {int(x) for x in os.listdir("/proc/self/fd") if x.isdigit()}


def extract_heredoc_after(path, fn_marker):
    text = open(path, encoding="utf-8").read()
    idx = text.find(fn_marker)
    if idx < 0:
        fail(f"{path}: marker not found: {fn_marker}")
    m = re.search(r"<<'PY'[^\n]*\n(.*?)\nPY(?=\n|\Z)", text[idx:], re.S)
    if not m:
        fail(f"{path}: heredoc not found after {fn_marker}")
    return m.group(1)


# 1) Positive control: close-before-swap MUST raise EBADF masking KeyboardInterrupt AND leak next_fd.
def _run_pc():
    pc_root = os.path.join(fd_dir, "pc-swap")
    os.makedirs(os.path.join(pc_root, "a", "b"), exist_ok=True)
    real_close = os.close
    before_pc = open_fds()
    pc_ebadf = False
    leaked = set()
    try:
        def _pc_buggy(root):
            flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
            cur_fd = os.open(root, flags)
            try:
                for part in ("a", "b"):
                    next_fd = os.open(part, flags, dir_fd=cur_fd)
                    os.close(cur_fd)
                    cur_fd = next_fd
            finally:
                os.close(cur_fd)

        close_calls = 0

        def _pc_close(fd):
            nonlocal close_calls
            close_calls += 1
            real_close(fd)
            if close_calls == 1:
                raise KeyboardInterrupt("pc-inject")

        os.close = _pc_close
        try:
            _pc_buggy(pc_root)
        except OSError as exc:
            if exc.errno == errno.EBADF:
                pc_ebadf = True
        finally:
            os.close = real_close
    finally:
        after_pc = open_fds()
        leaked = after_pc - before_pc
        for lfd in leaked:
            try:
                real_close(lfd)
            except OSError:
                pass
        shutil.rmtree(pc_root, ignore_errors=True)

    if not pc_ebadf or not leaked:
        fail(f"close-before-swap positive control failed: pc_ebadf={pc_ebadf} leaked={leaked}")


_run_pc()

cfs_src = extract_heredoc_after(ci_local, "copy_for_scan_batch()")
cfs_code = compile(cfs_src, "flea-omadesign:copy_for_scan_batch", "exec")

t_repo = os.path.join(fd_dir, "repo")
t_scan = os.path.join(fd_dir, "scan")
t_list = os.path.join(fd_dir, "untracked.nul")
t_outside = os.path.join(fd_dir, "outside-secret.txt")
t_sym_list = os.path.join(fd_dir, "sym-untracked.nul")
payload_bytes = b"hello-flea-fd-sweep\n"
os.makedirs(os.path.join(t_repo, "a", "b", "c"), exist_ok=True)
with open(os.path.join(t_repo, "a", "b", "c", "file.txt"), "wb") as f:
    f.write(payload_bytes)
with open(t_list, "wb") as f:
    f.write(b"a/b/c/file.txt\0")
with open(t_outside, "wb") as f:
    f.write(b"outside-sentinel\n")
os.symlink(t_outside, os.path.join(t_repo, "a", "b", "c", "sym.txt"))
with open(t_sym_list, "wb") as f:
    f.write(b"a/b/c/sym.txt\0")


def reset_scan():
    shutil.rmtree(t_scan, ignore_errors=True)
    os.makedirs(t_scan, mode=0o700, exist_ok=True)


def run_cfs(list_path=t_list):
    sys.argv[:] = ["copy_for_scan_batch", t_repo, t_scan, "", list_path]
    exec(cfs_code, {"__name__": "__main__"})


orig_open = os.open
orig_close = os.close
orig_fdopen = os.fdopen
orig_warn = warnings.showwarning
orig_argv = list(sys.argv)
orig_stdout = sys.stdout


def _run_sweeps():
    # 2) Clean baseline on 3-deep a/b/c/file.txt (exact 10 os.open + 8 raw os.close, stdout == "1").
    reset_scan()
    b_opens = 0
    b_closes = 0
    before_b = open_fds()
    buf_b = io.StringIO()

    def _count_open(*a, **kw):
        nonlocal b_opens
        b_opens += 1
        return orig_open(*a, **kw)

    def _count_close(fd):
        nonlocal b_closes
        b_closes += 1
        return orig_close(fd)

    try:
        os.open = _count_open
        os.close = _count_close
        sys.stdout = buf_b
        run_cfs()
    finally:
        os.open = orig_open
        os.close = orig_close
        warnings.showwarning = orig_warn
        sys.argv[:] = orig_argv
        sys.stdout = orig_stdout

    after_b = open_fds()
    staged_file = os.path.join(t_scan, "a", "b", "c", "file.txt")
    if after_b != before_b:
        fail(f"baseline leaked FDs: diff={sorted(after_b - before_b)}")
    if b_opens != 10 or b_closes != 8:
        fail(f"baseline unexpected open/close counts: opens={b_opens} (want 10), closes={b_closes} (want 8)")
    if buf_b.getvalue() != "1":
        fail(f"baseline stdout expected '1', got {buf_b.getvalue()!r}")
    if not os.path.isfile(staged_file) or open(staged_file, "rb").read() != payload_bytes:
        fail("baseline did not stage exact a/b/c/file.txt bytes")

    # 3) Exhaustive KeyboardInterrupt sweep over EVERY os.open (1..10) and EVERY os.close (1..8).
    for kind, limit in (("open", b_opens), ("close", b_closes)):
        for target_n in range(1, limit + 1):
            reset_scan()
            opens = 0
            closes = 0
            injected = False
            ebadf_count = 0
            caught_ki = False
            before_t = open_fds()

            def _inj_open(*a, **kw):
                nonlocal opens, injected
                opens += 1
                if kind == "open" and opens == target_n:
                    injected = True
                    raise KeyboardInterrupt(f"open:{target_n}")
                return orig_open(*a, **kw)

            def _inj_close(fd):
                nonlocal closes, injected, ebadf_count
                closes += 1
                try:
                    orig_close(fd)
                except OSError as exc:
                    if exc.errno == errno.EBADF:
                        ebadf_count += 1
                    raise
                if kind == "close" and closes == target_n:
                    injected = True
                    raise KeyboardInterrupt(f"close:{target_n}")

            try:
                os.open = _inj_open
                os.close = _inj_close
                sys.stdout = io.StringIO()
                try:
                    run_cfs()
                except KeyboardInterrupt:
                    caught_ki = True
            finally:
                os.open = orig_open
                os.close = orig_close
                warnings.showwarning = orig_warn
                sys.argv[:] = orig_argv
                sys.stdout = orig_stdout

            after_t = open_fds()
            if not injected:
                fail(f"{kind} #{target_n}: injection never fired")
            if not caught_ki:
                fail(f"{kind} #{target_n}: KeyboardInterrupt swallowed or masked")
            if ebadf_count != 0:
                fail(f"{kind} #{target_n}: double-close EBADF observed ({ebadf_count})")
            if after_t != before_t:
                fail(f"{kind} #{target_n}: leaked FDs diff={sorted(after_t - before_t)}")

    # 4) Simultaneous multi-FD nested-finally KeyboardInterrupt cascade probe:
    #    - fdopen #1 raises KI when ALL 6 raw FDs are live (dst_fd, leaf_fd, dst_cur_fd, cur_fd, scan_root_fd, root_fd)
    #    - fdopen #2 raises KI after src owns leaf_fd (remaining 5 raw FDs close via nested try/finally)
    for fdopen_call, want_finally_closes in ((1, 6), (2, 5)):
        for ki_close_idx in range(0, want_finally_closes + 1):
            reset_scan()
            fdopen_n = 0
            fdopen_fired = False
            finally_closes = 0
            ebadf_count = 0
            caught_ki = False
            before_m = open_fds()

            def _inj_fdopen(*a, **kw):
                nonlocal fdopen_n, fdopen_fired
                fdopen_n += 1
                if fdopen_n == fdopen_call:
                    fdopen_fired = True
                    raise KeyboardInterrupt(f"fdopen:{fdopen_call}")
                return orig_fdopen(*a, **kw)

            def _inj_finally_close(fd):
                nonlocal finally_closes, ebadf_count
                try:
                    orig_close(fd)
                except OSError as exc:
                    if exc.errno == errno.EBADF:
                        ebadf_count += 1
                    raise
                if fdopen_fired:
                    finally_closes += 1
                    if ki_close_idx == 0 or finally_closes == ki_close_idx:
                        raise KeyboardInterrupt(f"finally-close:{fdopen_call}:{finally_closes}")

            try:
                os.fdopen = _inj_fdopen
                os.close = _inj_finally_close
                sys.stdout = io.StringIO()
                try:
                    run_cfs()
                except KeyboardInterrupt:
                    caught_ki = True
            finally:
                os.fdopen = orig_fdopen
                os.close = orig_close
                warnings.showwarning = orig_warn
                sys.argv[:] = orig_argv
                sys.stdout = orig_stdout

            after_m = open_fds()
            if not fdopen_fired or not caught_ki:
                fail(f"fdopen #{fdopen_call} (ki_close={ki_close_idx}): fired={fdopen_fired} caught_ki={caught_ki}")
            if finally_closes != want_finally_closes:
                fail(
                    f"fdopen #{fdopen_call} (ki_close={ki_close_idx}): "
                    f"finally_closes={finally_closes}, expected {want_finally_closes}"
                )
            if ebadf_count != 0:
                fail(f"fdopen #{fdopen_call} (ki_close={ki_close_idx}): EBADF count={ebadf_count}")
            if after_m != before_m:
                fail(f"fdopen #{fdopen_call} (ki_close={ki_close_idx}): leaked FDs diff={sorted(after_m - before_m)}")

    # 5) Preserved fail-closed leaf-symlink policy at depth 3 (a/b/c/sym.txt):
    #    exercises non-root cur_fd cleanup in stage_one() finally, SystemExit(1), zero EBADF, zero FD leaks.
    reset_scan()
    before_s = open_fds()
    ebadf_s = 0
    exit_code_s = None

    def _track_close_s(fd):
        nonlocal ebadf_s
        try:
            orig_close(fd)
        except OSError as exc:
            if exc.errno == errno.EBADF:
                ebadf_s += 1
            raise

    try:
        os.close = _track_close_s
        sys.stdout = io.StringIO()
        try:
            run_cfs(t_sym_list)
        except SystemExit as exc:
            exit_code_s = exc.code
    finally:
        os.close = orig_close
        warnings.showwarning = orig_warn
        sys.argv[:] = orig_argv
        sys.stdout = orig_stdout

    after_s = open_fds()
    if exit_code_s != 1:
        fail(f"depth-3 leaf-symlink expected SystemExit(1), got {exit_code_s!r}")
    if os.path.lexists(os.path.join(t_scan, "a", "b", "c", "sym.txt")):
        fail("depth-3 leaf-symlink unexpectedly staged a/b/c/sym.txt")
    if ebadf_s != 0 or after_s != before_s:
        fail(f"depth-3 leaf-symlink FD cleanup error: ebadf={ebadf_s} diff={sorted(after_s - before_s)}")


_run_sweeps()
PY

run_sec7_adv none 45 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" \
  -- "$real_python3" -I -B -- "$sec8_fd_driver" "$sec8_fd_dir" "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 0 ]]
rm -rf -- "$sec8_fd_driver" "$sec8_fd_dir"

# 8ae. Comprehensive ast.parse() + compile() + structural invariant audit across scripts/ci-local.sh & hygiene.
sec8_ast_driver="$sec8_dir/sec8ae-ast-audit.py"
cat > "$sec8_ast_driver" <<'PY'
import ast
import re
import sys

ci_local = sys.argv[1]


def die(msg):
    sys.stderr.write(f"8ae audit failure: {msg}\n")
    sys.exit(1)


text = open(ci_local, encoding="utf-8").read()
lines = text.splitlines()

# 1. Post-startup static builtin unset -v -- CDPATH block includes all _fleet_ci_* & _mk_* & _py_rc vars.
m_static = re.search(r"^builtin unset -v -- CDPATH(?:[^\n]*\\\n)*[^\n]*$", text, re.M)
if not m_static:
    die("ci-local.sh: missing post-startup static builtin unset -v -- CDPATH block")
for var_name in (
    "_fleet_ci_fd0", "_fleet_ci_fd1", "_fleet_ci_fd2", "_fleet_ci_fd2_closed",
    "_fleet_ci_fn", "_fleet_ci_env", "_fleet_ci_env_bin",
    "_mk_dir", "_mk_rc", "_mk_canon", "_py_rc",
):
    if not re.search(rf"\b{re.escape(var_name)}\b", m_static.group(0)):
        die(f"ci-local.sh: post-startup static unset block missing {var_name}")

# 2. Per-site proximity check on EVERY GIT_BIN="$(resolve_nonshim git)" site + run_gitleaks_git().
git_sites = [i for i, l in enumerate(lines) if 'GIT_BIN="$(resolve_nonshim git)"' in l]
if len(git_sites) != 1:
    die(f"ci-local.sh: expected exactly 1 resolve_nonshim git site, found {len(git_sites)}")
for idx_l in git_sites:
    window = "\n".join(lines[idx_l : min(len(lines), idx_l + 3)])
    if '[[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]]' not in window:
        die(f"ci-local.sh:{idx_l + 1}: missing GIT_BIN /*/* guard next to resolve_nonshim git")
m_rg = re.search(r"^run_gitleaks_git\(\)\s*\{.*?^\}", text, re.M | re.S)
if not m_rg or '[[ -n "$GIT_BIN" && "$GIT_BIN" == /*/* ]]' not in m_rg.group(0):
    die("ci-local.sh: run_gitleaks_git() missing GIT_BIN /*/* guard")

# 3. Exact 2 bidirectional _mk_dir repo-overlap guards, Site 1 unset _py_rc parity,
#    and scoped Site 2 (flea-ci-work.XXXXXX .. CI_WORK="$_mk_dir") error-path umask restoration.
bidir_matches = re.findall(r'\|\| "\$REPO_DIR" == "\$_mk_dir/"\*', text)
if len(bidir_matches) != 2:
    die(f"ci-local.sh: expected exactly 2 bidirectional _mk_dir repo-overlap guards, found {len(bidir_matches)}")
if text.count("builtin unset -v -- _mk_dir _mk_rc _mk_canon _py_rc") != 2:
    die("ci-local.sh: expected both CI_TMPDIR and CI_WORK sites to unset _mk_dir _mk_rc _mk_canon _py_rc")

s2_start = text.find('"$BASE_TMPDIR/flea-ci-work.XXXXXX"')
s2_end = text.find('CI_WORK="$_mk_dir"', s2_start if s2_start >= 0 else 0)
if s2_start < 0 or s2_end < 0:
    die("ci-local.sh: unable to locate Site 2 CI_WORK mktemp slice")
s2_lines = text[s2_start:s2_end].splitlines()
s2_err_branches = 0
for idx_s2, s2_line in enumerate(s2_lines):
    s2_strip = s2_line.strip()
    if s2_strip.startswith(("die ", "exit ")):
        s2_err_branches += 1
        if idx_s2 == 0 or s2_lines[idx_s2 - 1].strip() != 'umask "$old_umask"':
            die(f"ci-local.sh: Site 2 error branch missing preceding umask restore before: {s2_strip}")
if s2_err_branches != 4:
    die(f"ci-local.sh: Site 2 expected 4 umask-restoring error branches, found {s2_err_branches}")
if '|| "$REPO_DIR" == "$_mk_dir/"*' not in text[s2_start:s2_end]:
    die("ci-local.sh: Site 2 slice missing bidirectional repo-overlap guard")

# 4. Zero unguarded >&2 diagnostics across scripts/ci-local.sh.
for lineno, line in enumerate(lines, 1):
    stripped = line.lstrip()
    if stripped.startswith("#") or ">&2" not in line:
        continue
    if re.search(r"\b9>&2\b|\{_fleet_ci_fd2\}>&2|2>&1|2>&-", line):
        continue
    if not re.search(r"\|\|\s*(builtin\s+)?true\b", line):
        die(f"ci-local.sh:{lineno}: unguarded >&2 diagnostic: {line.strip()}")

# 5. Complete extraction of ALL 4 inline Python blocks: ast.parse(), compile(), uniform
#    warnings.showwarning before sys.argv, zero sys.stderr / string exit, and _safe_close/swap audit.
py_matches = []
for m in re.finditer(r"<<'PY'[^\n]*\n(.*?)\nPY(?=\n|\Z)", text, re.S):
    py_matches.append((m.start(), "PY", m.group(1)))
for m in re.finditer(r"-I -B -c(?:\s*\\\n)?\s+'(.*?)'", text, re.S):
    py_matches.append((m.start(), "-c", m.group(1)))
py_matches.sort(key=lambda item: item[0])
inv_count = len(re.findall(r'"\$PYTHON3_BIN"\s+-I\s+-B\b', text))
if len(py_matches) != 4 or len(py_matches) != inv_count:
    die(f"ci-local.sh: inline Python block mismatch (extracted={len(py_matches)}, expected=4, invocations={inv_count})")
if any(tag == "-c" for _, tag, _ in py_matches):
    die("ci-local.sh: unexpected -I -B -c inline Python invocation")

open_blocks = 0
for idx, (_, tag, block) in enumerate(py_matches, 1):
    try:
        ast.parse(block, filename=f"ci-local.sh#py{idx}:{tag}")
        compile(block, f"ci-local.sh#py{idx}:{tag}", "exec")
    except SyntaxError as exc:
        die(f"ci-local.sh inline Python block #{idx} ({tag}) SyntaxError: {exc}")
    if "sys.stderr" in block:
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) references sys.stderr")
    if re.search(r"SystemExit\s*\(\s*f?['\"]", block) or "raise SystemExit" in block:
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) uses string/raised SystemExit")
    if re.search(r"sys\.exit\s*\(\s*f?['\"]", block):
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) uses string sys.exit")
    if "os.write(2," not in block:
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) missing direct os.write(2, ...)")
    hook_pos = block.find("warnings.showwarning = _showwarning")
    if hook_pos < 0:
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) missing warnings.showwarning = _showwarning")
    if "sys.argv" in block[:hook_pos]:
        die(f"ci-local.sh: inline Python block #{idx} ({tag}) accesses sys.argv before warnings.showwarning hook")
    if "os.open(" in block:
        open_blocks += 1
        m_sc = re.search(
            r"def _safe_close\(fd\):\n\s+if fd >= 0:\n\s+try:\n\s+os\.close\(fd\)\n\s+except OSError:\n\s+pass",
            block,
        )
        if not m_sc:
            die(f"ci-local.sh: os.open() block #{idx} ({tag}) missing OSError-only def _safe_close(fd)")
        if block.count("os.close(") != 1:
            die(f"ci-local.sh: os.open() block #{idx} ({tag}) has {block.count('os.close(')} raw os.close( calls (expected 1)")
        if re.search(r"(?:os\.close|_safe_close)\((cur_fd|dst_cur_fd)\)\s*\n\s*\1\s*=\s*next_", block):
            die(f"ci-local.sh: os.open() block #{idx} ({tag}) contains forbidden close-before-swap pattern")
        if "leaf_fd = os.open(parts[-1], leaf_flags, dir_fd=cur_fd)" not in block:
            die(f"ci-local.sh: os.open() block #{idx} ({tag}) missing O_NOFOLLOW leaf open")
        if "S_ISLNK(st_leaf.st_mode)" in block:
            die(f"ci-local.sh: os.open() block #{idx} ({tag}) must preserve strict fail-closed leaf-symlink policy")

if open_blocks != 1:
    die(f"ci-local.sh: expected exactly 1 os.open() block, found {open_blocks}")
PY

run_sec7_adv none 30 "$sec8_dir" "$sec7_out" "$sec7_err" \
  "PATH=/usr/bin:/bin" \
  -- "$real_python3" -I -B -- "$sec8_ast_driver" "$ci_repo/scripts/ci-local.sh"
[[ "$SEC7_RC" -eq 0 ]]
rm -f -- "$sec8_ast_driver"

# Confirm zero leaked driver/temp dirs across all isolated scratch/cache directories after 8ab-8ae.
[[ ! -e "$sec8_fd_dir" && ! -e "$sec8_warn_driver" && ! -e "$sec8_fd_driver" && ! -e "$sec8_ast_driver" ]]
[[ -z "$(ls -A "$ci_home/.cache")" ]]
[[ -z "$(ls -A "$sec8_mk_home/.cache")" ]]
[[ -z "$(ls -A "$sec8_mk_adopted")" ]]

echo 'ci-local.sh and build.sh regression checks passed.'

echo 'All offline checks passed.'
