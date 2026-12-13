#!/usr/bin/env bash
set -euo pipefail

# Fetches the pinned Cactus native engine (macos-arm64) into the CCactus SPM
# target: static library + C header under Sources/CCactus/, plus the
# Apache-2.0 license text under ThirdPartyLicenses/. The .cact format is tied
# to the engine version, so ENGINE_VERSION and the Whistle weights revision
# (see WhistleConfig.pinnedModelSHA256 in WhistleEngine.swift) must move together.
# Checksums are pinned from the upstream release manifest
# (releases/<version>/manifest.json on Cactus-Compute/cactus).
#
# The downloaded artifacts are committed to the repo so `swift build` works
# from a clean checkout (and in CI) without running this script. Re-run it
# only to update the pin.

ENGINE_VERSION="4.2.2"
BASE_URL="https://huggingface.co/Cactus-Compute/cactus/resolve/main/releases/${ENGINE_VERSION}/macos-arm64"
LIB_SHA256="752bbc33ebe4ddf0028d0aaec20f006800c79f90e96248aa888017823f4870d5"
HEADER_SHA256="79d1afac0ae2945590b55253de71a69c4e8ac79bd4e7d5d53bafd4ece36bab1b"
LICENSE_SHA256="cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"
LICENSE_URL="https://huggingface.co/Cactus-Compute/cactus/resolve/main/releases/${ENGINE_VERSION}/LICENSE"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB_DIR="${ROOT}/Sources/CCactus/lib"
INCLUDE_DIR="${ROOT}/Sources/CCactus/include"
LICENSE_DIR="${ROOT}/ThirdPartyLicenses"
LICENSE_FILE="${LICENSE_DIR}/CactusCompute-LICENSE.txt"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}" "${LIB_DIR}" "${INCLUDE_DIR}" "${LICENSE_DIR}"

verify_sha() {
  local file="$1" expected="$2"
  local actual
  actual="$(shasum -a 256 "${file}" | awk '{print $1}')"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "ERROR: SHA-256 mismatch for ${file}" >&2
    echo "  expected: ${expected}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
}

echo "==> Downloading Cactus engine ${ENGINE_VERSION} (macos-arm64)..."
curl -fsSL -o "${TMP}/libcactus.a" "${BASE_URL}/libcactus.a"
curl -fsSL -o "${TMP}/cactus.h" "${BASE_URL}/cactus.h"
curl -fsSL -o "${TMP}/LICENSE" "${LICENSE_URL}"
verify_sha "${TMP}/libcactus.a" "${LIB_SHA256}"
verify_sha "${TMP}/cactus.h" "${HEADER_SHA256}"
verify_sha "${TMP}/LICENSE" "${LICENSE_SHA256}"

install -m 644 "${TMP}/libcactus.a" "${LIB_DIR}/libcactus.a"
install -m 644 "${TMP}/cactus.h" "${INCLUDE_DIR}/cactus.h"
install -m 644 "${TMP}/LICENSE" "${LICENSE_FILE}"
echo "==> Installed Cactus engine ${ENGINE_VERSION}"
echo "    lib:     Sources/CCactus/lib/libcactus.a"
echo "    header:  Sources/CCactus/include/cactus.h"
echo "    license: ThirdPartyLicenses/CactusCompute-LICENSE.txt"
