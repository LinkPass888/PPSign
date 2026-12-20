#!/bin/bash
# Builds the Rust engine (RustCore/) and packages
# RustCore/SideInstallerFFI.xcframework for the Xcode project to link.
# Adapted from SideInstaller by FrizzleM (build-rust.sh).
#
# SIMULATOR=1 also builds the simulator slice; the default device-only
# build is all an IPA needs.
set -euo pipefail

SIMULATOR="${SIMULATOR:-0}"

# Match the app's deployment floor, or cc-rs objects trip linker warnings.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
if ! command -v cargo >/dev/null && [ -f "$HOME/.cargo/env" ]; then
  set +u
  source "$HOME/.cargo/env" || true
  set -u
fi

# Rewrite $HOME to /build, since Rust bakes absolute source paths in as
# string constants that survive stripping.
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=${HOME}=/build"
export CFLAGS="${CFLAGS:-} -ffile-prefix-map=${HOME}=/build"
export TARGET_CFLAGS="${TARGET_CFLAGS:-} -ffile-prefix-map=${HOME}=/build"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/RustCore"

echo "==> Building Rust static libs (release)"
cargo build --release --target aarch64-apple-ios
slices=(-library RustCore/target/aarch64-apple-ios/release/libsideinstaller_ffi.a -headers RustCore/include)
if [ "$SIMULATOR" != 0 ]; then
  cargo build --release --target aarch64-apple-ios-sim
  slices+=(-library RustCore/target/aarch64-apple-ios-sim/release/libsideinstaller_ffi.a -headers RustCore/include)
fi
if [ "${CATALYST:-0}" != 0 ]; then
  cargo build --release --target aarch64-apple-ios-macabi
  slices+=(-library RustCore/target/aarch64-apple-ios-macabi/release/libsideinstaller_ffi.a -headers RustCore/include)
fi

cd "$ROOT"
echo "==> Repackaging SideInstallerFFI.xcframework"
rm -rf "$ROOT/RustCore/SideInstallerFFI.xcframework"
xcodebuild -create-xcframework "${slices[@]}" -output "$ROOT/RustCore/SideInstallerFFI.xcframework"
echo "==> Done"
