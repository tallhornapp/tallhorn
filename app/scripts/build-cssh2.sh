#!/usr/bin/env bash
# Builds Vendor/CSSH2.xcframework: libssh2 (static, universal arm64 + x86_64, macOS 15.0) with
# the OpenSSL crypto backend, compiled against the SAME OpenSSL that build-cmongo.sh ships in
# Vendor/COpenSSL.xcframework. libCSSH2.a contains only libssh2; its OpenSSL symbols are
# undefined and resolved by SuiteKit's OpenSSL product, so the app carries one OpenSSL.
# Headers + a nested Clang module map live at Headers/CSSH2/. Used by SuiteKit's SuiteSSH.
#
# Usage: scripts/build-cssh2.sh [--clean]
#
# Requires build/cmongo/prefix/openssl (runs build-cmongo.sh first if it is missing).
# Bump the version ONLY here together with its SHA-256 pin, then refresh Vendor/CSSH2-licenses.
set -euo pipefail

# ---------------------------------------------------------------------------------------
# Pinned version and checksum (SHA-256 of the upstream release tarball; verified against
# both github.com/libssh2 releases and libssh2.org/download on 2026-09-28)
# ---------------------------------------------------------------------------------------
LIBSSH2_VERSION="1.11.1"
LIBSSH2_URL="https://github.com/libssh2/libssh2/releases/download/libssh2-${LIBSSH2_VERSION}/libssh2-${LIBSSH2_VERSION}.tar.gz"
LIBSSH2_SHA256="d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7"

DEPLOYMENT_TARGET="15.0"
ARCHS=(arm64 x86_64)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$ROOT/build/cssh2"
SRC="$BUILD/src"
STAMPS="$BUILD/stamps"
OUT_VENDOR="$ROOT/Vendor"
XCFRAMEWORK="$OUT_VENDOR/CSSH2.xcframework"
LICENSES="$OUT_VENDOR/CSSH2-licenses"
OPENSSL_PREFIX="$ROOT/build/cmongo/prefix/openssl"

JOBS="$(sysctl -n hw.ncpu)"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

for tool in curl shasum cmake lipo libtool xcodebuild xcrun ditto swift nm; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

if [[ "${1:-}" == "--clean" ]]; then
  log "Cleaning $BUILD (keeping downloaded tarballs)"
  find "$BUILD" -mindepth 1 -maxdepth 1 ! -name src -exec rm -rf {} + 2>/dev/null || true
fi

if [[ ! -f "$OPENSSL_PREFIX/lib/libcrypto.a" ]]; then
  log "OpenSSL prefix missing; running build-cmongo.sh first"
  "$ROOT/scripts/build-cmongo.sh"
fi

mkdir -p "$SRC" "$STAMPS" "$OUT_VENDOR" "$BUILD/logs"

export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
unset CFLAGS CPPFLAGS LDFLAGS CC CXX PKG_CONFIG_PATH OPENSSL_ROOT_DIR || true
export CC="$(xcrun --find clang)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT

START_TIME=$SECONDS

# ---------------------------------------------------------------------------------------
# Download + verify
# ---------------------------------------------------------------------------------------
TGZ="$SRC/$(basename "$LIBSSH2_URL")"
if [[ ! -f "$TGZ" ]]; then
  log "Downloading $(basename "$TGZ")"
  curl -fL --retry 3 --silent --show-error -o "$TGZ.part" "$LIBSSH2_URL"
  mv "$TGZ.part" "$TGZ"
fi
actual="$(shasum -a 256 "$TGZ" | awk '{print $1}')"
[[ "$actual" == "$LIBSSH2_SHA256" ]] \
  || die "checksum mismatch for $(basename "$TGZ"): expected $LIBSSH2_SHA256, got $actual (delete it to re-download)"

# ---------------------------------------------------------------------------------------
# libssh2 (universal in one CMake pass)
# ---------------------------------------------------------------------------------------
PREFIX="$BUILD/prefix/libssh2"
STAMP="$STAMPS/libssh2-$LIBSSH2_VERSION"
if [[ ! -f "$STAMP" ]]; then
  log "libssh2 $LIBSSH2_VERSION (universal, OpenSSL backend)"
  src="$BUILD/work/libssh2"
  rm -rf "$src" "$BUILD/work/libssh2-build" "$PREFIX"; mkdir -p "$src"
  tar -xzf "$TGZ" -C "$src" --strip-components 1
  cmake -S "$src" -B "$BUILD/work/libssh2-build" \
    -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    "-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local" \
    -DCMAKE_FIND_FRAMEWORK=LAST \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
    -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF \
    -DCRYPTO_BACKEND=OpenSSL \
    -DOPENSSL_ROOT_DIR="$OPENSSL_PREFIX" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DENABLE_ZLIB_COMPRESSION=OFF \
    -DENABLE_DEBUG_LOGGING=OFF \
    -DLIBSSH2_NO_DEPRECATED=ON \
    >"$BUILD/logs/libssh2-configure.log" 2>&1 || { tail -60 "$BUILD/logs/libssh2-configure.log"; exit 1; }
  cache="$BUILD/work/libssh2-build/CMakeCache.txt"
  grep -q "^OPENSSL_CRYPTO_LIBRARY:FILEPATH=$OPENSSL_PREFIX/lib/libcrypto.a" "$cache" \
    || die "libssh2 did not pick up our static OpenSSL (see $cache)"
  grep -q "^OPENSSL_INCLUDE_DIR:PATH=$OPENSSL_PREFIX/include" "$cache" \
    || die "libssh2 did not pick up our OpenSSL headers (see $cache)"
  cmake --build "$BUILD/work/libssh2-build" --parallel "$JOBS" >"$BUILD/logs/libssh2-build.log" 2>&1 \
    || { grep -n -m20 -i 'error' "$BUILD/logs/libssh2-build.log"; tail -40 "$BUILD/logs/libssh2-build.log"; exit 1; }
  cmake --install "$BUILD/work/libssh2-build" >"$BUILD/logs/libssh2-install.log" 2>&1 \
    || { tail -40 "$BUILD/logs/libssh2-install.log"; exit 1; }
  touch "$STAMP"
fi

# ---------------------------------------------------------------------------------------
# Stage: libCSSH2.a + Headers/CSSH2/{libssh2*.h, CSSH2.h, module.modulemap}
# ---------------------------------------------------------------------------------------
STAGE="$BUILD/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/Headers/CSSH2"
cp "$PREFIX/lib/libssh2.a" "$STAGE/libCSSH2.a"
archs="$(lipo -archs "$STAGE/libCSSH2.a")"
for a in "${ARCHS[@]}"; do
  [[ " $archs " == *" $a "* ]] || die "libCSSH2.a is missing $a (has: $archs)"
done
lipo -info "$STAGE/libCSSH2.a"
# One copy of OpenSSL per binary: libssh2 must only reference it.
defined="$({ nm -g -arch arm64 "$STAGE/libCSSH2.a" 2>/dev/null || true; } | grep -cE ' T _(EVP_|SSL_|OPENSSL_|BN_)' || true)"
[[ "$defined" -eq 0 ]] || die "libCSSH2.a defines OpenSSL symbols ($defined); it must link against COpenSSL"
referenced="$({ nm -g -arch arm64 "$STAGE/libCSSH2.a" 2>/dev/null || true; } | grep -cE ' U _EVP_' || true)"
[[ "$referenced" -gt 0 ]] || die "libCSSH2.a does not reference OpenSSL; wrong crypto backend?"

cp "$PREFIX"/include/libssh2*.h "$STAGE/Headers/CSSH2/"
if grep -qE '#\s*include\s*[<"](openssl|zlib)' "$STAGE"/Headers/CSSH2/*.h; then
  die "libssh2 public headers include OpenSSL/zlib headers; they would need to be shipped"
fi

{
  echo "// CSSH2 umbrella header. Generated by scripts/build-cssh2.sh — do not edit."
  echo "// libssh2 $LIBSSH2_VERSION (OpenSSL backend, see COpenSSL.xcframework)"
  cat <<'EOF'
#ifndef CSSH2_H
#define CSSH2_H

#include "libssh2.h"

// Swift cannot import function-like macros. Add tiny `static inline cssh2_*` shims here only
// when SuiteSSH needs one (it calls the *_ex functions directly otherwise).

#endif /* CSSH2_H */
EOF
} >"$STAGE/Headers/CSSH2/CSSH2.h"

cat >"$STAGE/Headers/CSSH2/module.modulemap" <<'EOF'
module CSSH2 {
  header "CSSH2.h"
  export *
}
EOF

# ---------------------------------------------------------------------------------------
# XCFramework + zip + checksum
# ---------------------------------------------------------------------------------------
log "Creating $XCFRAMEWORK"
rm -rf "$XCFRAMEWORK" "$XCFRAMEWORK.zip"
xcodebuild -create-xcframework \
  -library "$STAGE/libCSSH2.a" -headers "$STAGE/Headers" \
  -output "$XCFRAMEWORK" >/dev/null
( cd "$OUT_VENDOR" && ditto -c -k --keepParent --norsrc --noextattr CSSH2.xcframework CSSH2.xcframework.zip )
CHECKSUM="$(swift package compute-checksum "$XCFRAMEWORK.zip")"
printf '%s\n' "$CHECKSUM" >"$OUT_VENDOR/CSSH2.xcframework.zip.sha256"

# ---------------------------------------------------------------------------------------
# Licences for Acknowledgements
# ---------------------------------------------------------------------------------------
rm -rf "$LICENSES"; mkdir -p "$LICENSES"
cp "$BUILD/work/libssh2/COPYING" "$LICENSES/libssh2-COPYING.txt"
cat >"$LICENSES/VERSIONS.txt" <<EOF
libssh2           $LIBSSH2_VERSION  $LIBSSH2_URL  sha256=$LIBSSH2_SHA256
EOF

log "Done in $((SECONDS - START_TIME))s"
for a in "${ARCHS[@]}"; do
  tmp="$(mktemp)"; lipo -thin "$a" "$STAGE/libCSSH2.a" -output "$tmp"
  echo "  libCSSH2.a $a: $(( $(stat -f %z "$tmp") / 1024 )) KiB"; rm -f "$tmp"
done
echo "  zip:      $(stat -f %z "$XCFRAMEWORK.zip") bytes"
echo "  checksum: $CHECKSUM"
