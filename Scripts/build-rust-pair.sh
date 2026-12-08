#!/usr/bin/env bash
# 構建 RustPair Rust 靜態庫（aarch64-apple-ios，部署目標 15.0）
# 佈局比照 Scripts/build-rust-login.sh：
#   build/rust-pair-out/include/rust_pair.h
#   build/rust-pair-out/lib/iphoneos/librust_pair.a
# project.yml 以 $(PLATFORM_NAME) 挑 lib 目錄、以 include 目錄找標頭。
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
export IPHONEOS_DEPLOYMENT_TARGET=15.0

# GitHub macOS images ship rustup; make sure the iOS target is present.
if command -v rustup >/dev/null 2>&1; then
  rustup target add aarch64-apple-ios
fi

cd "$root/RustPair"
cargo build --release --target aarch64-apple-ios

out="$root/build/rust-pair-out"
mkdir -p "$out/include" "$out/lib/iphoneos"
cp include/rust_pair.h "$out/include/"
cp target/aarch64-apple-ios/release/librust_pair.a "$out/lib/iphoneos/"
echo "staged -> $out"
