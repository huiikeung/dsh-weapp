// Sanity check for the frame renderer: render phone frame at t=0 and t=7.25,
// report per-region stats + check the band peak stays in the iOS range.
import { render } from '../scripts/generate-flow-frames.mjs';
import { writeFileSync } from 'node:fs';
import { deflateSync } from 'node:zlib';

const W = 400, H = 864;
for (const seconds of [0, 7.25]) {
  const t0 = Date.now();
  const rgb = render(W, H, seconds, false);
  const ms = Date.now() - t0;
  let maxV = 0, maxAt = '';
  let bandSum = 0, bandN = 0;
  let bgSum = 0, bgN = 0;
  // band A: circle center uv(aspect*0.58, 0.16), radius 0.35 of height
  const aspect = W / H;
  const cx = aspect * 0.58 * W, cy = 0.16 * H, r = 0.35 * H;
  for (let y = 0; y < H; y++) {
    for (let x = 0; x < W; x++) {
      const i = (y * W + x) * 3;
      const lum = Math.round((rgb[i] * 0.299 + rgb[i + 1] * 0.587 + rgb[i + 2] * 0.114));
      const m = Math.max(rgb[i], rgb[i + 1], rgb[i + 2]);
      if (m > maxV) { maxV = m; maxAt = `(${x},${y})`; }
      const d = Math.hypot(x - cx, y - cy);
      if (Math.abs(d - r) < r * 0.12) { bandSum += lum; bandN++; }
      if (y > H * 0.75 && x < W * 0.3) { bgSum += lum; bgN++; }
    }
  }
  // spot color at band core sample (angle pointing up-right from center)
  const samplePt = (ang) => {
    const sx = Math.round(cx + Math.cos(ang) * r), sy = Math.round(cy + Math.sin(ang) * r);
    const i = (Math.min(H - 1, Math.max(0, sy)) * W + Math.min(W - 1, Math.max(0, sx))) * 3;
    return `(${rgb[i]},${rgb[i + 1]},${rgb[i + 2]})`;
  };
  console.log(`t=${seconds}s (${ms}ms) max=${maxV} at ${maxAt} bandAvgLum=${(bandSum / bandN).toFixed(1)} bottomLeftAvgLum=${(bgSum / bgN).toFixed(1)}`);
  console.log(`  band samples: up=${samplePt(-Math.PI / 2)} right=${samplePt(0)} left=${samplePt(Math.PI)} downRight=${samplePt(Math.PI / 4)}`);
  // quick png size estimate
  const scanlines = Buffer.alloc(H * (1 + W * 3));
  for (let y = 0; y < H; y++) {
    scanlines[y * (1 + W * 3)] = 0;
    Buffer.from(rgb.buffer, rgb.byteOffset + y * W * 3, W * 3).copy(scanlines, y * (1 + W * 3) + 1);
  }
  const pngLen = deflateSync(scanlines, { level: 9 }).length + 200;
  console.log(`  est PNG size: ${(pngLen / 1024).toFixed(1)} KB`);
  writeFileSync(`harmonyos/native-app/.tmp-cmp/test_frame_${seconds}.rawrgb`, rgb);
}
