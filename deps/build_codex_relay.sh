#!/usr/bin/env bash
# Build the Codex relay transport kernel (Rust) for iOS device (arm64).
#
# Outputs:
#   deps/libs/libcodex_relay_core.a   linked by the Minis target (-lcodex_relay_core)
#   deps/include/codex_relay.h        C ABI header imported by the bridging header
#
# The crate lives in deps/codex-relay and is intentionally self-contained:
# it only depends on reqwest/rustls/tokio/serde_json, all of which build for
# aarch64-apple-ios without the desktop-only patches codex-rs itself needs
# (process spawn / sandbox / PTY are not part of the transport kernel).
#
# Environment:
#   CODEX_RELAY_CRYPTO=aws-lc (default, matches codex-rs) | ring (fallback)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE="$ROOT/deps/codex-relay"
TARGET_TRIPLE="aarch64-apple-ios"
TARGET_DIR="$ROOT/deps/build/codex-relay-target"
OUT_LIB_DIR="$ROOT/deps/libs"
OUT_INC_DIR="$ROOT/deps/include"
OUT_LIB="$OUT_LIB_DIR/libcodex_relay_core.a"

if ! command -v cargo >/dev/null 2>&1; then
  if [ -x "$HOME/.cargo/bin/cargo" ]; then
    export PATH="$HOME/.cargo/bin:$PATH"
  else
    echo "error: cargo not found (GitHub macOS runners ship rustup in ~/.cargo)" >&2
    exit 1
  fi
fi

# Keep C objects compiled by aws-lc-sys / ring aligned with the iOS deployment
# target used for the Swift/Rust link.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
export CARGO_TERM_COLOR=never
export CARGO_NET_GIT_FETCH_WITH_CLI=true

if command -v xcrun >/dev/null 2>&1; then
  IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  CC_IOS="$(xcrun --sdk iphoneos --find clang)"
  CXX_IOS="$(xcrun --sdk iphoneos --find clang++)"
  AR_IOS="$(xcrun --sdk iphoneos --find ar)"
  export CC_aarch64_apple_ios="$CC_IOS"
  export CXX_aarch64_apple_ios="$CXX_IOS"
  export AR_aarch64_apple_ios="$AR_IOS"
  # cc-rs also checks hyphenated target triples; bash cannot `export` those
  # identifiers, so they are injected via `env` on the cargo call below.
  HYPHEN_ENV=(
    "CC_aarch64-apple-ios=$CC_IOS"
    "CXX_aarch64-apple-ios=$CXX_IOS"
    "AR_aarch64-apple-ios=$AR_IOS"
    "AWS_LC_SYS_NO_JITTER_ENTROPY_aarch64_apple_ios=1"
  )
  export CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$CC_IOS"
  # aws-lc jitter entropy is problematic on cross builds; upstream disables it
  # for iOS too.
  export AWS_LC_SYS_NO_JITTER_ENTROPY=1
  export AWS_LC_SYS_NO_JITTER_ENTROPY_aarch64_apple_ios=1
  mkdir -p "$TARGET_DIR"
  cat > "$TARGET_DIR/ios-toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER "$CC_IOS")
set(CMAKE_CXX_COMPILER "$CXX_IOS")
set(CMAKE_AR "$AR_IOS")
set(CMAKE_OSX_SYSROOT "$IOS_SDK")
set(CMAKE_OSX_DEPLOYMENT_TARGET "16.0")
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
EOF
  export CMAKE_TOOLCHAIN_FILE="$TARGET_DIR/ios-toolchain.cmake"
fi

HYPHEN_ENV=()
CRYPTO="${CODEX_RELAY_CRYPTO:-aws-lc}"
FEATURE_ARGS=(--no-default-features --features aws-lc-provider)
if [ "$CRYPTO" = "ring" ]; then
  FEATURE_ARGS=(--no-default-features --features ring-provider)
fi

echo "==> $(rustc --version) (crypto=$CRYPTO, min iOS $IPHONEOS_DEPLOYMENT_TARGET)"
if command -v rustup >/dev/null 2>&1; then
  if ! rustup target list --installed 2>/dev/null | grep -qx "$TARGET_TRIPLE"; then
    echo "==> installing rust target $TARGET_TRIPLE"
    rustup target add "$TARGET_TRIPLE"
  fi
fi

mkdir -p "$OUT_LIB_DIR" "$OUT_INC_DIR" "$TARGET_DIR"

build_kernel() {
  echo "==> cargo build --release --target $TARGET_TRIPLE (crypto=$1)"
  env ${HYPHEN_ENV[@]+"${HYPHEN_ENV[@]}"} cargo build \
    --manifest-path "$CRATE/Cargo.toml" \
    --release \
    --target "$TARGET_TRIPLE" \
    --target-dir "$TARGET_DIR" \
    --no-default-features --features "$1"
}

if ! build_kernel "${CRYPTO}-provider"; then
  if [ "$CRYPTO" = "aws-lc" ]; then
    echo "==> aws-lc build failed, retrying with ring provider" >&2
    build_kernel "ring-provider"
  else
    exit 1
  fi
fi

BUILT="$TARGET_DIR/$TARGET_TRIPLE/release/libcodex_relay_core.a"
test -f "$BUILT" || { echo "error: $BUILT missing" >&2; exit 1; }

cp -f "$BUILT" "$OUT_LIB"
cp -f "$CRATE/include/codex_relay.h" "$OUT_INC_DIR/codex_relay.h"

echo "==> $OUT_LIB"
ls -lh "$OUT_LIB"
file "$OUT_LIB" || true
