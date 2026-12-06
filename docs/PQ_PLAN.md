# Erebrus Quantum: VPN client work order (`feat/pq-plan`)

Repo: `erebrus-vpn`. Save this file as `docs/PQ_PLAN.md`.
Companion work orders on the same branch name: `erebrus` (node), `erebrus-gateway`, the AI repo, the Drop client repo.

## Goal

The client generates a WireGuard preshared key, seals it to the chosen node with hybrid post-quantum encryption, and shows `pq_psk` only when the tunnel has completed a handshake with that key. One small native function does the cryptography. Everything else is existing registration and config code.

## Decisions (not open for redesign)

1. **Sealed PSK.** The client encrypts a random PSK to the node's age hybrid recipient (`filippo.io/age` v1.3+). It travels in the existing peer registration call through the gateway. No direct connection to the node API, no sidecar, no Rosenpass.
2. **Carriers are untouched.** VLESS+REALITY and Hysteria2 carry the same WireGuard tunnel, so the PSK protects every carrier. Do not change carrier settings or fingerprints.
3. **No TLS introspection.** The client does not try to read the negotiated TLS group. The PQ claim rests on the sealed PSK, not on the transport that carried it.
4. **Handshake is the proof.** A WireGuard handshake completes only if both ends hold the same PSK. That is the single condition for showing `pq_psk`.
5. **No pure-Dart cryptography.** Use the native bridge the app already ships. Go is preferred because the age reference implementation is Go.

## Step 0. Inventory (read-only; write `docs/PQ_INVENTORY.md`, then stop and report)

1. The native bridge already in the build (the sing-box or WireGuard library, gomobile, FFI, platform channels) and its Go version if any.
2. Where the WireGuard keypair is generated and where the peer registration request is built.
3. Where the credential bundle is turned into a WireGuard config and a sing-box profile, on each platform.
4. Where tunnel state and last-handshake time are read (Android VpnService, iOS Network Extension, desktop daemon).
5. Where secrets are stored today, and whether the Network Extension can read them.

If there is no Go in the build, report that before choosing a bridge.

## Shared contract (identical in all five work orders)

Keys, signatures and sealed blobs are standard base64 with padding unless stated. WireGuard keys use the same encoding as a WireGuard config file.

**C1. Node PQ capability.** Sent as `capabilities.pq` in the node `hello`, served unchanged in the gateway's node record, and shown in node `/api/v2/status`:

```json
"pq": {
  "v": 1,
  "psk_recipient": "age1pq1...",
  "psk_recipient_sig": "<Ed25519 signature>",
  "api_tls_spki_sha256": "<lowercase hex>"
}
```

- The signature is plain Ed25519 by the node's libp2p identity key (the key embedded in `node_id`) over the UTF-8 bytes of `"erebrus-pq-v1\n" + node_id + "\n" + node_wg_public_key + "\n" + psk_recipient`.
- A node is **PQ-capable** when `psk_recipient` is present and `psk_recipient_sig` verifies. The gateway and the client each verify it.
- `api_tls_spki_sha256` is the SHA-256 of the node API certificate's SubjectPublicKeyInfo. It is independent of PQ capability and may appear without the recipient fields.

**C2. Sealed PSK.** One additive field in the existing peer upsert body, relayed unchanged client → gateway → node:

```json
"wg_psk_sealed": "<an age v1 binary file encrypted to psk_recipient only>"
```

The plaintext inside the age file is exactly this JSON:

```json
{"v":1,"psk":"<32 bytes>","client_wg_public_key":"...","node_wg_public_key":"...","node_id":"...","exp":1765584000}
```

- The client generates `psk` from the OS CSPRNG, one per upsert, and sets `exp` to now + 5 minutes (Unix seconds). The node accepts an `exp` that is in the future and at most 10 minutes ahead.
- `wg_psk_sealed` and `wg_preshared_key` are mutually exclusive. `wg_preshared_key` keeps its current behaviour.
- The gateway forwards `wg_psk_sealed` only to a PQ-capable node. Otherwise it returns `PQ_UNAVAILABLE`.
- The node rejects any mismatch or expiry. For a sealed peer it never returns the PSK, and the bundle carries `wireguard.psk_mode: "sealed"`. The field is absent for other peers.
- A completed WireGuard handshake is the confirmation that both ends hold the PSK.
- The node reports its count of sealed peers as `load.wg_peers_pq` in `heartbeat`.

**C3. Workspace policy** (gateway → clients):

```json
{"policy_version":1,"quantum_mode":"preferred","require_sealed_drop":false,"allow_local_plaintext":true}
```

- `quantum_mode` is `preferred` (default) or `required`.
- Under `required`: VPN peers must use a sealed PSK; new Drop sends and uploads must be `hybrid_sealed`; remote AI requests go only over a `pq_tunnel` path. Anything else is blocked, never downgraded.
- `require_sealed_drop` applies the Drop rule on its own, in either mode.
- `allow_local_plaintext` governs unsealed content to an explicitly paired device on the local network: AI requests, and Drop sends that are not sealed. Loopback is always allowed. When false, those are blocked with `LOCAL_PLAINTEXT_DISABLED`.
- A client that cannot refresh policy keeps enforcing its cached copy and reports `POLICY_STALE`. Stale never means weaker.

**C4. Labels.** The only strings used in UIs, logs and exports:

- VPN: `pq_psk`, `classical`, `blocked`
- Drop object: `hybrid_sealed`, `legacy_encrypted`, `plaintext`. Drop uploads declare one of these as `object_protection`.
- Path: `pq_tunnel`, `tunnel` (classical WireGuard), `public_tls`, `local_plaintext`, `blocked`

**C5. Reason codes.**

- `PQ_UNAVAILABLE`: a PQ-protected path is required or requested, and the node, tunnel or platform cannot provide it.
- `SEALED_REQUIRED`: policy requires a sealed PSK or a sealed Drop object, and the request is not sealed.
- `LOCAL_PLAINTEXT_DISABLED`: policy forbids unsealed content to local devices.
- `NOT_PAIRED`: the local device is not explicitly paired, or its pinned key changed.
- `INSECURE_TRANSPORT`: plain HTTP to a non-local destination, or a redirect that downgrades the scheme.
- `POLICY_STALE`: policy could not be refreshed; the cached copy is being enforced.

**C6. Claim boundary.** Key delivery is post-quantum; authentication (WireGuard keys, node identity, TLS certificates) is classical. The gateway is trusted to name the right node. `pq_tunnel` describes this device's hop to the node; the exit node and the inference host see plaintext. File names and sizes of sealed Drop objects stay visible. No FIPS claim.

**C7. Order across repos.**

1. Gateway G1, G2, G3.
2. Node N1, N2, N3.
3. VPN V1, V2. Drop D1 to D3 can start once the V1 bridge exists.
4. Gateway G4, then VPN V3, AI A1 to A3, Drop D4.
5. Gateway G5, node N4, VPN V4.

## Work, in order

### V1. Bridge function `SealPSK`

One function in the existing native library:

```
SealPSK(nodeID, nodeWGPublicKey, clientWGPublicKey, pskRecipient, pskRecipientSig) -> (pskBase64, sealedBase64, error)
```

- Verify `pskRecipientSig` (C1) against the Ed25519 public key encoded in `nodeID`. Fail closed.
- Generate 32 random bytes from the OS CSPRNG, build the C2 JSON with `exp` = now + 5 minutes, `age.Encrypt` to the single hybrid recipient, return both values.
- The PSK crosses the bridge as a return value only. It is never logged, never placed in an error string, never serialised into app state that is persisted in clear.
- Unit tests in the bridge language: round-trip against an age hybrid identity, bad signature rejected, non-hybrid recipient rejected.

Accept: a blob from `SealPSK` decrypts with the node's test identity to valid C2 JSON; tests pass on Android, iOS and one desktop target.

### V2. Registration and config

- When the node is PQ-capable (C1) and the platform flag is on, call `SealPSK` and send `wg_psk_sealed` in the existing registration request. Do not send `wg_preshared_key`.
- When the bundle's `wireguard.psk_mode` is `sealed`, insert the local PSK into the WireGuard config (`PresharedKey`) and into the sing-box profile's WireGuard peer (`pre_shared_key`) before handing either to the tunnel. If the bundle does not say `sealed`, discard the local PSK and treat the tunnel as `classical`.
- Keep the PSK only where the tunnel implementation needs it, in OS-protected storage. Delete it when the peer is removed or replaced. Exclude it from support bundles, config exports and backups.
- A new PSK is generated on every registration. There is no in-tunnel rotation; peer expiry and re-registration are the rotation.

Accept: with a PQ-capable node, `wg show` equivalent reports a preshared key and a recent handshake on direct WireGuard, VLESS+REALITY and Hysteria2; with an older node, the tunnel connects as `classical` and no PSK is kept.

### V3. Status and `required` mode

- VPN label (C4): `pq_psk` only when the bundle is sealed, the PSK is installed, and a handshake has completed since install. Otherwise `classical`. Read tunnel state from the VPN component, never from a cached flag.
- Under `quantum_mode: required`: connect only to PQ-capable nodes; if sealing or the handshake fails, show `blocked` with `PQ_UNAVAILABLE` and do not fall back to a tunnel without the PSK. The kill switch behaviour that exists today applies.
- Cache the last policy. If it is `required` and cannot be refreshed, keep enforcing it (`POLICY_STALE` is a warning, not a downgrade).
- Expose the current VPN label and the active tunnel's subnet to the AI and Drop features through the existing in-app state, so they can identify a `pq_tunnel` path without re-deriving it. If AI or Drop run in a separate app or process, report how they read VPN state today before adding anything.

Accept: label changes to `classical` or `blocked` within one state poll when the tunnel drops or the peer is replaced; `required` never yields a connected tunnel without a PSK; roaming, sleep and background reconnect tests pass per platform.

### V4. Rollout

- One feature flag per platform (Android, iOS, Windows, macOS, Linux). Turn a platform on only after V1 to V3 pass on a real device.
- Record connect time and throughput before and after on one device per platform. The PSK adds no per-packet cost; investigate any regression above noise.

## Out of scope

Reading TLS groups in Dart, a native TLS transport, Rosenpass, carrier or fingerprint changes, a trusted-network classifier, in-tunnel PSK rotation, PQ signatures.

## Report back per PR

Files changed, test commands and output per platform, anything in the bundle or node record that did not match the contract, unresolved risks. Stop and ask before changing the shared contract.
