import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

class AdapterMismatchError extends Error {
  constructor(message) {
    super(message);
    this.name = 'AdapterMismatchError';
  }
}

function isInsideOrEqual(a, b) {
  const rel = path.relative(a, b);
  return rel === '' || (rel !== '..' && !rel.startsWith(`..${path.sep}`) && !path.isAbsolute(rel));
}

function writeAtomic(target, content) {
  const dir = path.dirname(target);
  const base = path.basename(target);
  const flags = fs.constants.O_WRONLY
    | fs.constants.O_CREAT
    | fs.constants.O_EXCL
    | (fs.constants.O_NOFOLLOW ?? 0);
  let tmp = null;
  let fd = null;
  for (let attempt = 0; attempt < 8; attempt++) {
    const candidate = path.join(dir, `.${base}.${process.pid}.${crypto.randomBytes(12).toString('hex')}.tmp`);
    try {
      fd = fs.openSync(candidate, flags, 0o644);
      tmp = candidate;
      break;
    } catch (err) {
      if (err.code === 'EEXIST') continue;
      throw err;
    }
  }
  if (fd === null || tmp === null) {
    throw new Error(`Could not allocate unique temporary file for ${base}`);
  }
  try {
    try {
      fs.writeFileSync(fd, content);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(tmp, target);
  } catch (err) {
    try { fs.unlinkSync(tmp); } catch {}
    throw err;
  }
}

function makeSubdirsWritable(rootDir) {
  let stat;
  try {
    stat = fs.lstatSync(rootDir);
  } catch {
    return;
  }
  if (stat.isSymbolicLink() || !stat.isDirectory()) return;
  try { fs.chmodSync(rootDir, stat.mode | 0o700); } catch {}
  let entries;
  try {
    entries = fs.readdirSync(rootDir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries) {
    if (entry.isDirectory() && !entry.isSymbolicLink()) {
      makeSubdirsWritable(path.join(rootDir, entry.name));
    }
  }
}

function safeRemoveCreatedDest(dest) {
  try {
    const st = fs.lstatSync(dest);
    if (st.isSymbolicLink() || !st.isDirectory()) return;
    makeSubdirsWritable(dest);
    fs.rmSync(dest, { recursive: true, force: true });
  } catch {}
}

function countOccurrences(text, needle) {
  let count = 0;
  let pos = 0;
  while ((pos = text.indexOf(needle, pos)) !== -1) {
    count++;
    pos += needle.length;
  }
  return count;
}

function assertSafeDestTarget(destRootReal, target, relLabel, { requireExisting = false, missingAsMismatch = false } = {}) {
  const parts = relLabel.split('/').filter(Boolean);
  if (parts.length === 0 || parts.some((p) => p === '.' || p === '..')) {
    throw new Error(`Refusing unsafe target path: ${relLabel}`);
  }

  let cur = destRootReal;
  for (let i = 0; i < parts.length - 1; i++) {
    cur = path.join(cur, parts[i]);
    let dirStat;
    try {
      dirStat = fs.lstatSync(cur);
    } catch (err) {
      if (err.code === 'ENOENT' && missingAsMismatch) {
        throw new AdapterMismatchError(`Flea changed UI layout: missing ${relLabel}.`);
      }
      throw err;
    }
    if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) {
      throw new Error(`Refusing symlinked or non-directory parent in destination: ${relLabel}`);
    }
  }

  const realParent = fs.realpathSync(cur);
  if (!isInsideOrEqual(destRootReal, realParent)) {
    throw new Error(`Refusing target outside destination directory: ${relLabel}`);
  }

  let stat;
  try {
    stat = fs.lstatSync(target);
  } catch (err) {
    if (err.code === 'ENOENT') {
      if (requireExisting) {
        if (missingAsMismatch) {
          throw new AdapterMismatchError(`Flea changed UI layout: missing ${relLabel}.`);
        }
        throw new Error(`Missing target file: ${relLabel}`);
      }
      return;
    }
    throw err;
  }
  if (stat.isSymbolicLink() || !stat.isFile()) {
    throw new Error(`Refusing symlinked or non-regular target file: ${relLabel}`);
  }
  const realTarget = fs.realpathSync(target);
  if (!isInsideOrEqual(destRootReal, realTarget)) {
    throw new Error(`Refusing target outside destination directory: ${relLabel}`);
  }
}

function readPluginAsset(realPlugin, relPath) {
  const parts = relPath.split('/').filter(Boolean);
  if (parts.length === 0 || parts.some((p) => p === '.' || p === '..')) {
    throw new Error(`Refusing unsafe plugin asset path: ${relPath}`);
  }
  let cur = realPlugin;
  for (let i = 0; i < parts.length - 1; i++) {
    cur = path.join(cur, parts[i]);
    const st = fs.lstatSync(cur);
    if (st.isSymbolicLink() || !st.isDirectory()) {
      throw new Error(`Refusing symlinked or non-directory plugin path: ${relPath}`);
    }
  }
  const full = path.join(cur, parts[parts.length - 1]);
  const st = fs.lstatSync(full);
  if (st.isSymbolicLink() || !st.isFile()) {
    throw new Error(`Refusing symlinked or non-regular plugin asset: ${relPath}`);
  }
  const realFile = fs.realpathSync(full);
  if (!isInsideOrEqual(realPlugin, realFile)) {
    throw new Error(`Refusing plugin asset outside plugin directory: ${relPath}`);
  }
  return fs.readFileSync(realFile);
}

function readRequiredUiFile(destRootReal, target, file) {
  assertSafeDestTarget(destRootReal, target, file, { requireExisting: true, missingAsMismatch: true });
  try {
    return fs.readFileSync(target, 'utf8');
  } catch (err) {
    if (err.code === 'ENOENT') {
      throw new AdapterMismatchError(`Flea changed UI layout: missing ${file}.`);
    }
    throw err;
  }
}

function patchFile(destRootReal, destination, file, edits) {
  const target = path.join(destination, file);
  let text = readRequiredUiFile(destRootReal, target, file);
  for (const edit of edits) {
    const count = countOccurrences(text, edit.before);
    if (edit.all) {
      if (count < 1) {
        throw new AdapterMismatchError(`Flea changed ${file}; the Omadesign adapter needs updating.`);
      }
      text = text.replaceAll(edit.before, () => edit.after);
    } else {
      if (count !== 1) {
        throw new AdapterMismatchError(`Flea changed ${file}; the Omadesign adapter needs updating.`);
      }
      text = text.replace(edit.before, () => edit.after);
    }
  }
  assertSafeDestTarget(destRootReal, target, file, { requireExisting: true, missingAsMismatch: true });
  writeAtomic(target, text);
}

let createdDest = null;
try {
  const [source, destination, plugin] = process.argv.slice(2);
  if (!source || !destination || !plugin) {
    throw new Error('Pass packaged UI, output directory, and plugin directory.');
  }

  const realSource = fs.realpathSync(source);
  if (!fs.statSync(realSource).isDirectory()) {
    throw new Error(`Packaged UI source is not a directory: ${source}`);
  }
  const realPlugin = fs.realpathSync(plugin);
  if (!fs.statSync(realPlugin).isDirectory()) {
    throw new Error(`Plugin directory is not a directory: ${plugin}`);
  }

  const resolvedDest = path.resolve(destination);
  const destParent = path.dirname(resolvedDest);
  if (resolvedDest === destParent) {
    throw new Error(`Refusing root directory as destination: ${destination}`);
  }
  const destParentReal = fs.realpathSync(destParent);
  if (!fs.statSync(destParentReal).isDirectory()) {
    throw new Error(`Destination parent is not a directory: ${destParent}`);
  }
  const realDest = path.join(destParentReal, path.basename(resolvedDest));

  if (isInsideOrEqual(realSource, realDest) || isInsideOrEqual(realDest, realSource)) {
    throw new Error('Output directory must not overlap packaged Flea UI.');
  }
  if (isInsideOrEqual(realPlugin, realDest) || isInsideOrEqual(realDest, realPlugin)) {
    throw new Error('Output directory must not overlap plugin directory.');
  }

  try {
    fs.mkdirSync(realDest);
  } catch (err) {
    if (err.code === 'EEXIST') {
      throw new Error(`Destination already exists: ${destination}`);
    }
    throw err;
  }
  createdDest = realDest;

  fs.cpSync(realSource, realDest, { recursive: true, verbatimSymlinks: true });
  const destRootReal = fs.realpathSync(realDest);
  if (destRootReal !== realDest) {
    throw new Error(`Refusing destination resolving through symlink: ${destination}`);
  }

  assertSafeDestTarget(destRootReal, path.join(destRootReal, 'boot', 'shell.qml'), 'boot/shell.qml', {
    requireExisting: true,
    missingAsMismatch: true,
  });

  patchFile(destRootReal, destRootReal, 'js/Kinds.js', [{
    before: 'function quickLookKind(icon, name) {',
    after: 'function quickLookKind(icon, name) {\n    if (/\\.oma$/i.test(name)) return IMAGE'
  }]);
  patchFile(destRootReal, destRootReal, 'js/Facts.js', [{
    before: '    if (kindName === UNKNOWN_KIND) {',
    after: '    if (row && /\\.oma$/i.test(row.n)) return IMAGE\n    if (kindName === UNKNOWN_KIND) {'
  }]);
  patchFile(destRootReal, destRootReal, 'js/Thumbs.js', [{
    before: 'function allowed(row, mode) {',
    after: 'function allowed(row, mode) {\n    if (row && /\\.oma$/i.test(row.n)) return false'
  }]);

  patchFile(destRootReal, destRootReal, 'Preview.qml', [
    {
      before: 'imageLoader.source = root.isImage ? "PreviewImage.qml" : ""',
      after: 'imageLoader.source = root.isImage ? (/\\.oma$/i.test(root.path) ? "PreviewOma.qml" : "PreviewImage.qml") : ""'
    },
    {
      before: 'readonly property int position: (root.isMedia && mediaLoader.item) ? mediaLoader.item.position : 0',
      after: 'readonly property int position: (root.isMedia && mediaLoader.item) ? mediaLoader.item.position : (imageLoader.item && imageLoader.item.renderedFile !== undefined && typeof imageLoader.item.position === "number" && /\\.oma$/i.test(root.path) ? imageLoader.item.position : 0)'
    },
    {
      before: 'readonly property int duration: (root.isMedia && mediaLoader.item) ? mediaLoader.item.duration : 0',
      after: 'readonly property int duration: (root.isMedia && mediaLoader.item) ? mediaLoader.item.duration : (imageLoader.item && imageLoader.item.renderedFile !== undefined && typeof imageLoader.item.duration === "number" && /\\.oma$/i.test(root.path) ? imageLoader.item.duration : 0)'
    },
    {
      before: '    readonly property bool isPdf:',
      after: '    readonly property bool isOmaMotion: /\\.oma$/i.test(root.path) && imageLoader.item !== null && imageLoader.item.renderedFile !== undefined && typeof imageLoader.item.duration === "number" && imageLoader.item.duration > 0\n    readonly property bool isPdf:'
    },
    {
      before: 'if (root.isMedia && mediaLoader.item) mediaLoader.item.togglePlay()',
      after: 'if (root.isMedia && mediaLoader.item) mediaLoader.item.togglePlay(); else if (root.isOmaMotion && typeof imageLoader.item.togglePlay === "function") imageLoader.item.togglePlay()'
    },
    {
      before: 'if (root.isMedia && mediaLoader.item) mediaLoader.item.seekTo(ms)',
      after: 'if (root.isMedia && mediaLoader.item) mediaLoader.item.seekTo(ms); else if (root.isOmaMotion && typeof imageLoader.item.seekTo === "function") imageLoader.item.seekTo(ms)'
    }
  ]);

  patchFile(destRootReal, destRootReal, 'js/Focus.js', [{
    before: 'root.preview.isMedia',
    after: '(root.preview.isMedia || root.preview.isOmaMotion)',
    all: true
  }]);
  patchFile(destRootReal, destRootReal, 'js/PreviewKeys.js', [{
    before: 'root.preview.isMedia',
    after: '(root.preview.isMedia || root.preview.isOmaMotion)',
    all: true
  }]);

  for (const file of ['Row.qml', 'GridTile.qml', 'ColumnRow.qml']) {
    const target = path.join(destRootReal, file);
    const original = readRequiredUiFile(destRootReal, target, file);
    if (!/\broot\.thumb\b/.test(original)) {
      throw new AdapterMismatchError(`Flea changed ${file}'s thumbnail reference.`);
    }
    const anchor = '    property string thumb: ""';
    if (countOccurrences(original, anchor) !== 1) {
      throw new AdapterMismatchError(`Flea changed ${file}'s thumbnail binding.`);
    }
    let text = original.replace(/\broot\.thumb\b/g, 'root.omaThumb');
    const added = `${anchor}
    property string omaPath: ""
    readonly property string omaThumb: omaThumbnail.item ? omaThumbnail.item.file : root.thumb
    Loader {
        id: omaThumbnail
        Accessible.ignored: true
        active: root.visible && root.omaPath.length > 0 && /\\.oma$/i.test(root.omaPath) && ViewState.thumbnailMode !== "off"
        source: "OmaThumbnail.qml"
        onLoaded: {
            item.path = Qt.binding(function () { return root.omaPath })
            item.revision = Qt.binding(function () { return root.row })
        }
    }`;
    text = text.replace(anchor, () => added);
    assertSafeDestTarget(destRootReal, target, file, { requireExisting: true, missingAsMismatch: true });
    writeAtomic(target, text);
  }

  for (const file of ['List.qml', 'GridArea.qml']) {
    patchFile(destRootReal, destRootReal, file, [{
      before: 'row: root.pane.rowFor(listingIndex)',
      after: 'row: root.pane.rowFor(listingIndex)\n        omaPath: row && !row.d ? root.pane.join(root.pane.path, row.n) : ""'
    }]);
  }
  patchFile(destRootReal, destRootReal, 'ColumnPane.qml', [{
    before: 'thumb: root.pane !== null && Thumbs.allowed(row, ViewState.thumbnailMode)',
    after: 'omaPath: root.pane && row && !row.d ? root.pane.join(root.pane.path, row.n) : ""\n            thumb: root.pane !== null && Thumbs.allowed(row, ViewState.thumbnailMode)'
  }]);
  patchFile(destRootReal, destRootReal, 'PickerList.qml', [{
    before: 'row: cell.shownRow',
    after: 'row: cell.shownRow\n            omaPath: row && !row.d && !root.picker.recent && root.picker.path ? (root.picker.path === "/" ? "/" : root.picker.path + "/") + row.n : ""'
  }]);

  patchFile(destRootReal, destRootReal, 'PreviewColumn.qml', [
    {
      before: '    readonly property bool wantsThumb:',
      after: '    readonly property bool oma: /\\.oma$/i.test(root.path)\n    readonly property bool wantsThumb: !root.oma &&'
    },
    {
      before: '            Image {\n                id: frameThumb',
      after: `            Loader {
                id: omaColumn
                z: 1
                anchors.fill: parent
                anchors.margins: Theme.spacing.hairline
                active: root.oma && root.visible && !root.overlayOpen && !root.manualHold && root.selectionCount <= 1
                source: "PreviewOma.qml"
                onLoaded: {
                    item.autoStart = false
                    item.settleMs = 250
                    item.path = Qt.binding(function () { return root.path })
                }
            }
            Image {
                id: frameThumb`
    },
    {
      before: 'visible: root.previewState === Facts.ERROR || (root.previewState === Facts.UNSUPPORTED && !root.thumbShown)',
      after: 'visible: !root.oma && (root.previewState === Facts.ERROR || (root.previewState === Facts.UNSUPPORTED && !root.thumbShown))'
    },
    {
      before: 'if (!root.manualHold && root.noThumbComing && root.previewState === Facts.IMAGE',
      after: 'if (!root.oma && !root.manualHold && root.noThumbComing && root.previewState === Facts.IMAGE'
    },
    {
      before: '    property string path: ""',
      after: '    property string path: ""\n    readonly property var omaPreview: omaColumn.item'
    }
  ]);

  const qmldirPath = path.join(destRootReal, 'qmldir');
  let qmldirText = readRequiredUiFile(destRootReal, qmldirPath, 'qmldir');

  // Copy JS library outside the .qml qmldir registration loop.
  const queueTarget = path.join(destRootReal, 'OmaQueue.js');
  assertSafeDestTarget(destRootReal, queueTarget, 'OmaQueue.js');
  writeAtomic(queueTarget, readPluginAsset(realPlugin, 'ui/OmaQueue.js'));

  for (const file of ['OmaRender.qml', 'OmaThumbnail.qml', 'PreviewOma.qml']) {
    const assetTarget = path.join(destRootReal, file);
    assertSafeDestTarget(destRootReal, assetTarget, file);
    writeAtomic(assetTarget, readPluginAsset(realPlugin, `ui/${file}`));
    qmldirText += `\n${file.slice(0, -4)} 1.0 ${file}\n`;
  }
  assertSafeDestTarget(destRootReal, qmldirPath, 'qmldir', { requireExisting: true, missingAsMismatch: true });
  writeAtomic(qmldirPath, qmldirText);
  createdDest = null;
} catch (err) {
  if (createdDest !== null) {
    safeRemoveCreatedDest(createdDest);
  }
  console.error(`flea-omadesign overlay: ${err.message}`);
  process.exit(err instanceof AdapterMismatchError ? 2 : 1);
}
