#!/usr/bin/env bash
#
# Build erebrus-seal, the post-quantum seal helper the Windows and Linux apps
# bundle beside sing-box (native/erebruspq/cmd/erebrus-seal). It is pure Go
# (CGO_ENABLED=0), so any host with Go 1.25+ cross-builds both targets.
#
# Usage: ./scripts/build-erebrus-seal.sh [linux|windows|all]   (default: all)
# Output: bin/erebrus-seal/<linux-amd64|windows-amd64>/erebrus-seal[.exe]
#
# The Windows and Linux CMake builds run the same build when Go is on PATH,
# and fall back to these outputs when it is not (the Docker Linux build).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ROOT_DIR}/native/erebruspq"

command -v go >/dev/null 2>&1 || {
  echo "✗ Go 1.25 or newer is required to build erebrus-seal." >&2
  exit 1
}

build_one() {
  local goos="$1" name="erebrus-seal" ldflags="-s -w"
  if [[ "${goos}" == "windows" ]]; then
    name="erebrus-seal.exe"
    # A GUI-subsystem binary: no console window flashes when the app runs it.
    ldflags="${ldflags} -H=windowsgui"
  fi
  local out="${ROOT_DIR}/bin/erebrus-seal/${goos}-amd64/${name}"
  mkdir -p "$(dirname "${out}")"
  (cd "${SRC}" && CGO_ENABLED=0 GOOS="${goos}" GOARCH=amd64 \
    go build -trimpath -ldflags="${ldflags}" -o "${out}" ./cmd/erebrus-seal)
  echo "✓ wrote ${out#"${ROOT_DIR}/"}"
}

case "${1:-all}" in
  linux) build_one linux ;;
  windows) build_one windows ;;
  all) build_one linux; build_one windows ;;
  *) echo "usage: $0 [linux|windows|all]" >&2; exit 1 ;;
esac
