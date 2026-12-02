// Pre-build check: new phone frame 0 (offset t0=85.504) top band vs home.png band.
import { readFileSync } from 'node:fs';
import { inflateSync } from 'node:zlib';
import { render } from './generate-flow-frames.mjs';

function decodePngRgba(path) {
  const buf = readFileSync(path);
  let off = 8, w = 0, h = 0, colorType = -1, idat = [];
  while (off < buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString('ascii', off + 4, off + 8);
    if (type === 'IHDR') { w = buf.readUInt32BE(off + 8); h = buf.readUInt32BE(off + 12); colorType = buf[off + 17]; }
    else if (type === 'IDAT') idat.push(buf.subarray(off + 8, off + 8 + len));
    else if (type === 'IEND') break;
    off += 12 + len;
  }
  if (colorType !== 6) throw new Error(`unsupported colorType ${colorType}`);
  const raw = inflateSync(Buffer.concat(idat));
  const bpp = 4, stride = w * bpp;
  const out = new Uint8Array(w * h * 4);
  const prev = new Uint8Array(stride), cur = new Uint8Array(stride);
  let pos = 0;
  for (let y = 0; y < h; y++) {
    const f = raw[pos++];
    for (let i = 0; i < stride; i++) cur[i] = raw[pos + i];
    pos += stride;
    for (let i = 0; i < stride; i++) {
      const a = i >= bpp ? cur[i - bpp] : 0, b = prev[i], c = i >= bpp ? prev[i - bpp] : 0;
      let v = cur[i];
      if (f === 1) v += a; else if (f === 2) v += b; else if (f === 3) v += (a + b) >> 1;
      else if (f === 4) {
        const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
        v += (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
      }
      cur[i] = v & 0xFF;
    }
    out.set(cur, y * stride); prev.set(cur);
  }
  return { w, h, rgba: out };
}

const { w: hw, h: hh, rgba } = decodePngRgba('harmonyos/native-app/.tmp-cmp/ios-home.png');
const homeBand = [[], [], []];
for (let y = 160; y < 240; y++) {
  for (let x = 0; x < hw; x++) {
    const p = (y * hw + x) * 4;
    for (let c = 0; c < 3; c++) homeBand[c].push(rgba[p + c]);
  }
}
function histQuantiles(samples, qs) {
  const hist = new Uint32Array(256);
  for (const v of samples) hist[v]++;
  return qs.map((q) => {
    const target = q * (samples.length - 1);
    let acc = 0, i = 0;
    while (i < 255 && acc + hist[i] <= target) { acc += hist[i]; i++; }
    return i;
  });
}
const QS = [0.01, 0.05, 0.25, 0.5, 0.75, 0.95, 0.99];
const homeQ = [0, 1, 2].map((c) => histQuantiles(homeBand[c], QS));

// new frame 0 rendered at 400x864 (deployed asset resolution), uv-matched band
const W = 400, H = 864;
const img = render(W, H, 1140.05, false);
const Y0 = Math.floor(160 / 2622 * H), Y1 = Math.ceil(240 / 2622 * H);
const frameBand = [[], [], []];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < W; x++) {
    const p = (y * W + x) * 3;
    for (let c = 0; c < 3; c++) frameBand[c].push(img[p + c]);
  }
}
console.log(`frame band rows y=[${Y0},${Y1}) of ${H}`);
for (let c = 0; c < 3; c++) {
  const q = histQuantiles(frameBand[c], QS);
  const dq = q.map((v, i) => v - homeQ[c][i]);
  console.log(`${'RGB'[c]}: home=${homeQ[c].join(' ')} frame0=${q.join(' ')} dQ=[${dq.join(',')}]`);
}
// also show what the OLD loop (offset 0) frame 0 looked like, for contrast
const oldImg = render(W, H, 0, false);
const oldBand = [[], [], []];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < W; x++) {
    const p = (y * W + x) * 3;
    for (let c = 0; c < 3; c++) oldBand[c].push(oldImg[p + c]);
  }
}
console.log('old loop (offset 0) frame 0 band medians:',
  [0, 1, 2].map((c) => histQuantiles(oldBand[c], [0.5])[0]).join(' '),
  ' vs home medians:', [0, 1, 2].map((c) => homeQ[c][3]).join(' '));
