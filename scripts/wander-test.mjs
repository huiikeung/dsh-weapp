// Phase-wander test: home.png's top band (y=[160,240)) shows fluid at an
// unknown wall-clock phase. The band spans <1 noise cell (~1280px), so its
// brightness is phase/realization luck. Sweep our field over the full 4096s
// cycle and find, per display-transform hypothesis, the phase whose band
// distribution best matches home.png. The hypothesis that can achieve a near-
// perfect distribution match is the correct transform.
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
    } else if (type === 'IDAT') idat.push(buf.subarray(off + 8, off + 8 + len));
    else if (type === 'IEND') break;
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

// ---------- fluid math (phone branch, port of generate-flow-frames.mjs) ----------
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

// ---------- fp32-sensitivity probe: hash/noise/fbm emulated with fround ----------
const F = Math.fround;
const fract32 = (v) => F(v - Math.floor(v));
function hash2_32(x, y) {
  let px = fract32(F(x * F(123.34)));
  let py = fract32(F(y * F(456.21)));
  const c = F(45.32);
  const a = F(F(px * px) + F(px * c));
  const b = F(F(py * py) + F(py * c));
  const d = F(a + b);
  px = F(px + d); py = F(py + d);
  return fract32(F(px * py));
}
function noise2_32(x, y) {
  const ix = Math.floor(x), iy = Math.floor(y);
  const fx = fract(x), fy = fract(y);
  const ux = F(F(fx * fx) * F(3 - 2 * fx)), uy = F(F(fy * fy) * F(3 - 2 * fy));
  const d1 = F(hash2_32(ix + 1, iy) - hash2_32(ix, iy));
  const m1 = F(hash2_32(ix, iy) + F(d1 * ux));
  const d2 = F(hash2_32(ix + 1, iy + 1) - hash2_32(ix, iy + 1));
  const m2 = F(hash2_32(ix, iy + 1) + F(d2 * ux));
  const dy = F(m2 - m1);
  return F(m1 + F(dy * uy));
}
function fbm32(x, y) {
  let value = F(0), amplitude = F(0.56);
  for (let o = 0; o < 4; ++o) {
    value = F(value + F(amplitude * noise2_32(x, y)));
    const nx = F(F(F(F(0.80 * x) + F(0.60 * y)) * F(2.03)) + F(17.17));
    const ny = F(F(F(F(-0.60 * x) + F(0.80 * y)) * F(2.03)) + F(17.17));
    x = nx; y = ny;
    amplitude = F(amplitude * F(0.46));
  }
  return value;
}

// ---------- setup ----------
const HOME = 'harmonyos/native-app/.tmp-cmp/ios-home.png';
const { w, h, rgba } = decodePngRgba(HOME);
const Y0 = 160, Y1 = 240;

// home band: full resolution quantiles per channel
const homeFull = [[], [], []];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x++) {
    const p = (y * w + x) * 4;
    for (let c = 0; c < 3; c++) homeFull[c].push(rgba[p + c]);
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
const QS = [0.01, 0.05, 0.25, 0.5, 0.75, 0.95, 0.99];
const homeQ = [0, 1, 2].map((c) => histQuantiles(homeFull[c], QS));

// band sample grid (x subsampled for the sweep)
const bandPts = [];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x += 4) {
    bandPts.push([(x + 0.5) / w, (y + 0.5) / h]);
  }
}
console.log(`band pts=${bandPts.length}, home samples=${homeFull[0].length}`);

const srgbEncode = (v) => v <= 0.0031308 ? 12.92 * v : 1.055 * Math.pow(v, 1 / 2.4) - 0.055;
const toByte = (v) => Math.max(0, Math.min(255, Math.round(v * 255)));
const variants = {
  identity: (v) => v,
  encode: (v) => srgbEncode(v),
  old: (v) => Math.min(1, v * 1.85 + 0.010),
};

// ---------- sweep ----------
const STEP = 4;
const best = { identity: null, encode: null, old: null };
const medB = [];
let count = 0;
for (let s = 0; s < 4096; s += STEP) {
  const raw = [[], [], []];
  for (const [ux, uy] of bandPts) {
    const px = evalPixel(ux, uy, s);
    for (let c = 0; c < 3; c++) raw[c].push(px[c]);
  }
  medB.push(histQuantiles(raw[2], [0.5])[0]);
  for (const [name, fn] of Object.entries(variants)) {
    const q = [0, 1, 2].map((c) => histQuantiles(raw[c].map(fn).map(toByte), QS));
    let l2 = 0;
    for (let c = 0; c < 3; c++) {
      for (let i = 0; i < QS.length; i++) l2 += (q[c][i] - homeQ[c][i]) ** 2;
    }
    if (!best[name] || l2 < best[name].l2) best[name] = { l2, s };
  }
  count++;
}
console.log(`swept ${count} phases (step ${STEP}s)`);
const sortedB = medB.slice().sort((a, b) => a - b);
console.log(`band median-B wander: min=${sortedB[0]} p25=${sortedB[Math.floor(count * 0.25)]} ` +
  `med=${sortedB[Math.floor(count / 2)]} p75=${sortedB[Math.floor(count * 0.75)]} max=${sortedB[count - 1]}`);
console.log(`home band median-B = ${homeQ[2][3]}`);

for (const [name, b] of Object.entries(best)) {
  console.log(`best phase for ${name}: s=${b.s}s (t=${(b.s * 0.075).toFixed(2)}), quantile-L2=${b.l2.toFixed(0)}`);
}

// ---------- final: full-band comparison at best phases ----------
function ksDistance(a, b) {
  const A = Uint16Array.from(a).sort();
  const B = Uint16Array.from(b).sort();
  let i = 0, j = 0, d = 0;
  while (i < A.length && j < B.length) {
    const v = Math.min(A[i], B[j]);
    if (A[i] === v) i++;
    if (B[j] === v) j++;
    d = Math.max(d, Math.abs(i / A.length - j / B.length));
  }
  return d;
}
const fullPts = [];
for (let y = Y0; y < Y1; y++) {
  for (let x = 0; x < w; x++) fullPts.push([(x + 0.5) / w, (y + 0.5) / h]);
}
for (const [name, b] of Object.entries(best)) {
  const fn = variants[name];
  const rendered = [0, 1, 2].map(() => []);
  for (const [ux, uy] of fullPts) {
    const px = evalPixel(ux, uy, b.s);
    for (let c = 0; c < 3; c++) rendered[c].push(toByte(fn(px[c])));
  }
  console.log(`\n== ${name} @ s=${b.s} (full band) ==`);
  let ksSum = 0;
  for (let c = 0; c < 3; c++) {
    const q = histQuantiles(rendered[c], QS);
    const ks = ksDistance(homeFull[c], rendered[c]);
    ksSum += ks;
    const dq = q.map((v, i) => v - homeQ[c][i]);
    console.log(`${'RGB'[c]}: q=${q.join(' ')}  dQ=[${dq.join(',')}]  KS=${ks.toFixed(3)}`);
  }
  console.log(`mean KS = ${(ksSum / 3).toFixed(3)}`);
}

// ---------- fp32 sensitivity probe at s=0 ----------
{
  let dqSum = 0, dqMax = 0, n = 0;
  for (let i = 0; i < bandPts.length; i += 37) {
    const [ux, uy] = bandPts[i];
    const t = 0;
    const p0 = ux * ASPECT * 2.05 - 0.30, p1 = uy * 2.05 - 0.08;
    const q64 = fbm(p0 * 0.62, p1 * 0.62 + t);
    const q32 = fbm32(F(p0 * 0.62), F(p1 * 0.62 + t));
    const d = Math.abs(q64 - q32);
    dqSum += d; if (d > dqMax) dqMax = d; n++;
  }
  console.log(`\nfp32-vs-fp64 fbm(q) divergence at s=0: mean=${(dqSum / n).toFixed(4)} max=${dqMax.toFixed(4)} (n=${n})`);
}
