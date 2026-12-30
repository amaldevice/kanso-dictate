#!/usr/bin/env bash
set -euo pipefail

# Builds the pinned TinyASR library (arm64) into .build/tinyasr/lib for the
# TinyASR engine. build-app.sh runs this and copies the library into the app.
# Needs Rust 1.85 or newer. TinyASRLibrary.swift declares the C signatures of
# this commit, so check include/tinyasr.h before moving the pin.

COMMIT="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
URL="https://github.com/dkaraush/tinyasr.git"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${ROOT}/.build/tinyasr"
SRC="${DEST}/src"

if ! command -v cargo >/dev/null 2>&1; then
  echo "ERROR: cargo not found. Install Rust (https://rustup.rs) to build TinyASR." >&2
  exit 1
fi

# Source only: the repository also holds over 1 GB of models, which the app
# downloads itself. An edited or different checkout is fetched again.
if [[ "$(git -C "${SRC}" rev-parse HEAD 2>/dev/null)" != "${COMMIT}" ||
      -n "$(git -C "${SRC}" status --porcelain 2>/dev/null)" ]]; then
  echo "==> Fetching tinyasr ${COMMIT:0:7}..."
  rm -rf "${SRC}"
  git init -q "${SRC}"
  git -C "${SRC}" remote add origin "${URL}"
  git -C "${SRC}" sparse-checkout set src include
  git -C "${SRC}" fetch -q --depth 1 --filter=blob:none origin "${COMMIT}"
  git -C "${SRC}" checkout -q FETCH_HEAD
fi

echo "==> Building tinyasr..."
MACOSX_DEPLOYMENT_TARGET=14.0 cargo rustc --release --features c-api --lib --crate-type cdylib \
  --target aarch64-apple-darwin --manifest-path "${SRC}/Cargo.toml" --target-dir "${DEST}/target"

mkdir -p "${DEST}/lib"
cp "${DEST}/target/aarch64-apple-darwin/release/libtinyasr.dylib" "${DEST}/lib/"
# Drop the build machine's path from the install name, then re-sign.
install_name_tool -id @rpath/libtinyasr.dylib "${DEST}/lib/libtinyasr.dylib" 2>/dev/null
codesign --force --sign - "${DEST}/lib/libtinyasr.dylib"
echo "==> tinyasr ready in .build/tinyasr/lib"
