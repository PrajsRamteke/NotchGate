#!/usr/bin/env bash
# Rebuilds Vendor/TinyASR.xcframework, the speech engine behind Notch Voice, from
# https://github.com/dkaraush/tinyasr at a pinned commit, for Apple silicon and Intel.
#
# The result is committed, so building NotchGate needs no Rust. Run this only to move to
# another tinyasr version; it needs rustup and Xcode.
set -euo pipefail

COMMIT="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
REPO="https://github.com/dkaraush/tinyasr"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/TinyASR.xcframework"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "→ Fetching tinyasr ${COMMIT:0:7} (sources only: its models are over 1 GB)"
git clone -q --filter=blob:none --no-checkout "$REPO" "$WORK/tinyasr"
cd "$WORK/tinyasr"
git sparse-checkout set --no-cone /src/ /include/ /Cargo.toml /LICENSE
git checkout -q "$COMMIT"

export MACOSX_DEPLOYMENT_TARGET=14.0
rustup component add llvm-tools >/dev/null 2>&1
OBJCOPY="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin/llvm-objcopy"
build() {
    local arch="$1" target="$2"
    rustup target add "$target" >/dev/null 2>&1
    cargo build -q --release --features c-api --target "$target" --target-dir "$WORK/build-$arch"
    # One object with only the C API visible, so Rust's own symbols can't clash with anything.
    ld -r -arch "$arch" -platform_version macos 14.0 14.0 \
        -exported_symbol '_tinyasr_*' -exported_symbol _rust_eh_personality -u _rust_eh_personality \
        $(sed -nE 's/.*fn (tinyasr_[a-z_]+)\(.*/-u _\1/p' src/ffi.rs | sort -u) \
        "$WORK/build-$arch/$target/release/libtinyasr.a" -o "$WORK/$arch.o"
    # Rust's standard library comes with LLVM bitcode, which is most of its size.
    "$OBJCOPY" --remove-section=__LLVM,__bitcode --remove-section=__LLVM,__cmdline "$WORK/$arch.o"
    strip -S -x "$WORK/$arch.o"
    libtool -static -o "$WORK/$arch.a" "$WORK/$arch.o"
}
echo "→ Building for Apple silicon and Intel"
build arm64 aarch64-apple-darwin & ARM=$!
build x86_64 x86_64-apple-darwin & INTEL=$!
wait "$ARM"
wait "$INTEL"
lipo -create "$WORK/arm64.a" "$WORK/x86_64.a" -output "$WORK/libtinyasr.a"

mkdir -p "$WORK/headers"
cp include/tinyasr.h "$WORK/headers/"
cat > "$WORK/headers/module.modulemap" <<'MAP'
module TinyASR {
    header "tinyasr.h"
    export *
}
MAP

rm -rf "$OUT"
mkdir -p "$ROOT/Vendor"
xcodebuild -create-xcframework -library "$WORK/libtinyasr.a" -headers "$WORK/headers" -output "$OUT" >/dev/null
cp LICENSE "$ROOT/Vendor/TinyASR-LICENSE"
echo "✓ $OUT ($(du -sh "$OUT" | cut -f1 | xargs))"
