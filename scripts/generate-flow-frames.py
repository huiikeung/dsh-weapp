#!/usr/bin/env python3
"""Offline renderer for the HarmonyOS home fluid-loop frames.

Pixel-exact port of dsh-mobile HarnessBackground.metal `harnessFluid`
(phone + tablet branches), cross-checked against native-core BrandFlow.ets
(rmse=0 vs a node run of the same math, including Uint8ClampedArray rounding).

Outputs (overwrites in place):
  harmonyos/native-app/entry/src/main/resources/base/media/flow_loop_00..57.png
    200x432, phone composition (harnessPhoneRibbons), aspect 200/432
  harmonyos/native-app/entry/src/main/resources/base/media/pad_loop_00..57.png
    240x240, tablet composition (tablet fieldUV + harnessPadRibbons), aspect 1.0

Both sets: 58 frames = 30 forward + 28 mirrored (ping-pong), sim step 0.25s,
navy palette with the device-measured 1.85x exposure + 0.010 lift calibration
(commit 3e27495c, measured against a real iOS device).

Usage: python3 scripts/generate-flow-frames.py [--out-dir DIR]
"""
import argparse
import hashlib
import struct
import sys
import zlib

import numpy as np

STEP = 0.25          # simulated seconds between consecutive loop frames
FORWARD = 30         # unique forward frames; 58 total via ping-pong mirror
EXPOSURE = 1.85      # iOS device-measured exposure calibration
LIFT = 0.010         # ...and base lift

BLACK = np.array([0.002, 0.008, 0.018])
DEEP = np.array([0.102, 0.220, 0.439])
OCEAN = np.array([0.125, 0.290, 0.494])
MIST = np.array([0.325, 0.553, 0.790])
WARM = np.array([0.933, 0.847, 0.667])


def fract(v):
    return v - np.floor(v)


def mix(a, b, t):
    return a + (b - a) * t


def smoothstep(e0, e1, v):
    t = np.clip((v - e0) / (e1 - e0), 0.0, 1.0)
    return t * t * (3 - 2 * t)


def hash2(x, y):
    px = fract(x * 123.34)
    py = fract(y * 456.21)
    d = px * (px + 45.32) + py * (py + 45.32)
    px = px + d
    py = py + d
    return fract(px * py)


def noise2(x, y):
    ix = np.floor(x)
    iy = np.floor(y)
    fx = fract(x)
    fy = fract(y)
    ux = fx * fx * (3 - 2 * fx)
    uy = fy * fy * (3 - 2 * fy)
    return mix(mix(hash2(ix, iy), hash2(ix + 1, iy), ux),
               mix(hash2(ix, iy + 1), hash2(ix + 1, iy + 1), ux), uy)


def fbm(x, y):
    value = np.zeros_like(x)
    amplitude = 0.56
    for _ in range(4):
        value += amplitude * noise2(x, y)
        nx = (0.80 * x + 0.60 * y) * 2.03 + 17.17
        ny = (-0.60 * x + 0.80 * y) * 2.03 + 17.17
        x, y = nx, ny
        amplitude *= 0.46
    return value


def phone_ribbons(uvx, uvy, aspect, t, qx, qy, rx, ry):
    warped_x = uvx * aspect + (qx - 0.5) * 0.085 + (rx - 0.5) * 0.045
    warped_y = uvy + (qy - 0.5) * 0.085 + (ry - 0.5) * 0.045
    ra = np.hypot(warped_x - aspect * 0.58, warped_y - 0.16)
    rb = np.hypot(warped_x + aspect * 0.20, warped_y - 0.13)
    ribbon_a = np.exp(-((ra - (0.35 + 0.025 * np.sin(t * 1.5))) / 0.042) ** 2)
    ribbon_b = np.exp(-((rb - (0.83 + 0.020 * np.cos(t * 1.15))) / 0.065) ** 2)
    return np.clip(ribbon_a * 0.78 + ribbon_b * 0.62, 0.0, 1.0)


def pad_ribbons(uvx, uvy, extent_x, extent_y, t, distortion_x, distortion_y):
    """harnessPadRibbons: waveExtent normalizes so the short side is 1."""
    warped_x = uvx * extent_x + distortion_x
    warped_y = uvy * extent_y + distortion_y
    # -- upper arc: enters top-left, bends down, exits right side --
    arc_entry_x = extent_x * 0.04
    arc_exit_x = extent_x * 1.0
    arc_exit_y = extent_y * 0.56
    center_x = max(extent_x * 1.10,
                   extent_x * 0.52 + 0.14 * extent_y * extent_y / extent_x)
    entry_dx = center_x - arc_entry_x
    exit_dx = center_x - arc_exit_x
    center_y = (arc_exit_y * arc_exit_y - entry_dx * entry_dx + exit_dx * exit_dx) / (2.0 * arc_exit_y)
    wave_radius = np.hypot(center_x - arc_entry_x, center_y - 0.0) + 0.020 * np.sin(t * 1.5)
    radius = np.hypot(warped_x - center_x, warped_y - center_y)
    arc_mask = 1.0 - smoothstep(0.65, 0.90, uvy)
    upper_width = 0.070 + (0.0875 - 0.070) * smoothstep(0.02, 0.56, uvy)
    upper_distance = radius - wave_radius
    upper_core = np.exp(-(upper_distance / upper_width) ** 2)
    upper_bloom = np.exp(-(upper_distance / (upper_width * 2.0)) ** 2)
    ribbon_a = (upper_core * 0.55 + upper_bloom * 0.45) * arc_mask
    # -- outer halo: wider, fainter, lower-left to right --
    outer_entry_x = extent_x * -0.05
    outer_entry_y = extent_y * 1.02
    outer_exit_x = extent_x * 1.02
    outer_exit_y = extent_y * 0.80
    outer_center_x = -extent_x * 0.18
    outer_entry_dx = outer_entry_x - outer_center_x
    outer_exit_dx = outer_exit_x - outer_center_x
    outer_center_y = (outer_exit_dx * outer_exit_dx - outer_entry_dx * outer_entry_dx
                      + outer_exit_y * outer_exit_y - outer_entry_y * outer_entry_y) \
        / (2.0 * (outer_exit_y - outer_entry_y))
    outer_radius = np.hypot(outer_entry_x - outer_center_x,
                            outer_entry_y - outer_center_y) + 0.018 * np.cos(t * 1.15)
    outer_mask = smoothstep(0.38, 0.66, uvy) \
        * smoothstep(0.0, 0.12, warped_y - outer_center_y) \
        * smoothstep(upper_width * 2.0 + 0.02, upper_width * 2.0 + 0.10, radius - wave_radius)
    outer_distance = np.hypot(warped_x - outer_center_x, warped_y - outer_center_y) - outer_radius
    outer_core = np.exp(-(outer_distance / 0.105) ** 2)
    outer_bloom = np.exp(-(outer_distance / 0.189) ** 2)
    ribbon_b = (outer_core * 0.55 + outer_bloom * 0.45) * outer_mask
    return np.clip(ribbon_a * 0.72 + ribbon_b * 0.86, 0.0, 1.0)


def render(width, height, seconds, tablet):
    aspect = width / height
    t = seconds * 0.075
    ys, xs = np.mgrid[0:height, 0:width]
    uvx = (xs + 0.5) / width
    uvy = (ys + 0.5) / height
    if tablet:
        scene_scale = 1.0 + (1.6 - 1.0) * smoothstep_scalar(0.65, 1.6, aspect)
        field_x = (uvx - 0.5) * aspect / scene_scale + 0.30
        field_y = (uvy - 0.5) / scene_scale + 0.5
    else:
        field_x = uvx * aspect
        field_y = uvy
    px = field_x * 2.05 - 0.30
    py = field_y * 2.05 - 0.08
    qx = fbm(px * 0.62, py * 0.62 + t)
    qy = fbm(px * 0.62 + 5.2, py * 0.62 + 1.3 - t)
    rx = fbm(px * 0.72 + qx * 0.62 + 1.7, py * 0.72 + qy * 0.62 + 3.1 + t * 0.7)
    ry = fbm(px * 0.72 + qx * 0.62 + 9.2, py * 0.72 + qy * 0.62 + 5.7 - t * 0.65)
    fluid = fbm((px + qx * 0.76 + rx * 0.52) * 0.72 + t * 0.25,
                (py + qy * 0.76 + ry * 0.52) * 0.72 + t * 0.25)
    swirl = noise2(px * 1.25 + rx * 2.1 - t * 0.42, py * 1.25 + ry * 2.1 - t * 0.42)

    distortion_x = (qx - 0.5) * 0.085 + (rx - 0.5) * 0.045
    distortion_y = (qy - 0.5) * 0.085 + (ry - 0.5) * 0.045
    if tablet:
        short_side = min(width, height)
        extent_x = width / short_side
        extent_y = height / short_side
        ribbon = pad_ribbons(uvx, uvy, extent_x, extent_y, t, distortion_x, distortion_y)
    else:
        ribbon = phone_ribbons(uvx, uvy, aspect, t, qx, qy, rx, ry)

    glow = smoothstep(0.90, 0.18, np.hypot((uvx - 0.58) * 0.82, uvy - 0.32))
    vignette = smoothstep(0.95, 0.23, np.hypot((uvx - 0.5) * 0.86, uvy - 0.5))
    grain = (hash2(xs + np.floor(seconds * 12), ys + np.floor(seconds * 12)) - 0.5) * 0.010

    img = np.zeros((height, width, 3))
    for c in range(3):
        color = mix(BLACK[c], DEEP[c], smoothstep(0.14, 0.63, fluid))
        color = mix(color, OCEAN[c], smoothstep(0.42, 0.82, fluid + swirl * 0.18))
        color = mix(color, MIST[c], smoothstep(0.74, 0.98, swirl) * 0.18)
        color = mix(color, WARM[c], ribbon * (0.48 + 0.24 * swirl))
        color = color + DEEP[c] * glow * 0.22
        color = color * (0.38 + 0.72 * vignette)
        color = color + grain
        color = np.maximum(color, 0.0)
        color = color * EXPOSURE + LIFT
        img[:, :, c] = color
    # np.round = round-half-to-even, matching JS Uint8ClampedArray conversion
    return np.clip(np.round(img * 255), 0, 255).astype(np.uint8)


def smoothstep_scalar(e0, e1, v):
    t = min(1.0, max(0.0, (v - e0) / (e1 - e0)))
    return t * t * (3 - 2 * t)


def encode_png(path, rgb):
    height, width = rgb.shape[:2]
    raw = rgb.reshape(-1).tobytes()
    stride = width * 3
    scanlines = bytearray()
    for y in range(height):
        scanlines.append(0)  # filter type 0
        scanlines += raw[y * stride:(y + 1) * stride]

    def chunk(ctype, data):
        return struct.pack('>I', len(data)) + ctype + data \
            + struct.pack('>I', zlib.crc32(ctype + data) & 0xFFFFFFFF)

    ihdr = struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)
    png = b'\x89PNG\r\n\x1a\n' \
        + chunk(b'IHDR', ihdr) \
        + chunk(b'IDAT', zlib.compress(bytes(scanlines), 9)) \
        + chunk(b'IEND', b'')
    with open(path, 'wb') as fh:
        fh.write(png)
    return hashlib.md5(png).hexdigest()


def frame_seconds(index):
    """58-frame ping-pong: 30 forward, then 28 mirrored back."""
    if index < FORWARD:
        return index * STEP
    return (58 - index) * STEP


def generate_set(name, width, height, tablet, out_dir):
    md5s = []
    for index in range(58):
        frame = render(width, height, frame_seconds(index), tablet)
        md5s.append(encode_png(f'{out_dir}/{name}_{index:02d}.png', frame))
        if index % 10 == 0:
            print(f'  {name}_{index:02d} rendered', flush=True)
    # ping-pong sanity: frame k+2 mirrors frame 30-k segment
    for k in range(1, FORWARD - 1):
        mirrored = 58 - k
        if md5s[k] != md5s[mirrored]:
            print(f'  WARNING: {name}_{k:02d} != {name}_{mirrored} (mirror broken)')
            return False
    print(f'  {name}: 58 frames, ping-pong mirror verified (e.g. '
          f'{name}_31 == {name}_27: {md5s[31] == md5s[27]})')
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--out-dir', default='harmonyos/native-app/entry/src/main/resources/base/media')
    args = parser.parse_args()
    ok = True
    print('phone set: 200x432, harnessPhoneRibbons, 1.85x calibration')
    ok = generate_set('flow_loop', 200, 432, tablet=False, out_dir=args.out_dir) and ok
    print('pad set: 240x240, tablet fieldUV + harnessPadRibbons, 1.85x calibration')
    ok = generate_set('pad_loop', 240, 240, tablet=True, out_dir=args.out_dir) and ok
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
