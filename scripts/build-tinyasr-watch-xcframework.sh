#!/usr/bin/env bash
set -euo pipefail

# Builds Packages/TinyASRWatch/TinyASRWatch.xcframework
# (watchOS arm64+arm64_32 + watchOS Simulator arm64+x86_64)
# from the pinned dkaraush/tinyasr commit matching muesli-ios.
#
# Requirements:
#   - Rust >= 1.97.1 (1.92.0 has a stdlib condvar.rs i32/i64 bug on arm64_32-apple-watchos)
#   - rustup component add rust-src --toolchain <RUST_TOOLCHAIN>
#   - Xcode with watchOS & watchOS Simulator SDKs
#
# Key watchOS build flags:
#   - WATCHOS_DEPLOYMENT_TARGET=10.0  (matches MuesliWatch)
#   - RUSTC_BOOTSTRAP=1 + -Z build-std=std,panic_abort  (Tier-3 watchOS targets with std so tinyasr_load_file works)
#   - CARGO_PROFILE_RELEASE_LTO=false + RUSTFLAGS="-C embed-bitcode=no"
#       (eliminates LLVM __LLVM,__bitcode sections so archives stay compact and App Store compliant)

TINYASR_REPO="${TINYASR_REPO:-https://github.com/dkaraush/tinyasr.git}"
TINYASR_COMMIT="${TINYASR_COMMIT:-ded454fb883c967cbb970a866170ada4b7f85fc9}"
RUST_TOOLCHAIN="${RUST_TOOLCHAIN:-1.97.1}"
WATCHOS_DEPLOYMENT_TARGET="${WATCHOS_DEPLOYMENT_TARGET:-10.0}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="${1:-$REPO_ROOT/Packages/TinyASRWatch/TinyASRWatch.xcframework}"
LICENSE_DST="$REPO_ROOT/Packages/TinyASRWatch/LICENSE"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tinyasr-watch-xcfw.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Cloning $TINYASR_REPO @ $TINYASR_COMMIT (sparse, excluding models/)..."
git clone --filter=blob:none --no-checkout --sparse "$TINYASR_REPO" "$WORK_DIR/src"
git -C "$WORK_DIR/src" sparse-checkout set --no-cone Cargo.toml LICENSE README.md include src
git -C "$WORK_DIR/src" fetch --depth 1 origin "$TINYASR_COMMIT"
git -C "$WORK_DIR/src" checkout --detach "$TINYASR_COMMIT"

cd "$WORK_DIR/src"

export WATCHOS_DEPLOYMENT_TARGET
export RUSTC_BOOTSTRAP=1
export CARGO_PROFILE_RELEASE_LTO=false
export RUSTFLAGS="-C embed-bitcode=no"

for target in \
  aarch64-apple-watchos \
  arm64_32-apple-watchos \
  aarch64-apple-watchos-sim \
  x86_64-apple-watchos-sim
do
  echo "Building $target (Rust +$RUST_TOOLCHAIN, watchOS $WATCHOS_DEPLOYMENT_TARGET)..."
  cargo +"$RUST_TOOLCHAIN" build --release --features c-api \
    -Z build-std=std,panic_abort \
    --target "$target"
done

mkdir -p "$WORK_DIR/watchos" "$WORK_DIR/watchsim" "$WORK_DIR/headers"

lipo -create \
  target/aarch64-apple-watchos/release/libtinyasr.a \
  target/arm64_32-apple-watchos/release/libtinyasr.a \
  -output "$WORK_DIR/watchos/libtinyasr.a"

lipo -create \
  target/aarch64-apple-watchos-sim/release/libtinyasr.a \
  target/x86_64-apple-watchos-sim/release/libtinyasr.a \
  -output "$WORK_DIR/watchsim/libtinyasr.a"

strip -S -x "$WORK_DIR/watchos/libtinyasr.a"
strip -S -x "$WORK_DIR/watchsim/libtinyasr.a"

cp include/tinyasr.h include/tinylid.h "$WORK_DIR/headers/"
cat > "$WORK_DIR/headers/module.modulemap" <<'EOF'
module CTinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF

rm -rf "$OUTPUT_DIR"
xcodebuild -create-xcframework \
  -library "$WORK_DIR/watchos/libtinyasr.a" -headers "$WORK_DIR/headers" \
  -library "$WORK_DIR/watchsim/libtinyasr.a" -headers "$WORK_DIR/headers" \
  -output "$OUTPUT_DIR"

cp LICENSE "$LICENSE_DST"

echo "Built $OUTPUT_DIR:"
du -sh "$OUTPUT_DIR" "$OUTPUT_DIR"/*/libtinyasr.a
