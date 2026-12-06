import fs from 'node:fs';
import path from 'node:path';

const [input, output] = process.argv.slice(2);
if (!input || !output) {
  console.error('Usage: node tests/project-fonts.mjs <input.oma> <output.oma>');
  process.exit(2);
}

const inStat = fs.statSync(input);
if (!inStat.isFile()) {
  throw new Error(`Input must be a regular file: ${input}`);
}
const realIn = fs.realpathSync(input);
const resolvedOut = path.resolve(output);
const outParent = path.dirname(resolvedOut);
const outFull = fs.existsSync(outParent)
  ? path.join(fs.realpathSync(outParent), path.basename(resolvedOut))
  : resolvedOut;

if (realIn === outFull) {
  throw new Error('Output path must differ from input path.');
}
const outStat = fs.statSync(output, { throwIfNoEntry: false });
if (outStat && outStat.dev === inStat.dev && outStat.ino === inStat.ino) {
  throw new Error('Output path must not share an inode with input.');
}

const artwork = JSON.parse(fs.readFileSync(input, 'utf8'));
const directory = path.join(path.dirname(output), '.omabrand/fonts');
const pendingWrites = new Map();
let count = 0;

function replace(value) {
  if (Array.isArray(value)) return value.forEach(replace);
  if (!value || typeof value !== 'object') return;
  for (const [key, item] of Object.entries(value)) {
    if (key === 'font' && typeof item === 'string' && !item.startsWith('omatype:')) {
      const stat = fs.statSync(item, { throwIfNoEntry: false });
      if (stat && stat.isFile()) {
        const bytes = fs.readFileSync(item);
        let hash = 0x6c62272e07bb014262b821756295c58dn;
        for (const byte of bytes) {
          hash = BigInt.asUintN(128, (hash ^ BigInt(byte)) * 0x0000000001000000000000000000013bn);
        }
        const id = hash.toString(16).padStart(32, '0');
        pendingWrites.set(path.join(directory, id + path.extname(item)), bytes);
        value[key] = 'omatype:' + id;
        count++;
      }
    } else {
      replace(item);
    }
  }
}

replace(artwork);
if (!count) {
  throw new Error('This fixture needs at least one real text layer with an installed font.');
}

fs.mkdirSync(directory, { recursive: true });
for (const [dest, bytes] of pendingWrites) {
  fs.writeFileSync(dest, bytes);
}
fs.writeFileSync(output, JSON.stringify(artwork));
console.log(`${count} text runs now use archived native project fonts.`);
