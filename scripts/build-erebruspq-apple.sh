#!/usr/bin/env bash
#
# Build the Erebrus Quantum bridge (native/erebruspq) for the Apple Runner apps:
#   ios/Frameworks/Erebruspq.xcframework    (device + simulator)
#   macos/Frameworks/Erebruspq.xcframework  (arm64 + amd64)
#
# On iOS and macOS, libbox lives only in the ErebrusTunnel extension, a separate
# process. Runner generates the WireGuard key and registers the peer, so it
# seals the PSK itself and needs its own small Go library. Link it into Runner
# once with scripts/setup-runner-erebruspq.rb.
#
# Prereqs: Go 1.25–1.26, Xcode, gomobile. Usage:
#   ./scripts/build-erebruspq-apple.sh [ios|macos|all]
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=libbox-common.sh
source "${SCRIPT_DIR}/libbox-common.sh"

PLATFORMS="${1:-all}"
EREBRUS_MACOS_DEPLOYMENT_TARGET="${EREBRUS_MACOS_DEPLOYMENT_TARGET:-11.0}"
EREBRUS_IOS_DEPLOYMENT_TARGET="${EREBRUS_IOS_DEPLOYMENT_TARGET:-15.0}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

ensure_gomobile

# age v1.3.2 needs Go 1.25+. Go 1.27 stamps the library for macOS 13, above
# Runner's 12.0 target, so the app would not load on macOS 12.
case "$(go env GOVERSION)" in
  go1.25*|go1.26*) ;;
  *)
    echo "✗ erebruspq needs Go 1.25 or 1.26 (found $(go env GOVERSION))."
    echo "  Try: GOTOOLCHAIN=go1.26.11 $0 ${PLATFORMS}"
    exit 1
    ;;
esac

STAMP="$(native_stamp erebruspq)"

# Bind from a copy so the repo's go.mod stays free of gomobile.
cp -R "${EREBRUSPQ_DIR}" "${WORK}/erebruspq"
cd "${WORK}/erebruspq"
go get "golang.org/x/mobile/cmd/gomobile@${GOMOBILE_VERSION}" \
       "golang.org/x/mobile/cmd/gobind@${GOMOBILE_VERSION}"

build_ios() {
  local out="${ROOT_DIR}/ios/Frameworks/Erebruspq.xcframework"
  echo "▸ erebruspq → ${out}"
  mkdir -p "$(dirname "${out}")"
  rm -rf "${out}" "${out}.stamp"
  gomobile bind -v \
    -target=ios,iossimulator \
    -iosversion="${EREBRUS_IOS_DEPLOYMENT_TARGET}" \
    -trimpath -ldflags="-s -w" \
    -o "${out}" .
  echo "${STAMP}" > "${out}.stamp"
  echo "✓ wrote ${out}"
}

build_macos() {
  local out="${ROOT_DIR}/macos/Frameworks/Erebruspq.xcframework"
  echo "▸ erebruspq → ${out}"
  mkdir -p "$(dirname "${out}")"
  rm -rf "${out}" "${out}.stamp"
  MACOSX_DEPLOYMENT_TARGET="${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
  CGO_CFLAGS="-mmacosx-version-min=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
  CGO_LDFLAGS="-mmacosx-version-min=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
  gomobile bind -v \
    -target=macos/arm64,macos/amd64 \
    -macosversion="${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
    -trimpath -ldflags="-s -w" \
    -o "${out}" .
  echo "${STAMP}" > "${out}.stamp"
  echo "✓ wrote ${out}"
}

case "${PLATFORMS}" in
  ios) build_ios ;;
  macos) build_macos ;;
  all) build_ios; build_macos ;;
  *) echo "usage: $0 [ios|macos|all]"; exit 2 ;;
esac
