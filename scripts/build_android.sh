#!/usr/bin/env bash
# Build the Rust engine for Android (arm64-v8a) and stage it into Flutter's jniLibs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"
TARGET=aarch64-linux-android
if ! rustup target list --installed | grep -q "$TARGET"; then
  rustup target add "$TARGET"
fi

if command -v cargo-ndk >/dev/null 2>&1; then
  (cd "$ROOT/engine" && cargo ndk -t arm64-v8a -o "$ROOT/app/android/app/src/main/jniLibs" build --release)
else
  CC_aarch64_linux_android="${CC_aarch64_linux_android:-aarch64-linux-android-clang}" \
  CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="${CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER:-aarch64-linux-android-clang}" \
  cargo build --release --manifest-path "$ROOT/engine/Cargo.toml" --target "$TARGET"
  mkdir -p "$ROOT/app/android/app/src/main/jniLibs/arm64-v8a"
  cp "$ROOT/engine/target/$TARGET/release/libwebengine.so" \
     "$ROOT/app/android/app/src/main/jniLibs/arm64-v8a/libwebengine.so"
fi

echo "Android engine staged: app/android/app/src/main/jniLibs/arm64-v8a/libwebengine.so"
echo "Next: cd app && flutter build apk --release   (needs Android SDK + NDK)"
