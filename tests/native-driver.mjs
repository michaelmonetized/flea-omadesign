import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const file = process.argv[2];
if (!file) {
  throw new Error('Pass the target Ipc.qml file path.');
}

const targetStat = fs.lstatSync(file);
if (targetStat.isSymbolicLink() || !targetStat.isFile()) {
  throw new Error(`Refusing symlinked or non-regular target file: ${file}`);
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

const anchor = '    property var fleaWindow: null';
const text = fs.readFileSync(file, 'utf8');
if (countOccurrences(text, anchor) !== 1) {
  throw new Error('Flea changed Ipc.qml; update the test driver.');
}

const injected = `
    property IpcHandler verification: IpcHandler {
        target: "omaVerification"
        function look(index: int): bool {
            root.pane.cursorIndex = index
            var row = root.pane.rowFor(index)
            if (!row) return false
            root.pane.preview.open(root.pane.join(root.pane.path, row.n), row.i, row.s, root.pane.kindNames[row.k] || "")
            return true
        }
        function closeLook(): bool { root.pane.preview.close(); return true }
        function view(mode: string): bool { root.pane.viewMode = mode; return true }
        function pause(): bool { root.pane.preview.togglePlay(); return true }
        function seek(ms: int): bool { root.pane.preview.seekTo(ms); return true }
        function pick(index: int): bool { root.pane.cursorIndex = index; return true }
        function omaPreviewState(): string {
            var item = root.pane.preview.surfaceItem()
            return JSON.stringify(item && item.renderedFile !== undefined
                ? {file: item.renderedFile, status: item.status, position: item.position, duration: item.duration, frame: item.currentFrame}
                : {})
        }
        function omaColumnState(): string {
            var column = root.pane.previewColumnItem
            var item = column && column.omaPreview
            return JSON.stringify(item ? {file: item.renderedFile, status: item.status, position: item.position, duration: item.duration} : {})
        }
        function omaThumbnailFile(index: int): string {
            var item = root.pane.visibleItemFor(index)
            return item && item.omaThumb !== undefined ? item.omaThumb : ""
        }
        function omaThumbnailState(index: int): string {
            var item = root.pane.visibleItemFor(index)
            return JSON.stringify(item ? {path: item.omaPath, file: item.omaThumb, visible: item.visible, name: item.row ? item.row.n : ""} : {})
        }
    }
${anchor}`;

const updated = text.replace(anchor, () => injected);
const dir = path.dirname(file);
const base = path.basename(file);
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
    fs.writeFileSync(fd, updated);
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(tmp, file);
} catch (err) {
  try { fs.unlinkSync(tmp); } catch {}
  throw err;
}
