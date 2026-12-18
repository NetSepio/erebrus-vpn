#!/usr/bin/env bash
# Build one desktop sing-box CLI from the pinned source and the local patch.
#
# Upstream release archives are not used. v1.14.9's release workflow builds
# with release/DEFAULT_BUILD_TAGS, which includes with_tailscale. This script
# uses LIBBOX_TAGS and refuses a binary whose build info lists tailscale,
# headscale, or netbird.
#
# Usage: ./scripts/build-singbox-cli.sh darwin-arm64
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=libbox-common.sh
source "${SCRIPT_DIR}/libbox-common.sh"

platform="${1:?usage: build-singbox-cli.sh <darwin-arm64|darwin-amd64|linux-amd64|linux-arm64|windows-amd64>}"
case "${platform}" in
  darwin-arm64) GOOS=darwin; GOARCH=arm64; binary_name=sing-box ;;
  darwin-amd64) GOOS=darwin; GOARCH=amd64; binary_name=sing-box ;;
  linux-amd64) GOOS=linux; GOARCH=amd64; binary_name=sing-box ;;
  linux-arm64) GOOS=linux; GOARCH=arm64; binary_name=sing-box ;;
  windows-amd64) GOOS=windows; GOARCH=amd64; binary_name=sing-box.exe ;;
  *) echo "unsupported sing-box platform ${platform}" >&2; exit 1 ;;
esac

case ",${LIBBOX_TAGS}," in
  *",with_tailscale,"*)
    echo "LIBBOX_TAGS must not include with_tailscale" >&2
    exit 1
    ;;
esac

dest_dir="${ROOT_DIR}/bin/sing-box/${platform}"
dest="${dest_dir}/${binary_name}"
mkdir -p "${dest_dir}"
patch_hash="$(native_sha256 < "${SING_BOX_PATCH}" | awk '{print $1}')"
wg_hash="$(native_sha256 < "${WIREGUARD_GO_PATCH}" | awk '{print $1}')"
go_version="$(go env GOVERSION 2>/dev/null || echo unknown)"
stamp="commit=${SING_BOX_COMMIT} tags=${LIBBOX_TAGS} patch=${patch_hash} wgpatch=${wg_hash} go=${go_version} platform=${platform}"
if [[ -f "${dest}" && -f "${dest}.source-stamp" && "$(cat "${dest}.source-stamp")" == "${stamp}" ]]; then
  echo "▸ sing-box ${platform} is current (${SING_BOX_COMMIT})"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
prepare_singbox_source "${work}"
(
  cd "${work}/sing-box"
  CGO_ENABLED=0 GOOS="${GOOS}" GOARCH="${GOARCH}" \
    go build -trimpath \
      -tags "${LIBBOX_TAGS}" \
      -ldflags "-s -w -X github.com/sagernet/sing-box/constant.Version=${SING_BOX_VERSION#v}" \
      -o "${dest}" ./cmd/sing-box
)

if go version -m "${dest}" | grep -E -q 'tailscale|headscale|netbird'; then
  rm -f "${dest}"
  echo "refusing ${dest}: build info lists a competitor networking module" >&2
  exit 1
fi
printf '%s\n' "${stamp}" > "${dest}.source-stamp"
echo "✓ wrote ${dest} from ${SING_BOX_COMMIT} tags=${LIBBOX_TAGS}"
