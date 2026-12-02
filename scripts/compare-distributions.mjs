// Statistical parity check: home.png top fluid band vs our rendered variants.
//
// home.png (iOS 1.8.6-era screenshot, 1206x2622 sRGB) contains the fluid at an
// unknown wall-clock phase; our port's fbm noise is an independent realization
// (fp32 vs fp64 hash divergence), so pixel-wise comparison is impossible.
// Instead compare the per-channel VALUE DISTRIBUTION over the clean band
// y=[160,240)px (below status bar, above app header; only fluid + faint grid).
//
// Variants tested for the render->display transform:
//   identity   : raw shader value = displayed byte (current build, EXPOSURE=1.0)
//   encode     : displayed = sRGB-encode(raw)  (linear-workspace hypothesis)
//   old        : displayed = min(1, raw*1.85 + 0.010)  (old build calibration)
import { readFileSync } from 'node:fs';
import { inflateSync } from 'node:zlib';
import { render } from './generate-flow-frames.mjs';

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

const srgbEncode = (v) => v <= 0.0031308
  ? 12.92 * v
  : 1.055 * Math.pow(v, 1 / 2.4) - 0.055;

// ---------- gather home band ----------
const HOME = 'harmonyos/native-app/.tmp-cmp/ios-home.png';
const { w, h, rgba } = decodePngRgba(HOME);
const Y0 = 160, Y1 = 240;
if (w !== 1206 || h !== 2622) throw new Error(`unexpected size ${w}x${h}`);

const homeBand = [[], [], []]; // per-channel byte values
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x++) {
    const p = (y * w + x) * 4;
    homeBand[0].push(rgba[p]); homeBand[1].push(rgba[p + 1]); homeBand[2].push(rgba[p + 2]);
  }
}

// ---------- render our fluid at same size, pooled over loop phases ----------
const phases = [0, 3.5, 7, 10.5];
const rawBand = [[], [], []]; // per-channel raw float values (0..1)
for (const s of phases) {
  const img = render(w, h, s, false);
  for (let y = Y0; y < Y1; y++) {
    for (let x = 0; x < w; x++) {
      const p = (y * w + x) * 3;
      rawBand[0].push(img[p] / 255); rawBand[1].push(img[p + 1] / 255); rawBand[2].push(img[p + 2] / 255);
    }
  }
}

// ---------- stats helpers ----------
function quantiles(arr, qs) {
  const a = Float32Array.from(arr).sort();
  return qs.map((q) => a[Math.min(a.length - 1, Math.round(q * (a.length - 1)))]);
}
function ksDistance(a, b) {
  const A = Float32Array.from(a).sort();
  const B = Float32Array.from(b).sort();
  let i = 0, j = 0, d = 0;
  while (i < A.length && j < B.length) {
    const v = Math.min(A[i], B[j]);
    if (A[i] === v) i++;
    if (B[j] === v) j++;
    d = Math.max(d, Math.abs(i / A.length - j / B.length));
  }
  return d;
}

const QS = [0.01, 0.05, 0.25, 0.5, 0.75, 0.95, 0.99];
const CH = ['R', 'G', 'B'];
const variants = {
  identity: (v) => v,
  encode: (v) => srgbEncode(v),
  old: (v) => Math.min(1, v * 1.85 + 0.010),
};

console.log(`band y=[${Y0},${Y1}) px, n=${homeBand[0].length} home, ` +
  `${rawBand[0].length} render (${phases.length} phases pooled)`);
console.log('\n== home.png band quantiles ==');
for (let c = 0; c < 3; c++) {
  const q = quantiles(homeBand[c], QS).map((v) => v.toFixed(0).padStart(3));
  const mean = homeBand[c].reduce((a, b) => a + b, 0) / homeBand[c].length;
  const max = Math.max(...homeBand[c]);
  console.log(`${CH[c]}: q[${QS.map((s) => s * 100)}] = ${q.join(' ')}  mean=${mean.toFixed(1)} max=${max}`);
}

for (const [name, fn] of Object.entries(variants)) {
  console.log(`\n== variant: ${name} ==`);
  let ksSum = 0;
  for (let c = 0; c < 3; c++) {
    const rendered = rawBand[c].map(fn).map((v) => Math.max(0, Math.min(1, v)) * 255);
    const q = quantiles(rendered, QS).map((v) => v.toFixed(0).padStart(3));
    const hq = quantiles(homeBand[c], QS);
    const rq = quantiles(rendered, QS);
    const maxDiff = Math.max(...hq.map((v, i) => Math.abs(v - rq[i])));
    const ks = ksDistance(homeBand[c], rendered);
    ksSum += ks;
    console.log(`${CH[c]}: q = ${q.join(' ')}  maxQdiff=${maxDiff.toFixed(1)}  KS=${ks.toFixed(3)}`);
  }
  console.log(`mean KS = ${(ksSum / 3).toFixed(3)}`);
}
