# U — engine audit

## Current pin

`scripts/libbox-common.sh` pins sing-box `v1.14.9` at `45705f2fd5aaece9b64ee55802b5ec04e658c6a0`. `scripts/patches/sing-box.patch` is a new diff against that commit: it publishes the WireGuard device before `IpcSet` and does not touch `box.go`. `git apply --check` of that file on a clean checkout of the commit succeeded. `scripts/patches/wireguard-go.patch` has no diff. `Device.Close` in `github.com/sagernet/wireguard-go v0.0.8-0.20261125120826-afd160a056dc` already locks `state` before `ipcMutex`. `patch_wireguard_go` skips `git apply` when the file has no `diff --git` line.

`LIBBOX_TAGS` stay `with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api`. Upstream `release/DEFAULT_BUILD_TAGS` and `release/DEFAULT_BUILD_TAGS_OTHERS` at this commit include `with_tailscale`, so `scripts/singbox-runtime.cmake` no longer downloads those archives. `scripts/build-singbox-cli.sh` compiles the CLI from the patched tree.

A host build of `./cmd/sing-box` from the patched tree with those tags completed:

```
sing-box version unknown
Environment: go1.27.5 darwin/arm64
Tags: with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api
Revision: 45705f2fd5aaece9b64ee55802b5ec04e658c6a0
CGO: disabled
```

`go version -m` on that binary printed no `tailscale`, `headscale`, or `netbird` module. The binary contains the stub text `Tailscale is not included in this build`, from `include/tailscale_stub.go` (`//go:build !with_tailscale`). The version string was `unknown` because that one-off command did not set `-X github.com/sagernet/sing-box/constant.Version`. The script sets it to `1.14.9`.

Not run: `build-libbox.sh`, `build-libbox-ios.sh`, `build-libbox-macos.sh`, gomobile, Android NDK, and `sing-box check` of a generated client config. No phone or desktop tunnel was started. The unresolved-symbol check in `build-libbox.sh` remains and has not been executed against a v1.14.9 archive.

## First upgrade attempt — old patches did not apply

The first retarget stopped because the v1.11.15 patch files do not apply on v1.14.9. Those files were replaced rather than left as the pin. The notes below are that failed apply, not the current tree.

`scripts/libbox-common.sh` at that time set `SING_BOX_VERSION` to `v1.11.15` and `SING_BOX_COMMIT` to `bc35aca01704497c179da1a03e45ad8e32f1a51b`. `scripts/singbox-runtime.cmake` pinned desktop CLI `1.11.15` and its SHA256 list. Release `LIBBOX_TAGS` were already `with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api`, with no `with_tailscale`.

The build applies patches with `git apply` (`prepare_singbox_source` and `patch_wireguard_go` in `scripts/libbox-common.sh`). The same command was run against a checkout of tag `v1.14.9` at `45705f2fd5aaece9b64ee55802b5ec04e658c6a0`, and against wireguard-go `afd160a056dc45a17d04fad4c4647fa7144f00c5`. That commit is the one in this sing-box `go.mod` / `go.sum` line: `github.com/sagernet/wireguard-go v0.0.8-0.20261125120826-afd160a056dc`.

### `scripts/patches/sing-box.patch`

`git apply --check`, `git apply --check -C1`, and `git apply --check --3way` all exit 1. `--3way` first reports `repository lacks the necessary blob to perform 3-way merge` (the patch index lines `b9f04c8` and `3801640` are not in that clone), then falls back to the same direct apply:

```
error: patch failed: box.go:6
error: box.go: patch does not apply
error: patch failed: transport/wireguard/endpoint.go:9
error: transport/wireguard/endpoint.go: patch does not apply
```

The first `box.go` hunk searches for imports `"os"` and `"runtime/debug"`. v1.14.9 `box.go` imports neither. `Box` has no `done chan struct{}` and no `services []adapter.LifecycleService`. `preStart` calls `s.startComponents` and `s.startInternalServices`, not `adapter.Start(adapter.StartStateInitialize, s.network, s.connection, s.router, s.outbound, s.inbound, s.endpoint)`. `Close` is `return s.scope.Close()` and does not `select` on `s.done`.

The first `transport/wireguard/endpoint.go` hunk searches for a file that does not yet import `"sync"`. v1.14.9 already imports it. `Start` is `Start(postStart bool)`, not `Start(resolve bool)`. The struct field is `stateAccess sync.Mutex`, not the patch's `access` and `closed`. `NewDevice` is called with `e.returnDevice`. The IPC config is a `strings.Builder`, and `e.device = wgDevice` is still after `IpcSet`. `Close` locks `stateAccess`, then calls `Down` and `Close`. That is not the nil-check body the hunk deletes.

`patch --dry-run --batch -p1` reports 4 of 5 hunks failed on `box.go` and 5 of 6 hunks failed on `transport/wireguard/endpoint.go`. Dropping context does not save it. `git apply --check -C0` still exits 1:

```
error: patch failed: box.go:353
error: box.go: patch does not apply
error: patch failed: transport/wireguard/endpoint.go:209
error: transport/wireguard/endpoint.go: patch does not apply
```

### `scripts/patches/wireguard-go.patch`

`git apply --check` and `git apply --check -C1` exit 1. The only hunk looks for the old lock order at `device/device.go:376`:

```
error: while searching for:
}

func (device *Device) Close() {
	device.ipcMutex.Lock()
	defer device.ipcMutex.Unlock()
	device.state.Lock()
	defer device.state.Unlock()
	if device.isClosed() {
		return
	}

error: patch failed: device/device.go:376
error: device/device.go: patch does not apply
```

At `afd160a056dc45a17d04fad4c4647fa7144f00c5`, `Device.Close` is at line 625 and already takes `state` before `ipcMutex`:

```
func (device *Device) Close() {
	device.state.Lock()
	defer device.state.Unlock()
	device.ipcMutex.Lock()
	defer device.ipcMutex.Unlock()
```

`patch --dry-run -p1` (without `--batch`) reports `Reversed (or previously applied) patch detected`. That is not a forward apply. `patch --batch` would assume `-R` and swap the locks back. The build's `git apply` would fail.

## Pinned client engine

| Pin | Where | Value |
|---|---|---|
| Version | `scripts/libbox-common.sh` `SING_BOX_VERSION` | `v1.14.9` |
| Commit | same file, `SING_BOX_COMMIT` | `45705f2fd5aaece9b64ee55802b5ec04e658c6a0` |
| gomobile / gobind | same file | `v0.0.0-20260611195102-4dd8f1dbf5d2` |
| libbox tags | `LIBBOX_TAGS` default | `with_gvisor,with_quic,with_utls,with_wireguard,with_clash_api` |
| NDK | `NDK_VERSION` | `28.2.13676358` |
| Apple minimums | same file | macOS 11.0, iOS 15.0 |
| Desktop CLI | `scripts/build-singbox-cli.sh` via `scripts/singbox-runtime.cmake` | patched source, same tags, no upstream archive |
| Flutter | `.github/workflows/ci.yml` | `3.47.7` |

`prepare_singbox_source` clones SagerNet/sing-box, checks out `SING_BOX_COMMIT`, applies `sing-box.patch`, and skips the wireguard-go patch when it has no diff. `fetch-singbox-cli.sh` calls the same source build. Android, iOS, and macOS libbox are still produced by the gomobile scripts from that source. Those scripts were not run for this pin. Windows and Linux no longer ship the upstream CLI.

The client pin is now the v1.14.9 commit above. This repo still has no node-engine version file, so the node binary's engine was not re-checked in this change. The module cache also has `sing-box@v1.14.0`.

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

Patch re-apply was done and failed (see above). The rest of this list was not done.

- Re-apply was tried and failed. See "Upgrade attempt (v1.14.9) — blocked". 1.14.9 `Endpoint.Start` is `Start(postStart bool)`, not the patched `Start(resolve bool)`. Its wireguard-go require `v0.0.8-0.20261125120826-afd160a056dc` (`afd160a056dc45a17d04fad4c4647fa7144f00c5`) already locks `state` before `ipcMutex` in `Device.Close`, so `wireguard-go.patch` does not apply forward. Neither patch was dropped or rewritten. A port of the sing-box Close-during-start change onto `s.scope` was not done.
- Rebuild libbox with Go 1.26 (not 1.27) and confirm the stamp, tags, and unresolved-symbol check. Do not adopt upstream `DEFAULT_BUILD_TAGS` without a separate decision: they include `with_tailscale`.
- Re-check generated configs with the new CLI. v1.11.15 rejects unknown DNS fields (`_dnsConfig` comment).
- Re-run `s0-isolation-test-plan.md` on the new engine. Do not carry 1.11.15 behavior forward as fact.
- Confirm App Store iOS/tvOS behavior if `loopback_address` is ever set, and confirm current configs that omit it still start.
- Re-test Close during a stealth dial that blocks in `IpcSet`, on Android, iOS, and macOS. The CLI used on Windows and Linux is unpatched today; say so if those platforms stay on an upstream binary.
- Peer changes while running: see `s4-peer-manager-feasibility.md`.
