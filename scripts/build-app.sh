#!/usr/bin/env bash
set -euo pipefail

# Usage: build-app.sh [debug|release] [--install|--no-install]
# Installing to /Applications is the default so a plain local build is a
# one-command install; CI and build-dmg.sh pass --no-install because they
# only need the packaged bundle under .build/bin.
CONFIGURATION="release"
INSTALL=true
for arg in "$@"; do
    case "${arg}" in
        debug|release) CONFIGURATION="${arg}" ;;
        --install) INSTALL=true ;;
        --no-install) INSTALL=false ;;
        *)
            echo "Usage: $0 [debug|release] [--install|--no-install]" >&2
            exit 2
            ;;
    esac
done

APP_NAME="Kanso Dictate"
INSTALL_DIR="/Applications"
BUNDLE_DIR=".build/bin/${APP_NAME}.app"

# macOS TCC ties privacy grants (Accessibility, Input Monitoring, Microphone)
# to the app's code-signing identity. Ad-hoc signing yields a fresh cdhash on
# every build, so each rebuild+reinstall silently orphans existing grants while
# System Settings still shows the toggles ON. Set KANSO_CODESIGN_IDENTITY to a
# stable certificate name (self-signed code-signing cert or Developer ID) so
# grants survive rebuilds. Optionally point KANSO_CODESIGN_KEYCHAIN at the
# keychain holding it.
IDENTITY="${KANSO_CODESIGN_IDENTITY:-}"

./scripts/fetch-sherpa-onnx.sh
./scripts/fetch-tinyasr.sh

echo "==> Building ${APP_NAME} (${CONFIGURATION})..."
# Package only the app product: compiling every product would also build the
# KansoCoreTests executable, which packaging neither needs nor ships.
swift build -c "${CONFIGURATION}" --product KansoDictate

BIN_PATH="$(swift build -c "${CONFIGURATION}" --show-bin-path)/KansoDictate"

echo "==> Packaging into ${BUNDLE_DIR}..."
rm -rf "${BUNDLE_DIR}"
mkdir -p "${BUNDLE_DIR}/Contents/MacOS"
mkdir -p "${BUNDLE_DIR}/Contents/Resources"
mkdir -p "${BUNDLE_DIR}/Contents/Frameworks"

cp "${BIN_PATH}" "${BUNDLE_DIR}/Contents/MacOS/KansoDictate"
chmod +x "${BUNDLE_DIR}/Contents/MacOS/KansoDictate"
ln -sf "KansoDictate" "${BUNDLE_DIR}/Contents/MacOS/${APP_NAME}"
cp "Sources/KansoDictate/Resources/Info.plist" "${BUNDLE_DIR}/Contents/Info.plist"
cp "Sources/KansoDictate/Resources/AppIcon.icns" "${BUNDLE_DIR}/Contents/Resources/AppIcon.icns"
cp "ThirdPartyLicenses/CactusCompute-LICENSE.txt" "${BUNDLE_DIR}/Contents/Resources/CactusCompute-LICENSE.txt"
cp "ThirdPartyLicenses/CactusCompute-NOTICE.txt" "${BUNDLE_DIR}/Contents/Resources/CactusCompute-NOTICE.txt"
cp "ThirdPartyLicenses/ARBO-whistle-id-NOTICE.txt" "${BUNDLE_DIR}/Contents/Resources/"
cp ThirdPartyLicenses/PeelListen-*.txt "${BUNDLE_DIR}/Contents/Resources/"
cp ThirdPartyLicenses/TinyASR-*.txt "${BUNDLE_DIR}/Contents/Resources/"
cp .build/sherpa-onnx/lib/*.dylib .build/tinyasr/lib/*.dylib "${BUNDLE_DIR}/Contents/Frameworks/"

KEYCHAIN_ARGS=()
if [[ -n "${KANSO_CODESIGN_KEYCHAIN:-}" ]]; then
    KEYCHAIN_ARGS=(--keychain "${KANSO_CODESIGN_KEYCHAIN}")
fi

SIGNER="-"
if [[ -n "${IDENTITY}" ]]; then
    SIGNER="${IDENTITY}"
    echo "==> Codesigning with stable identity '${IDENTITY}' (TCC grants survive rebuilds)..."
else
    echo "==> WARNING: KANSO_CODESIGN_IDENTITY not set; falling back to ad-hoc signing." >&2
    echo "==>          macOS will silently revoke Accessibility / Input Monitoring /" >&2
    echo "==>          Microphone after every rebuild: the System Settings toggle stays" >&2
    echo "==>          ON but the app reports Not Granted. See README 'Stable Signing'." >&2
fi

# Nested code first: the app's signature covers the libraries' signatures.
codesign --force --sign "${SIGNER}" ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} \
    "${BUNDLE_DIR}"/Contents/Frameworks/*.dylib
codesign --force --sign "${SIGNER}" ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} \
    --entitlements "Sources/KansoDictate/Resources/KansoDictate.entitlements" \
    "${BUNDLE_DIR}"

if [[ "${INSTALL}" == true ]]; then
    echo "==> Installing ${APP_NAME}.app to ${INSTALL_DIR}..."
    rm -rf "${INSTALL_DIR}/${APP_NAME}.app"
    cp -R "${BUNDLE_DIR}" "${INSTALL_DIR}/${APP_NAME}.app"
    echo "==> Successfully installed ${INSTALL_DIR}/${APP_NAME}.app"
fi

echo "==> Successfully packaged ${BUNDLE_DIR}"
