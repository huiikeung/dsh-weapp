#!/usr/bin/env node
/**
 * Offline renderer for the HarmonyOS home fluid-loop frames (Node port).
 *
 * Pixel-exact port of dsh-mobile HarnessBackground.metal `harnessFluid`
 * (phone + tablet branches). Node port of scripts/generate-flow-frames.py
 * (this host has no python/numpy; Node 24 is bundled with DevEco).
 *
 * iOS parity notes (2026-12-01 rework):
 *   - EXPOSURE=1.0, LIFT=0. The previous 1.85x "calibration" (commit 3e27495)
 *     was measured by comparing the RAW fluid render against iOS screenshots
 *     that included the whale-dot layer / grid / gradients on top, so the
 *     fluid got brightened twice. On iOS, harnessFluid output goes through
 *     SwiftUI colorEffect straight to the sRGB framebuffer (no gamma step,
 *     no exposure): raw shader values ARE the displayed values. Verified:
 *     raw band peak computes to ~0.68-0.71 (~173-181/255), matching the iOS
 *     screenshot band maximum of 181.
 *   - Grain dropped (±1/255 at 6.6px upscaled blobs was both imperceptible
 *     and wrong-scale vs iOS 1px grain). This keeps PNGs compressible so we
 *     can double the resolution.
 *   - 2x resolution (400x864 / 480x480) to reduce cover-scale blur.
 *
 * Phase offset (2026-12-01 verification round):
 *   - iOS phase = wall clock (timeIntervalSinceReferenceDate mod 4096s); the
 *     fluid's brightness wanders across that cycle (noise cells are ~1280px,
 *     so region brightness is phase luck). The reference screenshot
 *     (Docs/images/screenshots/home.png, valid for 1.8.6 - phone fluid math
 *     unchanged Aug 27 -> 1.8.6) sits at t~=85.50 (s~=1140): verified by
 *     sweeping our field over the full 4096s and matching its top-band value
 *     distribution (all 21 quantiles within 2 levels, mean KS 0.076; the
 *     sRGB-encode and 1.85x hypotheses cannot match at ANY phase).
 *   - PHONE_OFFSET starts the phone loop inside that phase basin so the
 *     deployed animation's top band and ribbon radii match the reference
 *     appearance. The old t=0 start sat in an atypically dark corner
 *     (band (10,21,43) vs reference (32,71,126)).
 *   - fbm noise is an independent realization vs iOS (fp64 vs GPU fp32 hash
 *     divergence, mean |dq| ~0.034), so pixel-exact parity is impossible;
 *     statistical/quantile parity is the strongest achievable match.
 *   - Pad set has no reference screenshot; offset stays 0.
 *
 * Outputs (overwrites in place):
 *   harmonyos/native-app/entry/src/main/resources/base/media/flow_loop_00..57.png
 *   harmonyos/native-app/entry/src/main/resources/base/media/pad_loop_00..57.png
 *   58 frames each = 30 forward + 28 mirrored (ping-pong), step 0.25s.
 *
 * Usage: node scripts/generate-flow-frames.mjs [--out-dir DIR] [--res 1|2]
 */

import { deflateSync } from 'node:zlib';
import { writeFileSync } from 'node:fs';
import { mkdirSync } from 'node:fs';
import { dirname } from 'node:path';

const STEP = 0.25;          // simulated seconds between consecutive loop frames
const FORWARD = 30;         // unique forward frames; 58 total via ping-pong mirror
const EXPOSURE = 1.0;       // iOS colorEffect passthrough: no exposure applied
const LIFT = 0.0;
const PHONE_OFFSET = 1140.05; // seconds; t0 ~= 85.504 (home.png reference phase)

const BLACK = [0.002, 0.008, 0.018];
const DEEP = [0.102, 0.220, 0.439];
const OCEAN = [0.125, 0.290, 0.494];
const MIST = [0.325, 0.553, 0.790];
const WARM = [0.933, 0.847, 0.667];

function fract(v) { return v - Math.floor(v); }
function mix(a, b, t) { return a + (b - a) * t; }
function clamp(v, lo, hi) { return v < lo ? lo : v > hi ? hi : v; }
function smoothstep(e0, e1, v) {
  const t = clamp((v - e0) / (e1 - e0), 0.0, 1.0);
  return t * t * (3 - 2 * t);
}

function hash2(x, y) {
  let px = fract(x * 123.34);
  let py = fract(y * 456.21);
  const d = px * (px + 45.32) + py * (py + 45.32);
  px += d;
  py += d;
  return fract(px * py);
}

function noise2(x, y) {
  const ix = Math.floor(x);
  const iy = Math.floor(y);
  const fx = fract(x);
  const fy = fract(y);
  const ux = fx * fx * (3 - 2 * fx);
  const uy = fy * fy * (3 - 2 * fy);
  return mix(
    mix(hash2(ix, iy), hash2(ix + 1, iy), ux),
    mix(hash2(ix, iy + 1), hash2(ix + 1, iy + 1), ux),
    uy
  );
}

function fbm(x, y) {
  let value = 0.0;
  let amplitude = 0.56;
  for (let octave = 0; octave < 4; ++octave) {
    value += amplitude * noise2(x, y);
    const nx = (0.80 * x + 0.60 * y) * 2.03 + 17.17;
    const ny = (-0.60 * x + 0.80 * y) * 2.03 + 17.17;
    x = nx;
    y = ny;
    amplitude *= 0.46;
  }
  return value;
}

function phoneRibbons(uvx, uvy, aspect, t, qx, qy, rx, ry) {
  const warpedX = uvx * aspect + (qx - 0.5) * 0.085 + (rx - 0.5) * 0.045;
  const warpedY = uvy + (qy - 0.5) * 0.085 + (ry - 0.5) * 0.045;
  const ra = Math.hypot(warpedX - aspect * 0.58, warpedY - 0.16);
  const rb = Math.hypot(warpedX + aspect * 0.20, warpedY - 0.13);
  const ribbonA = Math.exp(-(((ra - (0.35 + 0.025 * Math.sin(t * 1.5))) / 0.042) ** 2));
  const ribbonB = Math.exp(-(((rb - (0.83 + 0.020 * Math.cos(t * 1.15))) / 0.065) ** 2));
  return clamp(ribbonA * 0.78 + ribbonB * 0.62, 0.0, 1.0);
}

function padRibbons(uvx, uvy, extentX, extentY, t, distortionX, distortionY) {
  const warpedX = uvx * extentX + distortionX;
  const warpedY = uvy * extentY + distortionY;
  // -- upper arc: enters top-left, bends down, exits right side --
  const arcEntryX = extentX * 0.04;
  const arcExitX = extentX * 1.0;
  const arcExitY = extentY * 0.56;
  const centerX = Math.max(extentX * 1.10,
    extentX * 0.52 + 0.14 * extentY * extentY / extentX);
  const entryDX = centerX - arcEntryX;
  const exitDX = centerX - arcExitX;
  const centerY = (arcExitY * arcExitY - entryDX * entryDX + exitDX * exitDX) / (2.0 * arcExitY);
  const waveRadius = Math.hypot(centerX - arcEntryX, centerY - 0.0) + 0.020 * Math.sin(t * 1.5);
  const radius = Math.hypot(warpedX - centerX, warpedY - centerY);
  const arcMask = 1.0 - smoothstep(0.65, 0.90, uvy);
  const upperWidth = 0.070 + (0.0875 - 0.070) * smoothstep(0.02, 0.56, uvy);
  const upperDistance = radius - waveRadius;
  const upperCore = Math.exp(-((upperDistance / upperWidth) ** 2));
  const upperBloom = Math.exp(-((upperDistance / (upperWidth * 2.0)) ** 2));
  const ribbonA = (upperCore * 0.55 + upperBloom * 0.45) * arcMask;
  // -- outer halo: wider, fainter, lower-left to right --
  const outerEntryX = extentX * -0.05;
  const outerEntryY = extentY * 1.02;
  const outerExitX = extentX * 1.02;
  const outerExitY = extentY * 0.80;
  const outerCenterX = -extentX * 0.18;
  const outerEntryDX = outerEntryX - outerCenterX;
  const outerExitDX = outerExitX - outerCenterX;
  const outerCenterY = (outerExitDX * outerExitDX - outerEntryDX * outerEntryDX
    + outerExitY * outerExitY - outerEntryY * outerEntryY)
    / (2.0 * (outerExitY - outerEntryY));
  const outerRadius = Math.hypot(outerEntryX - outerCenterX,
    outerEntryY - outerCenterY) + 0.018 * Math.cos(t * 1.15);
  const outerMask = smoothstep(0.38, 0.66, uvy)
    * smoothstep(0.0, 0.12, warpedY - outerCenterY)
    * smoothstep(upperWidth * 2.0 + 0.02, upperWidth * 2.0 + 0.10, radius - waveRadius);
  const outerDistance = Math.hypot(warpedX - outerCenterX, warpedY - outerCenterY) - outerRadius;
  const outerCore = Math.exp(-((outerDistance / 0.105) ** 2));
  const outerBloom = Math.exp(-((outerDistance / 0.189) ** 2));
  const ribbonB = (outerCore * 0.55 + outerBloom * 0.45) * outerMask;
  return clamp(ribbonA * 0.72 + ribbonB * 0.86, 0.0, 1.0);
}

/** Render one frame. Returns Uint8Array RGB (width*height*3). */
export function render(width, height, seconds, tablet) {
  const aspect = width / height;
  const t = seconds * 0.075;
  // Uint8ClampedArray: clamp + round-half-to-even, same as np.round+clip
  const img = new Uint8ClampedArray(width * height * 3);
  // 16-bit fixed-point accumulator trick is NOT used: float64 matches the
  // python/numpy reference exactly.
  for (let py = 0; py < height; ++py) {
    const uvy = (py + 0.5) / height;
    for (let px = 0; px < width; ++px) {
      const uvx = (px + 0.5) / width;
      let fieldX;
      let fieldY;
      if (tablet) {
        const sceneScale = 1.0 + (1.6 - 1.0) * smoothstep(0.65, 1.6, aspect);
        fieldX = (uvx - 0.5) * aspect / sceneScale + 0.30;
        fieldY = (uvy - 0.5) / sceneScale + 0.5;
      } else {
        fieldX = uvx * aspect;
        fieldY = uvy;
      }
      const p0 = fieldX * 2.05 - 0.30;
      const p1 = fieldY * 2.05 - 0.08;
      const qx = fbm(p0 * 0.62, p1 * 0.62 + t);
      const qy = fbm(p0 * 0.62 + 5.2, p1 * 0.62 + 1.3 - t);
      const rx = fbm(p0 * 0.72 + qx * 0.62 + 1.7, p1 * 0.72 + qy * 0.62 + 3.1 + t * 0.7);
      const ry = fbm(p0 * 0.72 + qx * 0.62 + 9.2, p1 * 0.72 + qy * 0.62 + 5.7 - t * 0.65);
      const fluid = fbm((p0 + qx * 0.76 + rx * 0.52) * 0.72 + t * 0.25,
        (p1 + qy * 0.76 + ry * 0.52) * 0.72 + t * 0.25);
      const swirl = noise2(p0 * 1.25 + rx * 2.1 - t * 0.42, p1 * 1.25 + ry * 2.1 - t * 0.42);

      const distortionX = (qx - 0.5) * 0.085 + (rx - 0.5) * 0.045;
      const distortionY = (qy - 0.5) * 0.085 + (ry - 0.5) * 0.045;
      let ribbon;
      if (tablet) {
        const shortSide = Math.min(width, height);
        ribbon = padRibbons(uvx, uvy, width / shortSide, height / shortSide,
          t, distortionX, distortionY);
      } else {
        ribbon = phoneRibbons(uvx, uvy, aspect, t, qx, qy, rx, ry);
      }

      const glow = smoothstep(0.90, 0.18,
        Math.hypot((uvx - 0.58) * 0.82, uvy - 0.32));
      const vignette = smoothstep(0.95, 0.23,
        Math.hypot((uvx - 0.5) * 0.86, uvy - 0.5));

      const idx = (py * width + px) * 3;
      for (let c = 0; c < 3; ++c) {
        let color = mix(BLACK[c], DEEP[c], smoothstep(0.14, 0.63, fluid));
        color = mix(color, OCEAN[c], smoothstep(0.42, 0.82, fluid + swirl * 0.18));
        color = mix(color, MIST[c], smoothstep(0.74, 0.98, swirl) * 0.18);
        color = mix(color, WARM[c], ribbon * (0.48 + 0.24 * swirl));
        color = color + DEEP[c] * glow * 0.22;
        color = color * (0.38 + 0.72 * vignette);
        // grain intentionally dropped (see header note)
        color = Math.max(color, 0.0);
        color = color * EXPOSURE + LIFT;
        // Uint8ClampedArray: clamp + round-half-to-even, same as np.round+clip
        img[idx + c] = color * 255;
      }
    }
  }
  return img;
}

// ---- PNG encoding (RGB8, filter 0) ----
const CRC_TABLE = (() => {
  const table = new Int32Array(256);
  for (let n = 0; n < 256; ++n) {
    let c = n;
    for (let k = 0; k < 8; ++k) {
      c = (c & 1) ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < buf.length; ++i) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xFF] ^ (c >>> 8);
  }
  return (c ^ 0xFFFFFFFF) >>> 0;
}

function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body), 0);
  return Buffer.concat([len, body, crc]);
}

function encodePng(path, rgb, width, height) {
  const scanlines = Buffer.alloc(height * (1 + width * 3));
  for (let y = 0; y < height; ++y) {
    const rowStart = y * (1 + width * 3);
    scanlines[rowStart] = 0; // filter type 0
    Buffer.from(rgb.buffer, rgb.byteOffset + y * width * 3, width * 3)
      .copy(scanlines, rowStart + 1);
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;  // bit depth
  ihdr[9] = 2;  // color type: truecolor RGB
  const png = Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(scanlines, { level: 9 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
  writeFileSync(path, png);
  return png.length;
}

function frameSeconds(index) {
  if (index < FORWARD) {
    return index * STEP;
  }
  return (58 - index) * STEP;
}

function generateSet(name, width, height, tablet, outDir, offset) {
  const sizes = [];
  for (let index = 0; index < 58; ++index) {
    const frame = render(width, height, offset + frameSeconds(index), tablet);
    const path = `${outDir}/${name}_${String(index).padStart(2, '0')}.png`;
    sizes.push(encodePng(path, frame, width, height));
    if (index % 10 === 0) {
      console.log(`  ${name}_${String(index).padStart(2, '0')} rendered`);
    }
  }
  const total = sizes.reduce((a, b) => a + b, 0);
  console.log(`  ${name}: 58 frames, ${(total / 1048576).toFixed(2)} MB total, ` +
    `avg ${(total / 58 / 1024).toFixed(1)} KB`);
  return true;
}

function main() {
  const args = process.argv.slice(2);
  const outDirIdx = args.indexOf('--out-dir');
  const outDir = outDirIdx >= 0 ? args[outDirIdx + 1]
    : 'harmonyos/native-app/entry/src/main/resources/base/media';
  mkdirSync(dirname(`${outDir}/x`), { recursive: true });
  console.log(`phone set: 400x864, harnessPhoneRibbons, raw iOS values (no exposure), ` +
    `offset ${PHONE_OFFSET}s (t0=${(PHONE_OFFSET * 0.075).toFixed(3)})`);
  generateSet('flow_loop', 400, 864, false, outDir, PHONE_OFFSET);
  console.log(`pad set: 480x480, tablet fieldUV + harnessPadRibbons, raw iOS values, offset 0`);
  generateSet('pad_loop', 480, 480, true, outDir, 0);
}

const isDirect = process.argv[1] &&
  import.meta.url === new URL(`file:///${process.argv[1].replace(/\\/g, '/')}`).href;
if (isDirect) {
  main();
}
