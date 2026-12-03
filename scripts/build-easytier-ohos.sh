#!/usr/bin/env bash
# 构建 HarmonyOS 手机端 EasyTier 内嵌引擎 libeasytier_ohos.so（Rust cdylib）。
#
# 产物：harmonyos/native-app/entry/libs/arm64-v8a/libeasytier_ohos.so
# CMake 检测到该文件后会从 C 桩自动切换到真实引擎（见 entry/src/main/cpp/CMakeLists.txt）。
#
# 依赖：rustup/cargo（rustc >= 1.95）、DevEco Studio 自带 OHOS NDK、网络（首次 clone EasyTier）。
# 用法：bash scripts/build-easytier-ohos.sh [--out <path>]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
REF="${EASYTIER_REF:-v2.7.1}"
WORK="${EASYTIER_BUILD_DIR:-/tmp/easytier-ohos-build}"
TARGET=aarch64-unknown-linux-ohos
OUT="${EASYTIER_OUT:-$ROOT/harmonyos/native-app/entry/libs/arm64-v8a/libeasytier_ohos.so}"
NDK="${OHOS_NDK:-/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native}"
CLANG="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"

if [ "${1:-}" = "--out" ] && [ -n "${2:-}" ]; then OUT="$2"; fi

command -v cargo >/dev/null || { echo 'cargo 未安装：先装 rustup（https://sh.rustup.rs）' >&2; exit 1; }
[ -x "$CLANG" ] || { echo "找不到 OHOS clang: $CLANG（可用 OHOS_NDK 覆盖）" >&2; exit 1; }

# C 依赖（ring 等）用 cc-rs 构建：必须显式指定 OHOS 目标工具链，
# 否则会退回 macOS 的 cc，找不到 assert.h。
export CC_aarch64_unknown_linux_ohos="$CLANG"
export CXX_aarch64_unknown_linux_ohos="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang++"
export AR_aarch64_unknown_linux_ohos="$NDK/llvm/bin/llvm-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$CLANG"
export CFLAGS_aarch64_unknown_linux_ohos="--sysroot=$NDK/sysroot"
export CXXFLAGS_aarch64_unknown_linux_ohos="--sysroot=$NDK/sysroot"
# kcp-sys 等用 bindgen 生成绑定：libclang 必须带 OHOS sysroot 才能找到 stdlib.h
export LIBCLANG_PATH="$NDK/llvm/lib"
export BINDGEN_EXTRA_CLANG_ARGS="--target=aarch64-linux-ohos --sysroot=$NDK/sysroot -I$NDK/sysroot/usr/include"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos="--target=aarch64-linux-ohos --sysroot=$NDK/sysroot -I$NDK/sysroot/usr/include"

rustup target add "$TARGET" >/dev/null 2>&1 || true

if [ ! -d "$WORK/.git" ]; then
  echo "[1/4] clone EasyTier $REF -> $WORK"
  rm -rf "$WORK"
  git clone --depth 1 --branch "$REF" https://github.com/EasyTier/EasyTier "$WORK"
fi

echo '[2/4] 注入 wrapper crate 并调整 workspace/release 配置'
rm -rf "$WORK/easytier_ohos"
cp -R "$ROOT/harmonyos/native/easytier-ohos" "$WORK/easytier_ohos"
python3 - "$WORK" <<'PY'
import sys
from pathlib import Path
work = Path(sys.argv[1])
p = work / 'Cargo.toml'
s = p.read_text(encoding='utf-8')
if '"easytier_ohos"' not in s:
    s = s.replace('"easytier-contrib/easytier-ohrs/crates/*",', '"easytier-contrib/easytier-ohrs/crates/*",\n    "easytier_ohos", # HarmonyOS 内嵌引擎 C ABI wrapper (cdylib)', 1)
# FFI 边界需要 unwind；LTO 关掉，交叉编译快很多
s = s.replace('panic = "abort"', 'panic = "unwind"')
s = s.replace('lto = true', 'lto = false')
s = s.replace('codegen-units = 1', 'codegen-units = 16')
p.write_text(s, encoding='utf-8')
PY
mkdir -p "$WORK/easytier_ohos/.cargo"
cat > "$WORK/easytier_ohos/.cargo/config.toml" <<EOF
[build]
target = "$TARGET"

[target.$TARGET]
linker = "$CLANG"
rustflags = ["-C", "link-arg=-Wl,--build-id=none"]
EOF

echo '[3/4] cargo build --release --target '$TARGET' -p easytier_ohos'
( cd "$WORK/easytier_ohos" && cargo build --release --target "$TARGET" -p easytier_ohos )

SO="$WORK/target/$TARGET/release/libeasytier_ohos.so"
[ -f "$SO" ] || { echo "构建产物不存在: $SO" >&2; exit 1; }

echo '[4/4] 安装到 entry/libs 并校验'
mkdir -p "$(dirname "$OUT")"
cp "$SO" "$OUT"
file "$OUT"
shasum -a 256 "$OUT"
echo "OK: $OUT"
