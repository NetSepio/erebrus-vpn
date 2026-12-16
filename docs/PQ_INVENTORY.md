# Erebrus Quantum: VPN client inventory and plan review

Step 0 of `docs/PQ_PLAN.md`, taken on branch `feat/pq-ready` from `main` at
`e08a1cc` (2026-12-06). The gateway and node sides (G1–G5, N1–N4) are on
`feat/pq-ready` in `erebrus-gateway` and `erebrus`.

## Inventory

### 1. Native bridge and Go version

- **libbox** (sing-box `v1.11.15`, `experimental/libbox`) bound with gomobile
  (`scripts/libbox-common.sh`, pinned `GOMOBILE_VERSION`). sing-box's own
  `go.mod` says `go 1.20`; the gomobile pin raises it to 1.25. sing-box
  v1.11.15 does not link with Go 1.27 (`scripts/build-libbox.sh` checks for
  unresolved `//go:linkname` symbols), so builds need **Go 1.25–1.26**. CI and
  release use `actions/setup-go` `1.26`.
- **Android**: `scripts/build-libbox.sh` → `android/app/libs/libbox.aar`.
  Everything runs in one process: `MainActivity.kt` owns the
  `dev.erebrus/singbox` MethodChannel and the VpnService.
- **iOS and macOS**: `Libbox.xcframework` is linked **only into the
  `ErebrusTunnel` Network Extension** (a separate process). Runner has no Go.
  Runner talks to the extension through `NETunnelProviderManager`
  (`ios/Runner/TunnelManager.swift`).
- **Windows and Linux**: the sing-box CLI is fetched as a binary
  (`scripts/fetch-singbox-cli.sh`) and driven by
  `lib/vpn/singbox_desktop_runner.dart`. No Go library is linked into the app;
  the bridge ships as the `erebrus-seal` helper beside sing-box (see V1).

Consequence for V1: the bridge goes into libbox on Android, into a separate
small `Erebruspq.xcframework` linked into Runner on iOS and macOS (Runner, not
the extension, builds the registration request), and into the separate
`erebrus-seal` helper process on Windows and Linux.

### 2. WireGuard keypair and registration request

- Keypair: `SingboxEngine.generateWireGuardKeyPair`
  (`lib/vpn/singbox_engine.dart:272`) calls native `genWgKeys` (libbox on
  Android, CryptoKit `Curve25519` in `ios/Runner/SingboxPlugin.swift:159` and
  the macOS equivalent), with a Dart fallback in `lib/vpn/wg_keygen.dart`.
- Registration: `GatewayClient.provisionClient` (`lib/vpn/gateway_client.dart`)
  reuses the row for this node and key (`GET /api/v2/vpn/clients`, then
  `GET …/{id}/config`) or creates one (`POST /api/v2/vpn/clients` with
  `name`, `node_id`, `wg_public_key`). It never sent `wg_preshared_key`.
  Orchestrated by `GatewayController` (`lib/vpn/gateway_controller.dart`).

### 3. Bundle to tunnel config

One path for every platform: `SingboxConfigBuilder.build`
(`lib/vpn/vpn_models.dart:640`) turns the `CredentialBundle` into a sing-box
JSON profile. Direct WireGuard builds the `wg-out` endpoint and peer itself;
VLESS+REALITY and Hysteria2 take the node's `singbox_profile` and detour the
same WireGuard peer through the carrier. No WireGuard `.conf` is ever built
for the tunnel (guest mode imports `.conf` files; it does not export them).

### 4. Tunnel state and last handshake

- State: the `VpnStage` stream from the engine
  (`VpnController._stageSub`) plus the health probe
  (`tunnelHealthy`, `_healthTimer`) that sends traffic through the tunnel.
- **Last-handshake time is not available.** libbox v1.11 exposes no
  WireGuard handshake API on any platform, and the desktop CLI does not
  report it. The clash API gives traffic counters only.

Consequence for V3: "a handshake has completed since install" is proven by
traffic. The route's final outbound is `wg-out` for every transport, so a
successful health probe after the config was installed implies a WireGuard
handshake with that PSK (a wrong PSK fails every handshake silently).

### 5. Secrets at rest, and what the extension reads

- `ErebrusSecureStorage` (`lib/platform/secure_storage.dart`): Keystore-wrapped
  store on Android (`resetOnError: true`), Keychain on Apple platforms
  (non-data-protection keychain on macOS), and on desktop a fallback to
  plain preferences (`DesktopPrefsStorage`) when the keychain is missing.
- Android backup and device transfer exclude `FlutterSecureStorage.xml`
  (`android/app/src/main/res/xml/backup_rules.xml`,
  `data_extraction_rules.xml`). The comment in `data_extraction_rules.xml`
  says `resetOnError: false`; the code says `true`. The comment is stale.
- iOS and macOS: the extension cannot read Runner's Keychain items (no shared
  access group). Runner passes the whole sing-box profile, WireGuard private
  key included, in `NETunnelProviderProtocol.providerConfiguration`
  (`ios/Runner/TunnelManager.swift:70`), which the extension reads at start
  (`ios/ErebrusTunnel/PacketTunnelProvider.swift:29`). The PSK travels the
  same way, with the same exposure as the private key. "Reset local VPN data"
  now clears it (`TunnelManager.clearConfiguration`, iOS and macOS).

### 6. VPN state for AI and Drop (V3)

Erebrus AI and Erebrus Drop are separate apps (separate repos, bundle IDs and
processes). Neither reads VPN state today, and there is no shared in-app state
to extend. Per V3 nothing was added; see "Decisions needed".

## What this branch does

| Work order | Change |
|---|---|
| V1 | `native/erebruspq` Go package: `SealPSK`, `VerifyRecipient`, plus Drop's D1 file functions (`GenerateIdentity`, `EncryptFile`, `DecryptFile`, `Fingerprint`, `IsSealed`) on age v1.3.2. `DecryptFile` stages plaintext in a private directory the caller passes. Rebuild the bridge binaries to pick up that signature. Bound into `libbox.aar` on Android (`io.nekohasekai.libbox.erebruspq.Erebruspq`), into `Erebruspq.xcframework` for Runner on iOS and macOS, and as the `erebrus-seal` helper (`native/erebruspq/cmd/erebrus-seal`) on Windows and Linux. The helper is pure Go (`CGO_ENABLED=0`), reads one JSON request of public values on stdin and returns the PSK and sealed value on stdout; `DesktopPskSealer` (`lib/vpn/pq/desktop_psk_sealer.dart`) runs it. CMake builds it with Go and installs it beside the executable (`scripts/erebrus-seal-runtime.cmake`). |
| V2 | `SealedPskProvisioner` (`lib/vpn/pq/sealed_provisioner.dart`) seals for PQ-capable nodes, sends `wg_psk_sealed` only, installs the PSK into the sing-box peer (`pre_shared_key`) only when the bundle says `psk_mode: sealed`, and keeps it in `PskStore` (Keychain "this device only" / the excluded Android store, no desktop fallback). |
| V3 | `VpnController.pqLabel` (`pq_psk` / `classical` / `blocked`), `required` blocking with `PQ_UNAVAILABLE` or `SEALED_REQUIRED`, policy cache with `POLICY_STALE`, a "Quantum" row in network diagnostics. The label comes from live tunnel state: a session resumed at launch is `pq_psk` only after an egress probe through it, and under `required` a tunnel that is up but not proven is `blocked`. A profile without `quantum_policy` keeps the cached policy and marks it stale. |
| V4 | No switch: `PqPlatformSupport.canSeal` (`lib/vpn/pq/pq_platform_support.dart`) is true on every platform: Android, iOS, macOS, Windows and Linux. 1.1.0 and 1.1.1 sealed on Android and iOS only, behind a build-time platform list that has since been removed. |

## Plan review

- **Contract.** No changes. The bundle field `wireguard.psk_mode` and the
  node record fields `pq_capable` and `capabilities.pq` are read exactly as
  C1–C2 define them; the node WireGuard key the signature covers is
  `endpoints.wireguard.public_key`, used verbatim. A client-side seal opened
  on the node's real code path in a cross-repo test (sealed blob 2588 bytes,
  well under the gateway's 4096 limit).
- **`wg show` acceptance (V2).** There is no `wg show` equivalent on any
  platform (inventory 4). The label is proven by traffic over `wg-out` after
  install. A node-side `wg show` during device testing remains the direct
  check.
- **V1 "tests pass on Android, iOS and one desktop target".** The Go tests run
  on the host (macOS) and in CI on Linux. Android and iOS run the same Go code
  through gomobile; on-device runs are part of the per-platform V4 gate.
- **Desktop Go version.** The Apple bridge must be built with Go 1.25 or 1.26.
  Go 1.27 stamps it for macOS 13, above Runner's 12.0 deployment target, so
  the app would not load on macOS 12. `scripts/build-erebruspq-apple.sh`
  refuses other versions.
- **Peer removal (V2 "delete it when the peer is removed").** The app has no
  screen that deletes a gateway client. The PSK is deleted when the peer is
  replaced (the gateway reuses the client row for the same node and key, so
  the node replaces the peer in place), when the WireGuard key rotates, and on
  "reset local VPN data". A
  device removed from the dashboard leaves its PSK on the device until the
  next connect replaces it; the key is then useless.

## Decisions needed

1. **Windows and Linux.** Decided: a separate `erebrus-seal` helper process
   rather than a c-shared library through FFI. It needs no C toolchain,
   cross-builds from any host, and follows the sing-box CLI the app already
   runs. The PSK crosses one pipe to the app, as it crosses the platform
   channel elsewhere.
2. **VPN state for AI and Drop.** They are separate apps, so "existing in-app
   state" does not exist. Options: an OS-level signal (a local socket or
   app-group file the VPN writes), or declare remote AI and Drop `required`
   paths unavailable until the apps merge. AI currently fails closed (no
   tunnel is ever assumed).
3. **iOS `providerConfiguration`.** The PSK and the WireGuard private key both
   sat in the tunnel's saved configuration until a reset cleared it. On iOS
   and macOS this branch now keeps the profile in a device-only Keychain item
   shared with the extension, and the preference holds only a reference
   (`TunnelConfiguration`, `ios|macos/Shared/TunnelConstants.swift`).

   **Upgrade.** A profile that an older version saved inline still starts. On
   Demand launches the new extension after a background update, before the app
   has run, so refusing that profile would leave the device with no VPN until
   the user opened the app. The trade-off: until the new app has run, the
   extension cannot see the workspace policy, so that profile starts even in
   a workspace that requires a sealed key. Once a policy write succeeds, the
   policy check applies to it. The app moves it to the Keychain then, and
   drops it instead when the policy requires a sealed key. A write that does
   not land leaves the inline profile in place. A move that fails is retried
   on the next successful write and before the next connect. Sign-out relaxes
   the extension only after the saved profile is gone. A policy flag the app has never written counts as
   "not required" only for such an inline profile. For a profile in the
   Keychain, which this version saved after writing the flag, a missing flag
   still counts as required. Windows and Linux keep the sing-box config on
   disk the same way.
