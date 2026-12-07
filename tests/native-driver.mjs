import fs from 'node:fs';
import path from 'node:path';

const file = process.argv[2];
if (!file) {
  throw new Error('Pass the target Ipc.qml file path.');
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
const tmp = path.join(path.dirname(file), `.${path.basename(file)}.${process.pid}.tmp`);
try {
  fs.writeFileSync(tmp, updated, { mode: 0o644 });
  fs.renameSync(tmp, file);
} catch (err) {
  try { fs.unlinkSync(tmp); } catch {}
  throw err;
}
