#!/usr/bin/env bash
set -euo pipefail

# Fetches the pinned sherpa-onnx runtime (macos-arm64, bundles ONNX Runtime)
# used by the Peel Listen 1 engine into .build/sherpa-onnx/lib. build-app.sh
# runs this and copies the libraries into the app. They are too large to commit.
# VERSION must match Sources/CSherpaOnnx/include/c-api.h: the config structs are
# passed by layout, so a mismatched header corrupts memory instead of failing.

VERSION="2.0.4"
ARCHIVE="sherpa-onnx-v${VERSION}-osx-arm64-shared-no-tts-lib"
ARCHIVE_SHA256="2862e2cbd00c5a94e1a939b48f56b9d15f3a7361535e63deb92937d1928539b5"
HEADER_SHA256="584fab7e0a2e5efc2655fcf181f5949bf2fb506fbec0994c042cdf57b3ed277b"
URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v${VERSION}/${ARCHIVE}.tar.bz2"
LIBS=(libsherpa-onnx-c-api.dylib libonnxruntime.dylib)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${ROOT}/.build/sherpa-onnx"
CACHED="${DEST}/${ARCHIVE}.tar.bz2"

sha() { shasum -a 256 "$1" | awk '{print $1}'; }

if [[ "$(sha "${ROOT}/Sources/CSherpaOnnx/include/c-api.h")" != "${HEADER_SHA256}" ]]; then
  echo "ERROR: Sources/CSherpaOnnx/include/c-api.h is not the sherpa-onnx ${VERSION} header" >&2
  exit 1
fi

mkdir -p "${DEST}"
if [[ ! -f "${CACHED}" || "$(sha "${CACHED}")" != "${ARCHIVE_SHA256}" ]]; then
  echo "==> Downloading sherpa-onnx ${VERSION} (macos-arm64)..."
  curl -fsSL --retry 3 -o "${CACHED}.tmp" "${URL}"
  actual="$(sha "${CACHED}.tmp")"
  if [[ "${actual}" != "${ARCHIVE_SHA256}" ]]; then
    rm -f "${CACHED}.tmp"
    echo "ERROR: SHA-256 mismatch for ${URL}" >&2
    echo "  expected: ${ARCHIVE_SHA256}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
  mv "${CACHED}.tmp" "${CACHED}"
fi

# Always unpacked from the verified archive, so edited libraries never ship.
rm -rf "${DEST}/lib"
mkdir -p "${DEST}/lib"
for lib in "${LIBS[@]}"; do
  tar -xjf "${CACHED}" -C "${DEST}/lib" --strip-components 2 "${ARCHIVE}/lib/${lib}"
done
echo "==> sherpa-onnx ${VERSION} ready in .build/sherpa-onnx/lib"
