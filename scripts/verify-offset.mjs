// Verification + phase refinement for re-centering the phone loop:
// 1. Independent check: right-edge strip (x=[1134,1206), y=[262,1180)) —
//    smooth blocks only — home vs identity render at s=1140.
// 2. Refine s* around 1140 minimizing band quantile-L2 (identity).
import { readFileSync } from 'node:fs';
import { inflateSync } from 'node:zlib';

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
    } else if (type === 'IDAT') idat.push(buf.subarray(off + 8, off + 8 + len));
    else if (type === 'IEND') break;
    off += 12 + len;
  }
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

const BLACK = [0.002, 0.008, 0.018];
const DEEP = [0.102, 0.220, 0.439];
const OCEAN = [0.125, 0.290, 0.494];
const MIST = [0.325, 0.553, 0.790];
const WARM = [0.933, 0.847, 0.667];
const fract = (v) => v - Math.floor(v);
const mix = (a, b, t) => a + (b - a) * t;
const clamp = (v, lo, hi) => v < lo ? lo : v > hi ? hi : v;
function smoothstep(e0, e1, v) {
  const t = clamp((v - e0) / (e1 - e0), 0.0, 1.0);
  return t * t * (3 - 2 * t);
}
function hash2(x, y) {
  let px = fract(x * 123.34);
  let py = fract(y * 456.21);
  const d = px * (px + 45.32) + py * (py + 45.32);
  px += d; py += d;
  return fract(px * py);
}
function noise2(x, y) {
  const ix = Math.floor(x), iy = Math.floor(y);
  const fx = fract(x), fy = fract(y);
  const ux = fx * fx * (3 - 2 * fx), uy = fy * fy * (3 - 2 * fy);
  return mix(mix(hash2(ix, iy), hash2(ix + 1, iy), ux),
    mix(hash2(ix, iy + 1), hash2(ix + 1, iy + 1), ux), uy);
}
function fbm(x, y) {
  let value = 0.0, amplitude = 0.56;
  for (let o = 0; o < 4; ++o) {
    value += amplitude * noise2(x, y);
    const nx = (0.80 * x + 0.60 * y) * 2.03 + 17.17;
    const ny = (-0.60 * x + 0.80 * y) * 2.03 + 17.17;
    x = nx; y = ny;
    amplitude *= 0.46;
  }
  return value;
}
const ASPECT = 1206 / 2622;
function evalPixel(uvx, uvy, seconds) {
  const t = seconds * 0.075;
  const p0 = uvx * ASPECT * 2.05 - 0.30;
  const p1 = uvy * 2.05 - 0.08;
  const qx = fbm(p0 * 0.62, p1 * 0.62 + t);
  const qy = fbm(p0 * 0.62 + 5.2, p1 * 0.62 + 1.3 - t);
  const rx = fbm(p0 * 0.72 + qx * 0.62 + 1.7, p1 * 0.72 + qy * 0.62 + 3.1 + t * 0.7);
  const ry = fbm(p0 * 0.72 + qx * 0.62 + 9.2, p1 * 0.72 + qy * 0.62 + 5.7 - t * 0.65);
  const fluid = fbm((p0 + qx * 0.76 + rx * 0.52) * 0.72 + t * 0.25,
    (p1 + qy * 0.76 + ry * 0.52) * 0.72 + t * 0.25);
  const swirl = noise2(p0 * 1.25 + rx * 2.1 - t * 0.42, p1 * 1.25 + ry * 2.1 - t * 0.42);
  const warpedX = uvx * ASPECT + (qx - 0.5) * 0.085 + (rx - 0.5) * 0.045;
  const warpedY = uvy + (qy - 0.5) * 0.085 + (ry - 0.5) * 0.045;
  const ra = Math.hypot(warpedX - ASPECT * 0.58, warpedY - 0.16);
  const rb = Math.hypot(warpedX + ASPECT * 0.20, warpedY - 0.13);
  const ribbonA = Math.exp(-(((ra - (0.35 + 0.025 * Math.sin(t * 1.5))) / 0.042) ** 2));
  const ribbonB = Math.exp(-(((rb - (0.83 + 0.020 * Math.cos(t * 1.15))) / 0.065) ** 2));
  const ribbon = clamp(ribbonA * 0.78 + ribbonB * 0.62, 0.0, 1.0);
  const glow = smoothstep(0.90, 0.18, Math.hypot((uvx - 0.58) * 0.82, uvy - 0.32));
  const vignette = smoothstep(0.95, 0.23, Math.hypot((uvx - 0.5) * 0.86, uvy - 0.5));
  const mixRibbon = ribbon * (0.48 + 0.24 * swirl);
  const vf = 0.38 + 0.72 * vignette;
  const out = [0, 0, 0];
  for (let c = 0; c < 3; ++c) {
    let color = mix(BLACK[c], DEEP[c], smoothstep(0.14, 0.63, fluid));
    color = mix(color, OCEAN[c], smoothstep(0.42, 0.82, fluid + swirl * 0.18));
    color = mix(color, MIST[c], smoothstep(0.74, 0.98, swirl) * 0.18);
    color = mix(color, WARM[c], mixRibbon);
    color += DEEP[c] * glow * 0.22;
    color *= vf;
    out[c] = Math.max(color, 0.0);
  }
  return out;
}
const toByte = (v) => Math.max(0, Math.min(255, Math.round(v * 255)));

// ---------- setup ----------
const { w, h, rgba } = decodePngRgba('harmonyos/native-app/.tmp-cmp/ios-home.png');
const luma = new Float32Array(w * h);
for (let i = 0, p = 0; i < w * h; i++, p += 4) {
  luma[i] = 0.299 * rgba[p] + 0.587 * rgba[p + 1] + 0.114 * rgba[p + 2];
}

// ---------- 1. right-strip check at s=1140 ----------
const SX0 = 1134, SX1 = 1206, SY0 = 262, SY1 = 1180, B = 16;
const stripHome = [[], [], []];
const stripPts = [];
for (let by = Math.floor(SY0 / B); by < SY1 / B - 1; by++) {
  for (let bx = Math.floor(SX0 / B); bx < SX1 / B - 1; bx++) {
    let ok = true;
    for (let y = by * B + 1; y < (by + 1) * B - 1 && ok; y++) {
      for (let x = bx * B + 1; x < (bx + 1) * B - 1; x++) {
        const i = y * w + x;
        const g = Math.max(
          Math.abs(luma[i + 1] - luma[i - 1]),
          Math.abs(luma[i + w] - luma[i - w]));
        if (g >= 9) { ok = false; break; }
      }
    }
    if (ok) {
      const cx = bx * B + B / 2, cy = by * B + B / 2;
      const p = (cy * w + cx) * 4;
      for (let c = 0; c < 3; c++) stripHome[c].push(rgba[p + c]);
      stripPts.push([(cx + 0.5) / w, (cy + 0.5) / h]);
    }
  }
}
function histQuantiles(samples, qs) {
  const hist = new Uint32Array(256);
  for (const v of samples) hist[v]++;
  const out = [];
  for (const q of qs) {
    const target = q * (samples.length - 1);
    let acc = 0, i = 0;
    while (i < 255 && acc + hist[i] <= target) { acc += hist[i]; i++; }
    out.push(i);
  }
  return out;
}
const QS = [0.05, 0.25, 0.5, 0.75, 0.95];
console.log(`right-strip: ${stripPts.length} clean blocks (of ` +
  `${(SY1 - SY0) / B * (SX1 - SX0) / B} grid)`);
const stripHomeQ = [0, 1, 2].map((c) => histQuantiles(stripHome[c], QS));
const stripRender = [0, 1, 2].map(() => []);
for (const [ux, uy] of stripPts) {
  const px = evalPixel(ux, uy, 1140);
  for (let c = 0; c < 3; c++) stripRender[c].push(toByte(px[c]));
}
console.log('right-strip @ s=1140 (identity):');
for (let c = 0; c < 3; c++) {
  const q = histQuantiles(stripRender[c], QS);
  const dq = q.map((v, i) => v - stripHomeQ[c][i]);
  console.log(`${'RGB'[c]}: home q=${stripHomeQ[c].join(' ')} render q=${q.join(' ')} dQ=[${dq.join(',')}]`);
}

// ---------- 2. refine s* on the band ----------
const Y0 = 160, Y1 = 240;
const homeBand = [[], [], []];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x++) {
    const p = (y * w + x) * 4;
    for (let c = 0; c < 3; c++) homeBand[c].push(rgba[p + c]);
  }
}
const homeBandQ = [0, 1, 2].map((c) => histQuantiles(homeBand[c], QS));
const bandPts = [];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x += 4) bandPts.push([(x + 0.5) / w, (y + 0.5) / h]);
}
function bandL2(s) {
  const raw = [[], [], []];
  for (const [ux, uy] of bandPts) {
    const px = evalPixel(ux, uy, s);
    for (let c = 0; c < 3; c++) raw[c].push(px[c]);
  }
  let l2 = 0;
  for (let c = 0; c < 3; c++) {
    const q = histQuantiles(raw[c].map(toByte), QS);
    for (let i = 0; i < QS.length; i++) l2 += (q[i] - homeBandQ[c][i]) ** 2;
  }
  return l2;
}
let bestS = 1140, bestL2 = bandL2(1140);
console.log(`\nband L2 @ 1140 = ${bestL2.toFixed(0)}`);
for (let s = 1130; s <= 1150; s += 0.5) {
  const l2 = bandL2(s);
  if (l2 < bestL2) { bestL2 = l2; bestS = s; }
}
console.log(`after 0.5s refine: s=${bestS} L2=${bestL2.toFixed(0)}`);
const coarseS = bestS;
for (let s = coarseS - 0.5; s <= coarseS + 0.5; s += 0.05) {
  const l2 = bandL2(s);
  if (l2 < bestL2) { bestL2 = l2; bestS = s; }
}
console.log(`refined s* = ${bestS.toFixed(2)}s (t=${(bestS * 0.075).toFixed(3)}), band L2=${bestL2.toFixed(0)}`);
