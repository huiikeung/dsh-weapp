// Scan PNG chunks of a file: list chunk types, and dump cHRM/gAMA/sRGB/iCCP info.
import { readFileSync } from 'node:fs';

const path = process.argv[2];
const buf = readFileSync(path);
if (buf.readUInt32BE(0) !== 0x89504E47) {
  console.log('not a png');
  process.exit(1);
}
let off = 8;
while (off < buf.length) {
  const len = buf.readUInt32BE(off);
  const type = buf.toString('ascii', off + 4, off + 8);
  let extra = '';
  if (type === 'IHDR') {
    extra = ` ${buf.readUInt32BE(off + 8)}x${buf.readUInt32BE(off + 12)} ` +
      `bitDepth=${buf[off + 16]} colorType=${buf[off + 17]} interlace=${buf[off + 20]}`;
  } else if (type === 'gAMA') {
    extra = ` gamma=${buf.readUInt32BE(off + 8) / 100000}`;
  } else if (type === 'sRGB') {
    extra = ` renderingIntent=${buf[off + 8]}`;
  } else if (type === 'cHRM') {
    const w = (o) => buf.readUInt32BE(o) / 100000;
    extra = ` white=(${w(off + 8)},${w(off + 12)}) r=(${w(off + 16)},${w(off + 20)})` +
      ` g=(${w(off + 24)},${w(off + 28)}) b=(${w(off + 32)},${w(off + 36)})`;
  } else if (type === 'iCCP') {
    const end = buf.indexOf(0, off + 8);
    const name = buf.toString('ascii', off + 8, end);
    extra = ` profileName="${name}"`;
  }
  console.log(`${type} len=${len}${extra}`);
  if (type === 'IEND') break;
  off += 12 + len;
}
