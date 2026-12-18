# U — engine audit

No version bump. No native rebuild. Section U is not approved. The host Go is `go1.27.5`, which `docs/BUILD.md` says cannot link sing-box v1.11.15. A full libbox rebuild was not run for that reason.

## Pinned client engine

| Pin | Where | Value |
|---|---|---|
| Version | `scripts/libbox-common.sh` `SING_BOX_VERSION` | `v1.11.15` |
| Commit | same file, `SING_BOX_COMMIT` | `bc35aca01704497c179da1a03e45ad8e32f1a51b` |
| gomobile / gobind | same file | `v0.0.0-20260611195102-4dd8f1dbf5d2` |
| libbox tags | `LIBBOX_TAGS` default | `with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api` |
| NDK | `NDK_VERSION` | `28.2.13676358` |
| Apple minimums | same file | macOS 11.0, iOS 15.0 |
| Desktop CLI | `scripts/singbox-runtime.cmake` | version string `1.11.15`, per-platform SHA256, download of the upstream release archive |
| Flutter | `.github/workflows/ci.yml` | `3.47.7` |

`prepare_singbox_source` clones SagerNet/sing-box, checks out `SING_BOX_COMMIT`, and applies the two patches. `fetch-singbox-cli.sh` does not apply them. Android, iOS, and macOS libbox are the patched source. Windows and Linux ship the upstream CLI. `SING_BOX_VERSION` on the CLI fetch refuses a different version; it does not rebuild from the commit.

The v1.11.15 source tree is not in the checkout and not under `~/go/pkg/mod/github.com/sagernet/sing-box@*`. The module cache has `sing-box@v1.14.0` and `sing-box@v1.14.9` only. Those are not the client pin and not a node lock. This repo has no node-engine version file. "Node engine 1.14.9" is not established here.

One already-downloaded binary was asked for its version string, not started as a tunnel:

`bin/sing-box/darwin-arm64/sing-box version` → `sing-box version 1.11.15`, revision `bc35aca01704497c179da1a03e45ad8e32f1a51b`, environment `go1.24.4 darwin/arm64`, tags `with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_reality_server,with_acme,with_clash_api,with_ech`. That is the upstream CLI, so the local patches are not in it. Linux and Windows binaries were not executed.

## Go toolchain

| Use | Pin |
|---|---|
| CI `verify`, `bridge`, `build-android`, `build-apple` | `actions/setup-go` `go-version: "1.26"`, `GOTOOLCHAIN: local` |
| Release workflow, same | `go-version: "1.26"`, `GOTOOLCHAIN: local` |
| `native/erebruspq/go.mod` | `go 1.25.0`, `filippo.io/age v1.3.2` |
| `scripts/build-erebruspq-apple.sh` | accepts only `go1.25*` or `go1.26*`; suggests `GOTOOLCHAIN=go1.26.11` |
| `docs/BUILD.md` | Go 1.25 or 1.26; Go 1.27 cannot link v1.11.15; local workaround `GOTOOLCHAIN=go1.26.11` |

The workflow files pin the Go 1.26 line, not the patch. `build-libbox.sh` does not reject the version up front; it fails the Android archive if `libgojni.so` has unresolved symbols. iOS and macOS libbox scripts document 1.23–1.26 in comments and do not have that case statement. Stamps in `native_stamp` include `go env GOVERSION`, so a different toolchain does not reuse a stamp.

Upstream sing-box 1.14.9 `go.mod` says `go 1.26.0`. That is a later tree, not the pin.

## Local patches

Both are applied by `scripts/libbox-common.sh`. A patch that does not apply fails the build. The module cache is not modified; wireguard-go is copied and `go mod edit -replace`'d.

### `scripts/patches/sing-box.patch`

Header: sing-box v1.11.15, let Close stop an instance that is still starting.

- `box.go`: `initialize` holds `s.access`, returns `os.ErrClosed` if `done` is already closed, and only runs `StartStateInitialize`. `preStart` then runs `StartStateStart`. `Close` closes `done` under the same mutex before it closes components. Without the split, a Close during startup skipped the rest of registration and those components still started.
- `transport/wireguard/endpoint.go`: `Start` stores `e.device` before `IpcSet`, because `IpcSet` can block on the detour dial. `Close` sets `closed` and closes the device it observed. A second lock after `IpcSet` returns `os.ErrClosed` if Close won. Peers are still written once, inside `Start`, via `peer.GenerateIpcLines()` and one `IpcSet`.

### `scripts/patches/wireguard-go.patch`

Header: `sagernet/wireguard-go v0.0.1-beta.7`. `Device.Close` takes `state` before `ipcMutex`, matching `Device.Up` and upstream wireguard-go. The header says the opposite order deadlocks when Close meets `Device.Up`, and libbox exits if close exceeds 10 seconds. The patch does not add a peer API. That module is present in the cache and its UAPI (`device/uapi.go`) already accepts `replace_peers` and per-peer `remove` on `IpcSet`. The sing-box patch does not call `IpcSet` again after start.

## Independence

Searched the git tree (including `pubspec.yaml`, `pubspec.lock`, `native/erebruspq/go.mod`, build scripts, and workflows) for `tailscale`, `headscale`, `netbird`, `tsnet`, `magicsock`, and `derp`. No matches.

Release libbox tags are the default above. Workflows do not set `LIBBOX_TAGS`. The variable is `${LIBBOX_TAGS:-...}`, so a shell can override a local build. CI does not. The inspected 1.11.15 CLI tag list does not include `with_tailscale`. Whether the v1.11.15 source contains that build tag was not verified: the tree is absent. Absence of the string in this repo is not a claim about the upstream tree.

`sing-box@v1.14.9` `release/DEFAULT_BUILD_TAGS` does include `with_tailscale`. `include/tailscale.go` is behind `//go:build with_tailscale` and registers a Tailscale endpoint, a DNS transport, a certificate provider, and a DERP service. An upgrade that copied those default tags would compile that in. Current release tags do not.

Licenses:

- Repo root `LICENSE` is the GPL-3 text.
- Cached sing-box 1.14.9 `LICENSE` is GPL-3, copyright 2022 nekohasekai. The 1.11.15 tree was not here to read.
- `wireguard-go@v0.0.1-beta.7` `device/uapi.go` carries SPDX MIT, WireGuard LLC.
- libbox artifacts are not committed. The extracted desktop CLI directory that was listed contains the binary and no license file beside it.

No SBOM file is in the repo. A native rebuild that would refresh one was not run.

## App Store and `tun.loopback_address`

The client repo does not mention `tun.loopback_address` or `UnderAppStore`. Current TUN inbounds set `address`, `auto_route`, `strict_route`, optional `route_exclude_address`, `stack: gvisor`, and `sniff`. They do not set `loopback_address`.

In the cached 1.14.9 tree, `protocol/tun/inbound.go` returns an error when `loopback_address` is non-empty and the platform interface reports `UnderAppStore()`. The changelog line for 1.14.9 is "iOS/tvOS: Reject `tun.loopback_address` in App Store builds". `experimental/libbox/config.go`'s stub returns false for `UnderAppStore`. The client sources do not implement the method. Whether a 1.14.9 Apple build would report true was not verified.

## What a later upgrade has to retest

Not done now.

- Re-apply or drop both patches against the new tree. 1.14.9 `Endpoint.Start` takes `postStart bool`, not the patched `Start(resolve bool)`. Its wireguard-go require is `v0.0.8-0.20261125120826-afd160a056dc`, which is not extracted in the module cache, so the lock order was not compared.
- Rebuild libbox with Go 1.26 (not 1.27) and confirm the stamp, tags, and unresolved-symbol check. Do not adopt upstream `DEFAULT_BUILD_TAGS` without a separate decision: they include `with_tailscale`.
- Re-check generated configs with the new CLI. v1.11.15 rejects unknown DNS fields (`_dnsConfig` comment).
- Re-run `s0-isolation-test-plan.md` on the new engine. Do not carry 1.11.15 behavior forward as fact.
- Confirm App Store iOS/tvOS behavior if `loopback_address` is ever set, and confirm current configs that omit it still start.
- Re-test Close during a stealth dial that blocks in `IpcSet`, on Android, iOS, and macOS. The CLI used on Windows and Linux is unpatched today; say so if those platforms stay on an upstream binary.
- Peer changes while running: see `s4-peer-manager-feasibility.md`.
