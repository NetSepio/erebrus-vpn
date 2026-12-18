# S4 — WireGuard peer manager feasibility

No implementation. Dynamic add and remove of peers while an endpoint is running is the question. Replacing the whole sing-box config through `SingboxEngine.start` tears the tunnel down and starts another one. That is not an in-place update.

## Client application

Verified from this tree. `SingboxConfigBuilder` writes the peer list into the JSON once (`_buildDirectWireGuard` or the stealth profile's `peers` array). `VpnController` passes that JSON to `start`. There is no Dart, Kotlin, or Swift call that adds or removes a WireGuard peer on a live endpoint. A transport change builds a new config and starts it.

## sing-box v1.14.9 source, not this pin

`transport/wireguard/endpoint.go` at `45705f2fd5aaece9b64ee55802b5ec04e658c6a0` still assigns peers inside `Start` and calls `IpcSet` once. Nothing in that function updates peers later. `WireGuardPeerManager` does not call that path and does not restart the system VPN.

When mesh is off, add, remove, and update leave the peer list empty. When it is on, a customer Ed25519 admission key is pinned for the process, a grant must verify against that key, and only an inner runtime is asked to apply a new config. `relayView` strips `private_key` before a description can be handed to a relay. Direct selection falls back to that relay. An invalid grant selects neither path. This is not a running mesh: no datagram was sent to a node, and no NAT lab was run.

## Earlier note, sing-box v1.11.15

**Not verified** for the complete file. `transport/wireguard/endpoint.go` at commit `bc35aca01704497c179da1a03e45ad8e32f1a51b` is not in the checkout or the module cache. The module cache has `sing-box@v1.14.0` and `sing-box@v1.14.9` only. Nothing was downloaded.

What the local patch shows, and only that: `scripts/patches/sing-box.patch` edits `Endpoint.Start` so the device is published before `IpcSet`. The same function still appends `peer.GenerateIpcLines()` for `e.peers` and calls `IpcSet` once. The patch does not add a method that changes peers later. That is not a reading of the unpatched file.

`scripts/patches/wireguard-go.patch` names `sagernet/wireguard-go v0.0.1-beta.7`. That module is in the cache. `Device.IpcSet` / `IpcSetOperation` accepts `replace_peers=true` and a per-peer `remove=true` (`device/uapi.go`). `Device.RemovePeer` and `RemoveAllPeers` exist. The sing-box patch never calls them after the one `IpcSet` in `Start`. The library can change peers if a caller issues another `IpcSet`. This client does not.

## sing-box 1.14.9

**Verified** from the already-extracted module `github.com/sagernet/sing-box@v1.14.9` (not a pin in this repo, and not evidence of what a node runs).

`transport/wireguard/endpoint.go` `Start` builds IPC lines from `e.peers` and calls `wgDevice.IpcSet` once. A search of that module's Go sources found no other `IpcSet`, `RemovePeer`, or `RemoveAllPeers`. Methods on the endpoint besides `Start` are `DialContext`, `ListenPacket`, `Close`, `Lookup`, `BindUpdate`, pause `Down`/`Up`, and the port helpers (`PortAddresses`, `WritePackets`, `AttachReturn`, `DetachReturn`). None of those edit the peer list. Domain peers install `SetEndpointResolverFunc`, which resolves an existing peer's address. It does not add or remove a peer.

`go.mod` requires `github.com/sagernet/wireguard-go v0.0.8-0.20261125120826-afd160a056dc`. That version is not extracted in the module cache, so its UAPI was not read. The sing-box callsite above does not use a second `IpcSet`.

## Conclusion

- In-place add/remove on the pinned v1.11.15 endpoint: **not verified** (source absent). The patch's `Start` path and the client call sites do not do it.
- In-place add/remove in sing-box 1.14.9 `transport/wireguard`: **verified** absent. Peers are set once in `Start`.
- The pinned wireguard-go v0.0.1-beta.7 UAPI can add, replace, or remove peers if something calls `IpcSet` again. Sing-box 1.14.9 does not. No peer manager was added.
