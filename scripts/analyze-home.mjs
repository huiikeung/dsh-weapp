// Decode home.png and print an ASCII "layout map" (block smoothness + luma)
// so we can pick fluid-only sampling regions without viewing the image.
import { readFileSync } from 'node:fs';
import { inflateSync } from 'node:zlib';

// ---------- PNG decode (8-bit RGBA, non-interlaced) ----------
function decodePngRgba(path) {
  const buf = readFileSync(path);
  let off = 8;
  let w = 0, h = 0, colorType = -1, idat = [];
  while (off < buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString('ascii', off + 4, off + 8);
    if (type === 'IHDR') {
      w = buf.readUInt32BE(off + 8); h = buf.readUInt32BE(off + 12);
      colorType = buf[off + 17];
    } else if (type === 'IDAT') {
      idat.push(buf.subarray(off + 8, off + 8 + len));
    } else if (type === 'IEND') break;
    off += 12 + len;
  }
  if (colorType !== 6) throw new Error(`unsupported colorType ${colorType}`);
  const raw = inflateSync(Buffer.concat(idat));
  const bpp = 4, stride = w * bpp;
  const out = new Uint8Array(w * h * 4);
  const prev = new Uint8Array(stride);
  const cur = new Uint8Array(stride);
  let pos = 0;
  for (let y = 0; y < h; y++) {
    const f = raw[pos++];
    for (let i = 0; i < stride; i++) cur[i] = raw[pos + i];
    pos += stride;
    for (let i = 0; i < stride; i++) {
      const a = i >= bpp ? cur[i - bpp] : 0;
      const b = prev[i];
      const c = i >= bpp ? prev[i - bpp] : 0;
      let v = cur[i];
      if (f === 1) v += a;
      else if (f === 2) v += b;
      else if (f === 3) v += (a + b) >> 1;
      else if (f === 4) {
        const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
        v += (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
      } else if (f !== 0) throw new Error(`filter ${f}`);
      cur[i] = v & 0xFF;
    }
    out.set(cur, y * stride);
    prev.set(cur);
  }
  return { w, h, rgba: out };
}

// ---------- main ----------
const path = process.argv[2];
const { w, h, rgba } = decodePngRgba(path);
console.log(`${w}x${h}`);

const luma = new Float32Array(w * h);
for (let i = 0, p = 0; i < w * h; i++, p += 4) {
  luma[i] = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
}
const grad = new Float32Array(w * h);
for (let y = 1; y < h - 1; y++) {
  for (let x = 1; x < w - 1; x++) {
    const i = y * w + x;
    grad[i] = Math.max(Math.abs(luma[i + 1] - luma[i - 1]), Math.abs(luma[i + w] - luma[i - w]));
  }
}

// 16x16 blocks; classify
const B = 16;
const cols = Math.floor(w / B), rows = Math.floor(h / B);
const maxG = new Float32Array(cols * rows);
const meanG = new Float32Array(cols * rows);
const meanL = new Float32Array(cols * rows);
for (let by = 0; by < rows; by++) {
  for (let bx = 0; bx < cols; bx++) {
    let mg = 0, sg = 0, sl = 0, n = 0;
    for (let y = by * B + 1; y < (by + 1) * B - 1; y++) {
      for (let x = bx * B + 1; x < (bx + 1) * B - 1; x++) {
        const i = y * w + x;
        const g = grad[i];
        if (g > mg) mg = g;
        sg += g; sl += luma[i]; n++;
      }
    }
    const bi = by * cols + bx;
    maxG[bi] = mg; meanG[bi] = sg / n; meanL[bi] = sl / n;
  }
}

// ASCII map: '#' high-grad (UI/edges/dots), 'f' dead-flat, '.' smooth fluid, ' ' below y range
console.log('\n== smoothness map (rows of 16px) ==');
for (let by = 0; by < rows; by++) {
  let line = '';
  for (let bx = 0; bx < cols; bx++) {
    const bi = by * cols + bx;
    if (maxG[bi] >= 9) line += '#';
    else if (meanG[bi] < 0.35) line += 'f';
    else line += '.';
  }
  const y0 = (by * B / h * 100).toFixed(0).padStart(2);
  console.log(`${y0}% ${line}`);
}
console.log('\n== luma map (0-9 scale) ==');
for (let by = 0; by < rows; by++) {
  let line = '';
  for (let bx = 0; bx < cols; bx++) {
    const d = Math.min(9, Math.floor(meanL[by * cols + bx] / 24));
    line += String(d);
  }
  const y0 = (by * B / h * 100).toFixed(0).padStart(2);
  console.log(`${y0}% ${line}`);
}
