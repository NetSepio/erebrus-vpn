#!/usr/bin/env bash
# Shared sing-box / libbox build settings for all Erebrus platforms.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Pin sing-box SOURCE by commit (reproducible input).
# v1.14.9 is the reviewed stable. Do not point a release build at a newer
# prerelease or at an upstream binary: those release tags include with_tailscale.
export SING_BOX_VERSION="${SING_BOX_VERSION:-v1.14.9}"
export SING_BOX_COMMIT="${SING_BOX_COMMIT:-45705f2fd5aaece9b64ee55802b5ec04e658c6a0}"

# Pin gomobile toolchain (avoid @latest drift between machines).
export GOMOBILE_VERSION="${GOMOBILE_VERSION:-v0.0.0-20260611195102-4dd8f1dbf5d2}"

# REALITY + QUIC (Hysteria2) + uTLS + gvisor tun + wireguard endpoint.
export LIBBOX_TAGS="${LIBBOX_TAGS:-with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api}"

# Erebrus Quantum bridge (SealPSK and the Drop file functions). It needs
# Go 1.25+ (filippo.io/age v1.3.2). sing-box v1.14.9 declares go 1.26.0.
# The Apple erebruspq build still requires Go 1.25 or 1.26 because a newer
# toolchain stamps a higher macOS minimum. See build-erebruspq-apple.sh.
export EREBRUSPQ_PKG="github.com/NetSepio/erebrus-vpn/native/erebruspq"
export EREBRUSPQ_DIR="${ROOT_DIR}/native/erebruspq"

# Fixes applied on top of the pinned sources. A patch that no longer applies
# fails the build, so moving a pin means checking whether it is still needed.
export SING_BOX_PATCH="${ROOT_DIR}/scripts/patches/sing-box.patch"
export WIREGUARD_GO_PATCH="${ROOT_DIR}/scripts/patches/wireguard-go.patch"

# Build settings that change the output. They are set here, not in each build
# script, so the scripts that write a stamp and the release scripts that check
# one compute it from the same values.
export NDK_VERSION="${NDK_VERSION:-28.2.13676358}"   # match Flutter's default ndkVersion
export EREBRUS_MACOS_DEPLOYMENT_TARGET="${EREBRUS_MACOS_DEPLOYMENT_TARGET:-11.0}"
export EREBRUS_IOS_DEPLOYMENT_TARGET="${EREBRUS_IOS_DEPLOYMENT_TARGET:-15.0}"

ensure_gomobile() {
  command -v gomobile >/dev/null 2>&1 || {
    echo "installing gomobile ${GOMOBILE_VERSION}…"
    go install "golang.org/x/mobile/cmd/gomobile@${GOMOBILE_VERSION}"
    go install "golang.org/x/mobile/cmd/gobind@${GOMOBILE_VERSION}"
  }
  export PATH="${PATH}:$(go env GOPATH)/bin"
}

prepare_singbox_source() {
  local work="$1"
  git clone https://github.com/SagerNet/sing-box "${work}/sing-box"
  cd "${work}/sing-box"
  git checkout --quiet "${SING_BOX_COMMIT}"
  local actual
  actual="$(git rev-parse HEAD)"
  if [[ "${actual}" != "${SING_BOX_COMMIT}" ]]; then
    echo "✗ sing-box commit mismatch: expected ${SING_BOX_COMMIT} got ${actual}"
    exit 1
  fi
  git apply "${SING_BOX_PATCH}"
  patch_wireguard_go "${work}"
  go get "golang.org/x/mobile/cmd/gomobile@${GOMOBILE_VERSION}" \
         "golang.org/x/mobile/cmd/gobind@${GOMOBILE_VERSION}"
  # No `gomobile init`: it only builds OpenAL (unused here) and runs
  # `go install gobind@latest`, which replaces the pinned gobind above.
}

# Build against a patched copy of the wireguard-go version sing-box pins. The
# module cache is read-only and shared, so it is not changed. A note with no
# diff means the pinned module already has the required lock order.
patch_wireguard_go() {
  if ! grep -q '^diff --git ' "${WIREGUARD_GO_PATCH}"; then
    echo "▸ wireguard-go patch has no diff; using the module sing-box pins"
    return 0
  fi
  local dir="$1/wireguard-go" mod="github.com/sagernet/wireguard-go"
  go mod download "${mod}"
  cp -R "$(go list -m -f '{{.Dir}}' "${mod}")" "${dir}"
  chmod -R u+w "${dir}"
  (cd "${dir}" && git apply "${WIREGUARD_GO_PATCH}")
  go mod edit -replace="${mod}=${dir}"
}

# Add the Erebrus Quantum bridge to the sing-box module in the current
# directory, so one gomobile bind yields one Go runtime holding both packages.
# Android needs this: the VPN service and the Flutter activity share a process,
# and two gomobile libraries cannot be loaded side by side.
add_erebruspq_module() {
  go mod edit \
    -require="${EREBRUSPQ_PKG}@v0.0.0" \
    -replace="${EREBRUSPQ_PKG}=${EREBRUSPQ_DIR}"
  go get "filippo.io/age@$(cd "${EREBRUSPQ_DIR}" && go list -m -f '{{.Version}}' filippo.io/age)"
  # Resolve the merged module graph now, so a conflict fails here with a
  # clear message rather than inside gomobile.
  go list -mod=mod -tags "${LIBBOX_TAGS}" -deps ./experimental/libbox "${EREBRUSPQ_PKG}" >/dev/null
}

# Native library stamps. Each build writes `<output>.stamp`, a hash of what the
# output was built from: the pins and patches above, the Go version, the settings that
# kind of output is built with, its build scripts and, where it binds the
# bridge, the Go sources of native/erebruspq. The release scripts rebuild an
# output whose stamp is missing or different, so a library built from older
# sources or other settings is never shipped.
native_sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi
}

# native_inputs_hash <settings> <file or directory>...
# A directory contributes only its Go build inputs, so editor files, test
# files and test data do not change the stamp.
native_inputs_hash() {
  local settings="$1" f go_version
  shift
  go_version="$(cd "${ROOT_DIR}" && go env GOVERSION 2>/dev/null || echo unknown)"
  {
    echo "sing-box=${SING_BOX_COMMIT} tags=${LIBBOX_TAGS} gomobile=${GOMOBILE_VERSION}"
    echo "go=${go_version} ${settings}"
    for f in "$@"; do
      if [[ -d "${f}" ]]; then
        find "${f}" -type f \( -name '*.go' -o -name go.mod -o -name go.sum \) \
          ! -name '*_test.go' ! -path '*/testdata/*'
      else
        echo "${f}"
      fi
    done | LC_ALL=C sort | while IFS= read -r f; do
      echo "${f#"${ROOT_DIR}/"} $(native_sha256 < "${f}" | awk '{print $1}')"
    done
  } | native_sha256 | awk '{print $1}'
}

# native_stamp <android|ios-libbox|macos-libbox|erebruspq>
native_stamp() {
  local common="${ROOT_DIR}/scripts/libbox-common.sh"
  local patches=("${SING_BOX_PATCH}" "${WIREGUARD_GO_PATCH}")
  case "$1" in
    android) native_inputs_hash "ndk=${NDK_VERSION}" \
      "${common}" "${patches[@]}" "${ROOT_DIR}/scripts/build-libbox.sh" "${EREBRUSPQ_DIR}" ;;
    ios-libbox) native_inputs_hash "" \
      "${common}" "${patches[@]}" "${ROOT_DIR}/scripts/build-libbox-ios.sh" ;;
    macos-libbox) native_inputs_hash "macos=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
      "${common}" "${patches[@]}" "${ROOT_DIR}/scripts/build-libbox-macos.sh" ;;
    erebruspq) native_inputs_hash "ios=${EREBRUS_IOS_DEPLOYMENT_TARGET} macos=${EREBRUS_MACOS_DEPLOYMENT_TARGET}" \
      "${common}" "${ROOT_DIR}/scripts/build-erebruspq-apple.sh" "${EREBRUSPQ_DIR}" ;;
    *) echo "native_stamp: unknown output $1" >&2; return 2 ;;
  esac
}

# native_fresh <output> <kind>: the output exists and was built from the
# current sources.
native_fresh() {
  [[ -e "$1" && -f "$1.stamp" ]] || return 1
  [[ "$(cat "$1.stamp")" == "$(native_stamp "$2")" ]]
}
