// Extract eXIf chunk from a PNG and dump TIFF/EXIF tags (baseline parse).
import { readFileSync } from 'node:fs';
import { inflateSync } from 'node:zlib';

const path = process.argv[2];
const buf = readFileSync(path);
let off = 8;
let exif = null;
while (off < buf.length) {
  const len = buf.readUInt32BE(off);
  const type = buf.toString('ascii', off + 4, off + 8);
  if (type === 'eXIf') {
    exif = buf.subarray(off + 8, off + 8 + len);
    break;
  }
  off += 12 + len;
}
if (!exif) {
  console.log('no eXIf');
  process.exit(0);
}

const le = exif.readUInt16LE(0) === 0x4949;
const u16 = (o) => le ? exif.readUInt16LE(o) : exif.readUInt16BE(o);
const u32 = (o) => le ? exif.readUInt32LE(o) : exif.readUInt32BE(o);
console.log(`byteOrder=${le ? 'II' : 'MM'} magic=${u16(2)}`);
const TYPES = { 1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8 };
function parseIfd(ifdOff, label) {
  const count = u16(ifdOff);
  let exifPtr = -1;
  for (let i = 0; i < count; i++) {
    const e = ifdOff + 2 + i * 12;
    const tag = u16(e);
    const typ = u16(e + 2);
    const n = u32(e + 4);
    const size = (TYPES[typ] || 1) * n;
    const valOff = size <= 4 ? e + 8 : ifdOff + u32(e + 8);
    let val = '';
    if (typ === 2) {
      val = exif.toString('ascii', valOff, valOff + n).replace(/\0+$/, '');
    } else if (typ === 3) {
      val = String(u16(valOff));
    } else if (typ === 4) {
      val = String(u32(valOff));
      if (tag === 0x8769) exifPtr = u32(e + 8);
    } else if (typ === 5) {
      val = `${u32(valOff)}/${u32(valOff + 4)}`;
    } else {
      val = `(${typ}, ${n})`;
    }
    console.log(`[${label}] tag=0x${tag.toString(16).padStart(4, '0')} type=${typ} n=${n} val=${val}`);
  }
  return exifPtr;
}
const exifPtr = parseIfd(u32(4), 'IFD0');
if (exifPtr > 0) parseIfd(exifPtr, 'EXIF');
