#!/bin/sh
# Codemagic 上交叉编译贾维斯 Rust 核心 -> core/libjarvis_core.a，
# 再由 Xcode 链接进主 App（工程 LIBRARY_SEARCH_PATHS=$(SRCROOT)/core）。
# idevice pin 死 commit（core/Cargo.toml），首次构建生成的 Cargo.lock
# 作为构建产物回收，父级提交后后续构建可复现。
set -eu
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
fi
rustc --version
cargo --version
rustup target add aarch64-apple-ios
# ring 等 C 依赖交叉编译需要 iOS SDK 工具链环境
SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
export SDKROOT
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CC_aarch64_apple_ios="$(xcrun --sdk iphoneos -f clang)"
export CFLAGS_aarch64_apple_ios="-isysroot $SDKROOT -miphoneos-version-min=17.0"
cargo build --release --manifest-path core/Cargo.toml --target aarch64-apple-ios
cp core/target/aarch64-apple-ios/release/libjarvis_core.a core/libjarvis_core.a
ls -lh core/libjarvis_core.a core/Cargo.lock
file core/libjarvis_core.a || true
# 校验 C ABI 符号齐全，缺一个就让构建红在这里，别等 Xcode 链接才报
for sym in jarvis_pair_host jarvis_loopback_start jarvis_loopback_stop \
           jarvis_tunnel_connect jarvis_ensure_ddi jarvis_launch_runner \
           jarvis_session_stop; do
  if ! nm -gU core/libjarvis_core.a 2>/dev/null | grep -q " T _$sym\$"; then
    echo "FAIL libjarvis_core.a 缺符号 $sym"
    nm -gU core/libjarvis_core.a | grep jarvis || true
    exit 1
  fi
  echo "OK 符号 $sym"
done
