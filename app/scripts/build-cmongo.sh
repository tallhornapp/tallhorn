#!/usr/bin/env bash
# Builds two universal (arm64 + x86_64), static, macOS 15.0 XCFrameworks:
#   Vendor/COpenSSL.xcframework  OpenSSL 3 (libssl + libcrypto merged into libCOpenSSL.a),
#                                headers at Headers/openssl/ (no Swift module). Exposed by
#                                SuiteKit as the `OpenSSL` product so that every C library
#                                in the app (libmongoc here, libssh2 in build-cssh2.sh) links
#                                against ONE copy of OpenSSL.
#   Vendor/CMongo.xcframework    libmongoc 2.x + libbson 2.x + zstd merged into libCMongo.a,
#                                with a nested Clang module map at Headers/CMongo/. Its OpenSSL
#                                symbols are undefined and resolved by COpenSSL at link time
#                                (MongoKit's MongoCore depends on SuiteKit's OpenSSL product).
#
# Usage: scripts/build-cmongo.sh [--clean]
#   --clean   wipe build/cmongo (except downloaded sources) before building
#
# Idempotent: each stage writes a stamp file keyed on its version and is skipped when
# the stamp exists. The final assembly (merge, headers, xcframework, zip) always runs.
# Bump versions ONLY here, update the SHA-256 pins, then record the zip checksum in
# Packages/MongoKit/Package.swift and refresh the Acknowledgements (Vendor/CMongo-licenses).
set -euo pipefail

# ---------------------------------------------------------------------------------------
# Pinned versions and checksums (SHA-256 of the upstream release tarballs)
# ---------------------------------------------------------------------------------------
MONGOC_VERSION="2.5.5"
MONGOC_URL="https://github.com/mongodb/mongo-c-driver/releases/download/${MONGOC_VERSION}/mongo-c-driver-${MONGOC_VERSION}.tar.gz"
MONGOC_SHA256="fa255802fe748b98d4464e07223e87a44c88c02c35398d7607b2f02e967395b1"

OPENSSL_VERSION="3.5.8"   # 3.5 = LTS branch (supported until 2030-04)
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"
OPENSSL_SHA256="a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2"

ZSTD_VERSION="1.5.7"
ZSTD_URL="https://github.com/facebook/zstd/releases/download/v${ZSTD_VERSION}/zstd-${ZSTD_VERSION}.tar.gz"
ZSTD_SHA256="eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3"

DEPLOYMENT_TARGET="15.0"
ARCHS=(arm64 x86_64)

# OpenSSL bakes OPENSSLDIR into the binary and, by default, auto-loads
# $OPENSSLDIR/openssl.cnf at init. The default (/usr/local/ssl) is user-writable on
# Intel Macs with Homebrew, i.e. a config-injection vector, and Homebrew/LibreSSL
# configs there are not ours. Point it at a root-owned, never-existing path instead.
# Bison always passes an explicit ca_file (TLSTrustStore), so no default CA dir is needed.
OPENSSL_DIR_BAKED="/var/empty/cmongo-openssl"

# ---------------------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------------------
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$ROOT/build/cmongo"
SRC="$BUILD/src"
STAMPS="$BUILD/stamps"
OUT_VENDOR="$ROOT/Vendor"
XCFRAMEWORK="$OUT_VENDOR/CMongo.xcframework"
LICENSES="$OUT_VENDOR/CMongo-licenses"
OPENSSL_XCFRAMEWORK="$OUT_VENDOR/COpenSSL.xcframework"
OPENSSL_LICENSES="$OUT_VENDOR/COpenSSL-licenses"

JOBS="$(sysctl -n hw.ncpu)"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --clean: everything under build/cmongo except the downloaded tarballs. A fresh clone has nothing to clean.
clean_build() {
  log "Cleaning $BUILD (keeping downloaded tarballs)"
  [[ -d "$BUILD" ]] || return 0
  find "$BUILD" -mindepth 1 -maxdepth 1 ! -name src -exec rm -rf {} +
  [[ -d "$SRC" ]] || return 0
  find "$SRC" -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +
}

# XCFramework, zip and checksum file. Called directly, never inside $(…) where bash ignores `set -e`, and it checks
# each output: a failed step stops the build instead of leaving an empty checksum behind a "Done".
make_xcframework() { # stage-dir lib-name xcframework-path -> <path>, <path>.zip, <path>.zip.sha256
  local stage="$1" lib="$2" out="$3" sum
  log "Creating $out"
  rm -rf "$out" "$out.zip" "$out.zip.sha256"
  xcodebuild -create-xcframework \
    -library "$stage/$lib" -headers "$stage/Headers" \
    -output "$out" >/dev/null || die "xcodebuild -create-xcframework failed for $lib"
  [[ -d "$out" ]] || die "xcodebuild did not create $out"
  ( cd "$(dirname "$out")" && ditto -c -k --keepParent --norsrc --noextattr "$(basename "$out")" "$(basename "$out").zip" ) \
    || die "zipping $out failed"
  [[ -s "$out.zip" ]] || die "zipping did not create $out.zip"
  sum="$(swift package compute-checksum "$out.zip")" || die "computing the checksum of $out.zip failed"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || die "unexpected checksum for $out.zip: '$sum'"
  printf '%s\n' "$sum" >"$out.zip.sha256"
}

# Sourcing this file (scripts/test_build_cmongo.py does) only defines the functions above.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

for tool in curl shasum cmake pkg-config lipo libtool xcodebuild xcrun make ditto swift; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

if [[ "${1:-}" == "--clean" ]]; then
  clean_build
fi

mkdir -p "$SRC" "$STAMPS" "$OUT_VENDOR"

# A clean, reproducible environment: never pick up Homebrew's OpenSSL/zstd/zlib.
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
unset CFLAGS CPPFLAGS LDFLAGS CC CXX PKG_CONFIG_PATH OPENSSL_ROOT_DIR || true
export CC="$(xcrun --find clang)"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT

START_TIME=$SECONDS

# ---------------------------------------------------------------------------------------
# Download + verify
# ---------------------------------------------------------------------------------------
fetch() { # url sha256 -> path of verified tarball
  local url="$1" sha="$2" file
  file="$SRC/$(basename "$url")"
  if [[ ! -f "$file" ]]; then
    log "Downloading $(basename "$url")" >&2
    curl -fL --retry 3 --silent --show-error -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [[ "$actual" != "$sha" ]]; then
    die "checksum mismatch for $(basename "$file"): expected $sha, got $actual (delete the file to re-download)"
  fi
  printf '%s\n' "$file"
}

extract() { # tarball dest-dir (fresh copy)
  rm -rf "$2"; mkdir -p "$2"
  tar -xzf "$1" -C "$2" --strip-components 1
}

MONGOC_TGZ="$(fetch "$MONGOC_URL" "$MONGOC_SHA256")"
OPENSSL_TGZ="$(fetch "$OPENSSL_URL" "$OPENSSL_SHA256")"
ZSTD_TGZ="$(fetch "$ZSTD_URL" "$ZSTD_SHA256")"

# ---------------------------------------------------------------------------------------
# OpenSSL (per arch, then lipo)
# ---------------------------------------------------------------------------------------
OPENSSL_PREFIX="$BUILD/prefix/openssl"          # universal
build_openssl_arch() {
  local arch="$1"
  local stamp="$STAMPS/openssl-$OPENSSL_VERSION-$arch"
  local prefix="$BUILD/prefix/openssl-$arch"
  [[ -f "$stamp" ]] && return 0
  log "OpenSSL $OPENSSL_VERSION ($arch)"
  local src="$BUILD/work/openssl-$arch"
  extract "$OPENSSL_TGZ" "$src"
  rm -rf "$prefix"
  (
    cd "$src"
    ./Configure "darwin64-$arch-cc" \
      no-shared no-tests no-apps no-docs no-legacy no-engine no-module \
      no-dso no-ssl3 no-comp no-autoload-config \
      "-mmacosx-version-min=$DEPLOYMENT_TARGET" \
      --prefix="$prefix" --libdir=lib --openssldir="$OPENSSL_DIR_BAKED" \
      >"$BUILD/logs/openssl-configure-$arch.log" 2>&1 \
      || { tail -40 "$BUILD/logs/openssl-configure-$arch.log"; exit 1; }
    make -j"$JOBS" build_libs >"$BUILD/logs/openssl-build-$arch.log" 2>&1 \
      || { tail -40 "$BUILD/logs/openssl-build-$arch.log"; exit 1; }
    make install_dev >"$BUILD/logs/openssl-install-$arch.log" 2>&1 \
      || { tail -40 "$BUILD/logs/openssl-install-$arch.log"; exit 1; }
  )
  touch "$stamp"
}

mkdir -p "$BUILD/logs"
for a in "${ARCHS[@]}"; do build_openssl_arch "$a"; done

OPENSSL_STAMP="$STAMPS/openssl-$OPENSSL_VERSION-universal"
if [[ ! -f "$OPENSSL_STAMP" ]]; then
  log "OpenSSL: lipo universal"
  rm -rf "$OPENSSL_PREFIX"; mkdir -p "$OPENSSL_PREFIX/lib/pkgconfig"
  # Headers are arch-independent in OpenSSL 3 (configuration.h only differs in comments
  # for the darwin64 targets); verify that instead of assuming it.
  if ! diff -r -I '^ \* ' "$BUILD/prefix/openssl-arm64/include" "$BUILD/prefix/openssl-x86_64/include" >/dev/null; then
    diff -r "$BUILD/prefix/openssl-arm64/include" "$BUILD/prefix/openssl-x86_64/include" || true
    die "OpenSSL headers differ between architectures"
  fi
  cp -R "$BUILD/prefix/openssl-arm64/include" "$OPENSSL_PREFIX/include"
  for lib in libssl.a libcrypto.a; do
    lipo -create "$BUILD/prefix/openssl-arm64/lib/$lib" "$BUILD/prefix/openssl-x86_64/lib/$lib" \
      -output "$OPENSSL_PREFIX/lib/$lib"
  done
  touch "$OPENSSL_STAMP"
fi

# ---------------------------------------------------------------------------------------
# zstd (universal in one CMake pass; installs libzstd.pc for libmongoc's pkg-config probe)
# ---------------------------------------------------------------------------------------
ZSTD_PREFIX="$BUILD/prefix/zstd"
ZSTD_STAMP="$STAMPS/zstd-$ZSTD_VERSION"
if [[ ! -f "$ZSTD_STAMP" ]]; then
  log "zstd $ZSTD_VERSION (universal)"
  src="$BUILD/work/zstd"
  extract "$ZSTD_TGZ" "$src"
  rm -rf "$ZSTD_PREFIX" "$BUILD/work/zstd-build"
  cmake -S "$src/build/cmake" -B "$BUILD/work/zstd-build" \
    -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    "-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" \
    -DCMAKE_INSTALL_PREFIX="$ZSTD_PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_SHARED=OFF \
    -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF -DZSTD_BUILD_CONTRIB=OFF \
    -DZSTD_LEGACY_SUPPORT=OFF -DZSTD_MULTITHREAD_SUPPORT=ON \
    >"$BUILD/logs/zstd-configure.log" 2>&1 || { tail -40 "$BUILD/logs/zstd-configure.log"; exit 1; }
  cmake --build "$BUILD/work/zstd-build" --parallel "$JOBS" >"$BUILD/logs/zstd-build.log" 2>&1 \
    || { tail -40 "$BUILD/logs/zstd-build.log"; exit 1; }
  cmake --install "$BUILD/work/zstd-build" >"$BUILD/logs/zstd-install.log" 2>&1 \
    || { tail -40 "$BUILD/logs/zstd-install.log"; exit 1; }
  [[ -f "$ZSTD_PREFIX/lib/pkgconfig/libzstd.pc" ]] || die "zstd install did not produce libzstd.pc"
  touch "$ZSTD_STAMP"
fi

# ---------------------------------------------------------------------------------------
# libmongoc + libbson (universal in one CMake pass)
# ---------------------------------------------------------------------------------------
MONGOC_PREFIX="$BUILD/prefix/mongoc"
MONGOC_STAMP="$STAMPS/mongoc-$MONGOC_VERSION"
if [[ ! -f "$MONGOC_STAMP" ]]; then
  log "libmongoc/libbson $MONGOC_VERSION (universal)"
  src="$BUILD/work/mongo-c-driver"
  extract "$MONGOC_TGZ" "$src"
  rm -rf "$MONGOC_PREFIX" "$BUILD/work/mongoc-build"
  # pkg-config must see ONLY our zstd (not Homebrew's).
  PKG_CONFIG_LIBDIR="$ZSTD_PREFIX/lib/pkgconfig" \
  cmake -S "$src" -B "$BUILD/work/mongoc-build" \
    -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    "-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" \
    -DCMAKE_INSTALL_PREFIX="$MONGOC_PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local" \
    -DCMAKE_FIND_FRAMEWORK=LAST \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    -DENABLE_TESTS=OFF -DENABLE_EXAMPLES=OFF \
    -DENABLE_HTML_DOCS=OFF -DENABLE_MAN_PAGES=OFF -DENABLE_UNINSTALL=OFF \
    -DENABLE_SSL=OPENSSL \
    -DOPENSSL_ROOT_DIR="$OPENSSL_PREFIX" -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DENABLE_SASL=OFF \
    -DENABLE_ZSTD=ON -DENABLE_SNAPPY=OFF -DENABLE_ZLIB=BUNDLED \
    -DENABLE_SRV=ON \
    -DENABLE_SHM_COUNTERS=OFF \
    -DENABLE_CLIENT_SIDE_ENCRYPTION=OFF \
    -DENABLE_MONGODB_AWS_AUTH=ON \
    -DUSE_BUNDLED_UTF8PROC=ON \
    >"$BUILD/logs/mongoc-configure.log" 2>&1 || { tail -60 "$BUILD/logs/mongoc-configure.log"; exit 1; }
  # Fail loudly if CMake silently picked up anything other than our OpenSSL/zstd.
  cache="$BUILD/work/mongoc-build/CMakeCache.txt"
  grep -q "^OPENSSL_CRYPTO_LIBRARY:FILEPATH=$OPENSSL_PREFIX/lib/libcrypto.a" "$cache" \
    || die "libmongoc did not pick up our static OpenSSL (see $cache)"
  grep -q "Found zstd version $ZSTD_VERSION" "$BUILD/logs/mongoc-configure.log" \
    || die "libmongoc did not find zstd $ZSTD_VERSION (see $BUILD/logs/mongoc-configure.log)"
  cmake --build "$BUILD/work/mongoc-build" --parallel "$JOBS" >"$BUILD/logs/mongoc-build.log" 2>&1 \
    || { grep -n -m20 -i 'error' "$BUILD/logs/mongoc-build.log"; tail -40 "$BUILD/logs/mongoc-build.log"; exit 1; }
  cmake --install "$BUILD/work/mongoc-build" >"$BUILD/logs/mongoc-install.log" 2>&1 \
    || { tail -40 "$BUILD/logs/mongoc-install.log"; exit 1; }
  touch "$MONGOC_STAMP"
fi

# ---------------------------------------------------------------------------------------
# Merge into libCMongo.a (no OpenSSL) and libCOpenSSL.a
# ---------------------------------------------------------------------------------------
STAGE="$BUILD/stage"
OSTAGE="$BUILD/stage-openssl"
rm -rf "$STAGE" "$OSTAGE"; mkdir -p "$STAGE/Headers/CMongo" "$OSTAGE/Headers"

find_one() { # dir name -> exactly one match
  local m; m="$(find "$1" -name "$2" -type f)"
  [[ -n "$m" && "$(wc -l <<<"$m")" -eq 1 ]] || die "expected exactly one $2 under $1, got: ${m:-none}"
  printf '%s\n' "$m"
}
LIBMONGOC="$(find_one "$MONGOC_PREFIX/lib" 'libmongoc2.a')"
LIBBSON="$(find_one "$MONGOC_PREFIX/lib" 'libbson2.a')"

log "Merging static archives -> libCMongo.a, libCOpenSSL.a"
libtool -static -no_warning_for_no_symbols -o "$STAGE/libCMongo.a" \
  "$LIBMONGOC" "$LIBBSON" "$ZSTD_PREFIX/lib/libzstd.a"
libtool -static -no_warning_for_no_symbols -o "$OSTAGE/libCOpenSSL.a" \
  "$OPENSSL_PREFIX/lib/libssl.a" "$OPENSSL_PREFIX/lib/libcrypto.a"

for lib in "$STAGE/libCMongo.a" "$OSTAGE/libCOpenSSL.a"; do
  archs="$(lipo -archs "$lib")"
  for a in "${ARCHS[@]}"; do
    [[ " $archs " == *" $a "* ]] || die "$(basename "$lib") is missing $a (has: $archs)"
  done
  lipo -info "$lib"
done
# One copy of OpenSSL per binary: libCMongo.a must only REFERENCE OpenSSL, never define it.
defines_openssl() { # archive -> count of core OpenSSL symbols it defines (arm64 slice)
  { nm -g -arch arm64 "$1" 2>/dev/null || true; } | grep -cE ' T _(SSL_new|EVP_DigestInit_ex|OPENSSL_init_crypto)$' || true
}
[[ "$(defines_openssl "$OSTAGE/libCOpenSSL.a")" -eq 3 ]] || die "libCOpenSSL.a does not define the core OpenSSL symbols"
[[ "$(defines_openssl "$STAGE/libCMongo.a")" -eq 0 ]] \
  || die "libCMongo.a defines OpenSSL symbols; it must link against COpenSSL instead"
cp -R "$OPENSSL_PREFIX/include/openssl" "$OSTAGE/Headers/openssl"

# ---------------------------------------------------------------------------------------
# Headers: Headers/CMongo/{bson/, mongoc/, CMongo.h, module.modulemap}
# ---------------------------------------------------------------------------------------
BSON_H="$(find_one "$MONGOC_PREFIX/include" 'bson.h' | grep '/bson/bson.h$')"
MONGOC_H="$(find_one "$MONGOC_PREFIX/include" 'mongoc.h' | grep '/mongoc/mongoc.h$')"
cp -R "$(dirname "$BSON_H")" "$STAGE/Headers/CMongo/bson"
cp -R "$(dirname "$MONGOC_H")" "$STAGE/Headers/CMongo/mongoc"
# libmongoc's public headers reach other libraries' headers only through <bson/...>
# and <mongoc/...>; OpenSSL/zstd headers are private and intentionally not shipped.
if grep -rqE '#\s*include\s*[<"](openssl|zstd|zlib)' "$STAGE/Headers/CMongo"; then
  die "public headers include OpenSSL/zstd/zlib headers; they would need to be shipped"
fi

# The installed headers use angle-bracket includes (<bson/bson-macros.h>, <mongoc/...>,
# <common-...>). Inside the nested Headers/CMongo/ directory those would only resolve with
# an extra -I .../Headers/CMongo, which neither SwiftPM nor Xcode adds for binary targets.
# Rewrite them to includer-relative quoted includes so the module is self-contained.
rewrite_includes() {
  local f rel dir prefix
  while IFS= read -r -d '' f; do
    dir="$(dirname "${f#"$STAGE/Headers/CMongo/"}")"
    # "../" once per path component below Headers/CMongo
    prefix=""
    if [[ "$dir" != "." ]]; then
      IFS='/' read -r -a parts <<<"$dir"
      for _ in "${parts[@]}"; do prefix+="../"; done
    fi
    /usr/bin/sed -E -i '' \
      -e "s|^([[:space:]]*#[[:space:]]*include[[:space:]]*)<((bson\|mongoc)/[^>]+)>|\1\"${prefix}\2\"|" \
      "$f"
  done < <(find "$STAGE/Headers/CMongo" -name '*.h' -print0)
}
rewrite_includes
if grep -rnE '#\s*include\s*<(bson|mongoc)/' "$STAGE/Headers/CMongo"; then
  die "unrewritten <bson/…>/<mongoc/…> includes remain"
fi

# Quoted heredoc for the body (it contains backticks); versions are prepended separately.
{
  echo "// CMongo umbrella header. Generated by scripts/build-cmongo.sh — do not edit."
  echo "// libmongoc $MONGOC_VERSION · libbson $MONGOC_VERSION · OpenSSL $OPENSSL_VERSION · zstd $ZSTD_VERSION"
  cat <<'EOF'
#ifndef CMONGO_H
#define CMONGO_H

#ifndef BSON_STATIC
#define BSON_STATIC 1
#endif
#ifndef MONGOC_STATIC
#define MONGOC_STATIC 1
#endif

#include "bson/bson.h"
#include "mongoc/mongoc.h"

// Swift cannot import function-like macros (BCON_*, BSON_APPEND_*, BSON_ITER_HOLDS_*).
// Add tiny `static inline cmongo_*` shims here only when MongoCore actually needs one.

// MONGOC_DEFAULT_SOCKETTIMEOUTMS is an expression macro `(1000L * 60L * 5L)`, which Swift
// does not import. Needed to reset the per-operation socket timeout (cancellation layer 2).
static inline int32_t cmongo_default_sockettimeoutms(void) {
  return (int32_t)MONGOC_DEFAULT_SOCKETTIMEOUTMS;
}
static inline int32_t cmongo_default_connecttimeoutms(void) {
  return (int32_t)MONGOC_DEFAULT_CONNECTTIMEOUTMS;
}

#endif /* CMONGO_H */
EOF
} >"$STAGE/Headers/CMongo/CMongo.h"

cat >"$STAGE/Headers/CMongo/module.modulemap" <<'EOF'
module CMongo {
  header "CMongo.h"
  export *
  link "resolv"
  link framework "Security"
  link framework "CoreFoundation"
}
EOF

# ---------------------------------------------------------------------------------------
# XCFramework + zip + checksum (make_xcframework, above)
# ---------------------------------------------------------------------------------------
make_xcframework "$STAGE" libCMongo.a "$XCFRAMEWORK"
make_xcframework "$OSTAGE" libCOpenSSL.a "$OPENSSL_XCFRAMEWORK"
CHECKSUM="$(cat "$XCFRAMEWORK.zip.sha256")"
OPENSSL_CHECKSUM="$(cat "$OPENSSL_XCFRAMEWORK.zip.sha256")"

# ---------------------------------------------------------------------------------------
# Licences for Acknowledgements
# ---------------------------------------------------------------------------------------
rm -rf "$LICENSES"; mkdir -p "$LICENSES"
MSRC="$BUILD/work/mongo-c-driver"
cp "$MSRC/COPYING" "$LICENSES/libmongoc-COPYING.txt"
cp "$MSRC/THIRD_PARTY_NOTICES" "$LICENSES/libmongoc-THIRD_PARTY_NOTICES.txt"
if [[ -f "$MSRC/src/libbson/THIRD_PARTY_NOTICES" ]]; then
  cp "$MSRC/src/libbson/THIRD_PARTY_NOTICES" "$LICENSES/libbson-THIRD_PARTY_NOTICES.txt"
fi
for f in "$MSRC"/src/zlib-*/LICENSE "$MSRC"/src/zlib-*/README; do
  [[ -f "$f" ]] && { cp "$f" "$LICENSES/zlib-$(basename "$f").txt"; break; }
done
for f in "$MSRC"/src/utf8proc-*/LICENSE.md; do
  [[ -f "$f" ]] && cp "$f" "$LICENSES/utf8proc-LICENSE.md"
done
cp "$BUILD/work/zstd/LICENSE" "$LICENSES/zstd-LICENSE.txt"
cat >"$LICENSES/VERSIONS.txt" <<EOF
libmongoc/libbson $MONGOC_VERSION  $MONGOC_URL
zstd              $ZSTD_VERSION  $ZSTD_URL
EOF
rm -rf "$OPENSSL_LICENSES"; mkdir -p "$OPENSSL_LICENSES"
cp "$BUILD/work/openssl-arm64/LICENSE.txt" "$OPENSSL_LICENSES/OpenSSL-LICENSE.txt"
cat >"$OPENSSL_LICENSES/VERSIONS.txt" <<EOF
OpenSSL           $OPENSSL_VERSION  $OPENSSL_URL
EOF

# ---------------------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------------------
slice_size() { # archive arch -> bytes of that slice
  local tmp; tmp="$(mktemp)"; lipo -thin "$2" "$1" -output "$tmp"
  stat -f %z "$tmp"; rm -f "$tmp"
}
for xc in "$XCFRAMEWORK" "$OPENSSL_XCFRAMEWORK"; do
  [[ -d "$xc" && -s "$xc.zip" && -s "$xc.zip.sha256" ]] || die "$(basename "$xc"), its zip or its checksum is missing"
done
log "Done in $((SECONDS - START_TIME))s"
for x in "$XCFRAMEWORK:$STAGE/libCMongo.a:$CHECKSUM" "$OPENSSL_XCFRAMEWORK:$OSTAGE/libCOpenSSL.a:$OPENSSL_CHECKSUM"; do
  IFS=: read -r xc lib sum <<<"$x"
  echo "  $(basename "$xc"): $(du -sh "$xc" | awk '{print $1}'), zip $(stat -f %z "$xc.zip") bytes"
  for a in "${ARCHS[@]}"; do
    echo "    $(basename "$lib") $a: $(( $(slice_size "$lib" "$a") / 1024 )) KiB"
  done
  echo "    checksum: $sum"
done
