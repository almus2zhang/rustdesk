#!/usr/bin/env bash
set -euo pipefail

# Cross-compile OpenSSL 3.3.2 (static with built-in legacy provider) and FreeRDP 3.9.0 (Android arm64-v8a)
# Outputs headers + libs to flutter/android/app/src/main/cpp/third_party/freerdp/
# and runtime .so files to flutter/android/app/src/main/jniLibs/arm64-v8a/

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$SCRIPT_DIR/android/app/src/main"
OUT_DIR="$APP_DIR/cpp/third_party/freerdp"
JNILIBS_DIR="$APP_DIR/jniLibs/arm64-v8a"
WORK_DIR="${WORK_DIR:-/tmp/rustdesk_freerdp_build}"

FREERDP_TAG="3.9.0"
OPENSSL_TAG="openssl-3.3.2"
ANDROID_API=26
ABI="arm64-v8a"

if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
  echo "[ERROR] ANDROID_NDK_HOME is not set"
  exit 1
fi

TOOLCHAIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
if [[ ! -d "$TOOLCHAIN" ]]; then
  echo "[ERROR] Linux NDK toolchain not found at $TOOLCHAIN"
  exit 1
fi

echo "[INFO] Building FreeRDP $FREERDP_TAG + static OpenSSL $OPENSSL_TAG for $ABI (API $ANDROID_API) with NDK: $ANDROID_NDK_HOME"
mkdir -p "$WORK_DIR" "$OUT_DIR/include" "$OUT_DIR/libs/$ABI" "$JNILIBS_DIR"

export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
export PATH="$TOOLCHAIN/bin:$PATH"

# 1. Build OpenSSL static library with built-in legacy provider (avoids Android BoringSSL libcrypto.so collision)
OPENSSL_PREFIX="$WORK_DIR/openssl-install-$ABI"
if [[ ! -f "$OPENSSL_PREFIX/lib/libssl.a" ]]; then
  echo "[INFO] Building OpenSSL ($OPENSSL_TAG)..."
  cd "$WORK_DIR"
  if [[ ! -d openssl ]]; then
    git clone --depth 1 --branch "$OPENSSL_TAG" https://github.com/openssl/openssl.git
  fi
  cd openssl
  ./Configure android-arm64 -D__ANDROID_API__=$ANDROID_API no-shared no-module no-tests --prefix="$OPENSSL_PREFIX"
  make -j"$(nproc)"
  make install_sw
fi

# 2. Build FreeRDP 3.9.0 shared libraries
FREERDP_INSTALL="$WORK_DIR/freerdp-install-$ABI"
echo "[INFO] Building FreeRDP ($FREERDP_TAG)..."
cd "$WORK_DIR"
if [[ ! -d FreeRDP ]]; then
  git clone --depth 1 --branch "$FREERDP_TAG" https://github.com/FreeRDP/FreeRDP.git
fi

rm -rf "$WORK_DIR/freerdp-build-$ABI"
cmake -S "$WORK_DIR/FreeRDP" -B "$WORK_DIR/freerdp-build-$ABI" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI="$ABI" \
  -DANDROID_PLATFORM="android-$ANDROID_API" \
  -DANDROID_STL=c++_shared \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$FREERDP_INSTALL" \
  -DOPENSSL_ROOT_DIR="$OPENSSL_PREFIX" \
  -DOPENSSL_INCLUDE_DIR="$OPENSSL_PREFIX/include" \
  -DOPENSSL_CRYPTO_LIBRARY="$OPENSSL_PREFIX/lib/libcrypto.a" \
  -DOPENSSL_SSL_LIBRARY="$OPENSSL_PREFIX/lib/libssl.a" \
  -DBUILD_SHARED_LIBS=ON \
  -DWITH_CLIENT_COMMON=ON \
  -DWITH_CLIENT_CHANNELS=ON \
  -DWITH_CLIENT_SDL=OFF \
  -DWITH_ANDROID_CLIENT=OFF \
  -DWITH_SERVER=OFF \
  -DWITH_SHADOW=OFF \
  -DWITH_SAMPLE=OFF \
  -DWITH_AAD=OFF \
  -DWITH_CUPS=OFF \
  -DWITH_WAYLAND=OFF \
  -DWITH_X11=OFF \
  -DWITH_FFMPEG=OFF \
  -DWITH_SWSCALE=OFF \
  -DWITH_DSP_FFMPEG=OFF \
  -DWITH_OPENH264=OFF \
  -DWITH_URBDRC=OFF \
  -DWITH_ALSA=OFF \
  -DWITH_PULSE=OFF \
  -DWITH_OSS=OFF \
  -DWITH_CHANNEL_DISP=ON \
  -DWITH_CHANNEL_CLIPRDR=ON \
  -DWITH_CHANNEL_RDPSND=ON \
  -DWITH_CHANNEL_AUDIN=ON \
  -DWITH_OPENSLES=ON

cmake --build "$WORK_DIR/freerdp-build-$ABI" -j"$(nproc)"
cmake --install "$WORK_DIR/freerdp-build-$ABI"

# 3. Copy headers and libraries
echo "[INFO] Copying headers and libraries..."
cp -r "$OPENSSL_PREFIX/include/openssl" "$OUT_DIR/include/"
cp -r "$FREERDP_INSTALL/include/freerdp3/"* "$OUT_DIR/include/" 2>/dev/null || cp -r "$FREERDP_INSTALL/include/"* "$OUT_DIR/include/"
cp -r "$FREERDP_INSTALL/include/winpr3/"* "$OUT_DIR/include/" 2>/dev/null || true

cp "$OPENSSL_PREFIX/lib/libcrypto.a" "$OUT_DIR/libs/$ABI/"
cp "$OPENSSL_PREFIX/lib/libssl.a" "$OUT_DIR/libs/$ABI/"
cp "$FREERDP_INSTALL/lib/libfreerdp3.so" "$OUT_DIR/libs/$ABI/"
cp "$FREERDP_INSTALL/lib/libfreerdp-client3.so" "$OUT_DIR/libs/$ABI/"
cp "$FREERDP_INSTALL/lib/libwinpr3.so" "$OUT_DIR/libs/$ABI/"

cp "$FREERDP_INSTALL/lib/libfreerdp3.so" "$JNILIBS_DIR/"
cp "$FREERDP_INSTALL/lib/libfreerdp-client3.so" "$JNILIBS_DIR/"
cp "$FREERDP_INSTALL/lib/libwinpr3.so" "$JNILIBS_DIR/"

echo "[DONE] FreeRDP $FREERDP_TAG + static OpenSSL $OPENSSL_TAG ready for $ABI"
