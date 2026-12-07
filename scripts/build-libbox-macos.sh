#!/usr/bin/env bash
#
# Build sing-box libbox for macOS (Apple Silicon + Intel) into
# macos/Frameworks/Libbox.xcframework.
#
# Prereqs: Go 1.23–1.26 (1.27 cannot link sing-box v1.11.15), Xcode CLT, gomobile.
# Usage: ./scripts/build-libbox-macos.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=libbox-common.sh
source "${SCRIPT_DIR}/libbox-common.sh"

OUT_DIR="${ROOT_DIR}/macos/Frameworks"
WORK="$(mktemp -d)"
EREBRUS_MACOS_DEPLOYMENT_TARGET="${EREBRUS_MACOS_DEPLOYMENT_TARGET:-11.0}"
echo "▸ sing-box ${SING_BOX_VERSION} (${SING_BOX_COMMIT}) → ${OUT_DIR}/Libbox.xcframework"
echo "▸ gomobile ${GOMOBILE_VERSION} · targets macos/arm64 + macos/amd64"
echo "▸ minimum macOS ${EREBRUS_MACOS_DEPLOYMENT_TARGET}"

STAMP="$(native_stamp macos-libbox)"
rm -f "${OUT_DIR}/Libbox.xcframework.stamp"

ensure_gomobile
prepare_singbox_source "${WORK}"

mkdir -p "${OUT_DIR}"
MACOSX_DEPLOYMENT_TARGET="${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
CGO_CFLAGS="-mmacosx-version-min=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
CGO_LDFLAGS="-mmacosx-version-min=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
gomobile bind -v \
  -target=macos,macos/arm64,macos/amd64 \
  -macosversion="${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
  -tags="${LIBBOX_TAGS}" \
  -trimpath -ldflags="-s -w" \
  -o "${OUT_DIR}/Libbox.xcframework" \
  ./experimental/libbox

echo "${STAMP}" > "${OUT_DIR}/Libbox.xcframework.stamp"
echo "✓ wrote ${OUT_DIR}/Libbox.xcframework (from sing-box ${SING_BOX_COMMIT})"
rm -rf "${WORK}"
