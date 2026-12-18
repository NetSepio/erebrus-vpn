# Build & run

From "just cloned" to "connected to a VPN", in order.

## 1. Prerequisites

- **Flutter** (stable) — `flutter doctor` should be all green for the platforms
  you target. See https://docs.flutter.dev/get-started/install.
- For Android: Android Studio + an SDK + an arm64 device or emulator.
- For the native tunnel build (step 3): **Go 1.26 or newer** and the **Android NDK**. The post-quantum bridge needs Go 1.25. The Apple erebruspq library still requires Go 1.25 or 1.26 (`GOTOOLCHAIN=go1.26.11 ./scripts/build-erebruspq-apple.sh`). sing-box is pinned to v1.14.9. `build-libbox.sh` still rejects an archive that has unresolved Go symbols. Desktop CLI builds use `./scripts/build-singbox-cli.sh` and do not download upstream release archives.

## 2. Run the app (UI only)

```bash
flutter pub get
flutter analyze      # expect: No issues found!
flutter test         # expect: All tests passed!
flutter run          # launches on a connected device / emulator
```

At this point the UI runs on every platform. **Tunnel traffic** needs the native
engine below (Android/iOS/macOS: libbox; Windows/Linux: sing-box CLI).
See [STATUS.md](STATUS.md) for platform-specific tunnel and proxy differences.

The canonical application version is the `version:` field in `pubspec.yaml`.
Flutter maps `1.0.3+4` to Apple version `1.0.3` build `4`, and Android
`versionName=1.0.3` / `versionCode=4`.

## 3. Build the native tunnel (`libbox`)

The tunnel links sing-box's mobile core, `libbox` (`io.nekohasekai.libbox.*`).
It's a large generated binary, so it isn't checked in — build it once per platform.

All scripts share pinned versions via `scripts/libbox-common.sh`
(`SING_BOX_COMMIT`, `GOMOBILE_VERSION`, `LIBBOX_TAGS`).

They also apply two patches to the pinned sources. Each patch file says what it
fixes and why:

- `scripts/patches/sing-box.patch`: stopping an instance that is still starting.
- `scripts/patches/wireguard-go.patch`: a deadlock between stop and start.

A patch that no longer applies fails the build. When you move the sing-box pin,
check whether each one is still needed.

| Platform | Script | Output |
|---|---|---|
| Android arm64 | `./scripts/build-libbox.sh` | `android/app/libs/libbox.aar` |
| iOS device + sim | `./scripts/build-libbox-ios.sh` | `ios/Frameworks/Libbox.xcframework` |
| macOS M + Intel | `./scripts/build-libbox-macos.sh` | `macos/Frameworks/Libbox.xcframework` |
| iOS + macOS post-quantum bridge | `./scripts/build-erebruspq-apple.sh [ios\|macos\|all]` | `<platform>/Frameworks/Erebruspq.xcframework` |
| All of the above | `./scripts/build-libbox-all.sh` | Android + iOS + macOS |

Windows and Linux have **no libbox** — `gomobile bind` only targets
android/ios/macos. Those platforms tunnel through the sing-box CLI instead
(`./scripts/fetch-singbox-cli.sh`); the `build-libbox-{windows,linux}.sh`
scripts are fail-fast placeholders that explain this.

Android example:

```bash
./scripts/build-libbox.sh
flutter run            # arm64 device — can establish a tunnel
```

> Android is restricted to `arm64-v8a`.

CI (`.github/workflows/ci.yml`) builds the macOS and iOS apps unsigned on
every pull request. It caches each `Libbox.xcframework` under a key made from
`scripts/libbox-common.sh`, `scripts/patches`, that platform's build script and
the Go version, so changing a pin or a patch rebuilds libbox. The job also fails if the
`ErebrusTunnel.appex` extension is not embedded in the app. Signed Apple
builds still need NetSepio's Apple Developer team (76KW3AMAW5), so they are
made locally (see [Release builds](#release-builds)).

## 4. Connect to the network

The app needs a server config (a "credential bundle"). Wire one of:

- **Gateway (production):** set `VpnController.provisioner` to call
  `POST /api/v2/vpn/clients` on the Erebrus gateway and return a
  `CredentialBundle` from the response. This is the path with accounts,
  entitlements, and the server directory.
- **Manual import (testing):** paste a node's `singbox_profile` or its `vless://`
  / `hysteria2://` share URI to connect directly to one node — no gateway needed.

See [ARCHITECTURE.md](ARCHITECTURE.md) for how a bundle becomes a live tunnel.

## macOS (App Sandbox + Network Extension)

```bash
./scripts/build-libbox-macos.sh
./scripts/build-erebruspq-apple.sh macos
ruby ./scripts/setup-macos-tunnel.rb
flutter run -d macos
```

macOS uses the sandboxed **ErebrusTunnel Packet Tunnel Provider**. The extension
runs libbox and supports WireGuard, VLESS + REALITY, and Hysteria2 with the same
configuration and fallback path as iOS. The OS routes the in-app browser and
other apps through the full-device tunnel; `networksetup`, administrator
elevation, and a separate sing-box executable are not used.

Auth on desktop uses **web login** (not Reown). Stealth configs use the same Dart
`SingboxConfigBuilder` as mobile. Guest configuration import on desktop uses
the file picker only; camera scanning and camera entitlements are intentionally
excluded from every desktop build.

## Windows / Linux

Windows/Linux tunneling uses the **sing-box CLI**, not the
C++ `singbox_plugin` stubs in `windows/runner/` and `linux/runner/`.

Windows and Linux builds need **Go 1.25 or newer** on PATH: CMake builds
`erebrus-seal`, the post-quantum seal helper, and puts it beside the app and
sing-box. Without Go, CMake uses a copy from `./scripts/build-erebrus-seal.sh`
under `bin/erebrus-seal/`, and fails if there is none.

```bash
./scripts/fetch-singbox-cli.sh windows   # or linux
flutter run -d windows                   # or -d linux
# release + embed CLI:
./scripts/build-desktop.sh windows       # or linux
```

**What works today:** connect / disconnect, Auto / Stealth / WireGuard, egress
probe, live stats (Clash API), web wallet login, gateway node list + provision.

**System proxy:** On connect, `DesktopSystemProxy` routes HTTP/HTTPS/SOCKS through
`127.0.0.1:10808` (Windows: registry, Linux: `gsettings`).
The in-app browser and system browsers use the tunnel while connected. Close the
window to **minimize to tray**; use tray → Quit to exit fully.

**Optional later:** system-wide VPN without the CLI would need a `go build
-buildmode=c-shared` libbox shim (gomobile cannot target Windows/Linux) plus
Wintun / `cap_net_admin` TUN wiring in `singbox_plugin`. Not required for the
proxy-mode MVP.

## iOS

```bash
./scripts/build-libbox-ios.sh
./scripts/build-erebruspq-apple.sh ios
ruby ./scripts/setup-ios-tunnel.rb   # once — adds ErebrusTunnel target to Xcode
flutter run -d <iphone-device-id>
```

1. Build `Libbox.xcframework` (gomobile `-target=ios`).
2. `setup-ios-tunnel.rb` wires the **ErebrusTunnel** Packet Tunnel extension
   (sources in `ios/ErebrusTunnel/`).
3. Enable **App Groups** + **Network Extensions** on Runner + extension in the
   Apple Developer portal (`group.com.erebrus.vpn`, bundle `com.erebrus.vpn.ErebrusTunnel`).
4. Run on a **physical device** — VPN tunnels do not work in the Simulator.

WireGuard and stealth (VLESS/Hysteria2) use the same Dart `SingboxConfigBuilder` as
Android. Details in [STEALTH_CLIENT.md](STEALTH_CLIENT.md).

## Release builds

### One-shot release (recommended)

```bash
./scripts/build-all-release.sh
```

Builds every platform this host can produce, runs analyze + tests first, and
copies store artifacts into `dist/` named:

```text
ErebrusVPN-<platform>-vX.X.X.<ext>
```

| Artifact | Platform |
|----------|----------|
| `ErebrusVPN-android-playstore-v*.aab` | Google Play (keystore) |
| `ErebrusVPN-android-dappstore-v*.apk` | Solana dApp Store (keystore) |
| `ErebrusVPN-ios-v*.ipa` | TestFlight / App Store |
| `ErebrusVPN-macos-v*.zip` | macOS `.app` (sideload) |
| `ErebrusVPN-ubuntu-v*.tar.gz` | Linux (native or Docker) |
| `ErebrusVPN-windows-v*.zip` | Windows (Windows host / CI) |

On macOS, Ubuntu is built via Docker when the daemon is running; Windows is
skipped with a note (use a Windows machine or the GitHub `Release` workflow).
The script prints TestFlight / App Store upload steps after Apple builds.

Useful flags: `--skip-tests`, `--skip-verify`, single targets
(`android`, `ios`, `macos`, `ubuntu`, …). See `./scripts/build-all-release.sh --list`.

Native libraries (`libbox.aar`, `Libbox.xcframework`, `Erebruspq.xcframework`)
are rebuilt when missing or out of date. Each build writes `<output>.stamp`, a
hash of its build scripts, pins, patches and, for the bridge, `native/erebruspq`; a
library with no stamp or a different one is rebuilt. `--skip-libbox` fails
instead of rebuilding.

### Post-quantum sealing

Every build seals a post-quantum preshared key for nodes that support it;
there is no switch. Android, iOS and macOS link the erebruspq bridge. Windows
and Linux bundle it as `erebrus-seal`, a small Go helper beside sing-box.

To check a build, connect to a post-quantum node and open network diagnostics.
The Quantum row should read `pq_psk`.

### Android stores (standalone)

Configure the two signing blocks in `android/key.properties` and fill in
`.env`, then run:

```bash
./scripts/build-android-release.sh all
# or
./scripts/build-all-release.sh android
```

Outputs (Flutter paths; the all-release script also copies into `dist/`):

- Google Play:
  `build/app/outputs/bundle/playstoreRelease/app-playstore-release.aab`
- Solana dApp Store:
  `build/app/outputs/flutter-apk/app-dappstore-release.apk`

Android releases are intentionally `arm64-v8a` only because the bundled
sing-box VPN core is ARM64-only. Do not publish ARMv7 or x86 variants without a
matching `libgojni.so`.

### iOS / TestFlight

```bash
./scripts/build-all-release.sh ios
# equivalent:
./scripts/build-libbox-ios.sh && ./scripts/build-erebruspq-apple.sh ios
flutter build ipa --release --dart-define-from-file=.env
```

The App Store IPA is written under `build/ios/ipa/` and copied to
`dist/ErebrusVPN-ios-v*.ipa`. Verify that both `Runner.app` and
`ErebrusTunnel.appex` report the version and build from `pubspec.yaml`
before uploading with Transporter (or App Store Connect API).

**Upload:** Transporter → deliver IPA, or Xcode Organizer → Archive →
Distribute App → App Store Connect. Bundle IDs: `com.erebrus.vpn` +
`com.erebrus.vpn.ErebrusTunnel` (App Groups + Network Extensions).

### macOS

```bash
./scripts/build-all-release.sh macos
# equivalent local ZIP:
./scripts/build-libbox-macos.sh
./scripts/build-erebruspq-apple.sh macos
ruby ./scripts/setup-macos-tunnel.rb
flutter build macos --release --dart-define-from-file=.env
```

`dist/ErebrusVPN-macos-v*.zip` is for sideload / GitHub. For **Mac App Store**
delivery, open `macos/Runner.xcworkspace`, choose **Runner** and **Any Mac**,
then Product → Archive → Distribute App → App Store Connect. Both `Runner`
and `ErebrusTunnel` need App Store provisioning profiles with App Groups and
Network Extensions enabled.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `flutter run` fails linking, mentions `libbox` | `libbox.aar` not built — run `./scripts/build-libbox.sh`. |
| Tunnel won't start, "permission" error | The OS VPN consent was declined; the app re-asks on next connect. |
| Builds but only works on some phones | Expected — `arm64-v8a` only. Use an arm64 device/emulator. |
| `reality server is not included` | The `libbox.aar` was built without the REALITY tags — rebuild with the script (tags are set there). |
| App connects then drops on strict Wi-Fi | That's the fallback working — it should re-establish on a stealth carrier; check the mode is **Auto** or **Stealth**. |
| iOS connects then immediate error | Build libbox + run on a **physical device**; enable App Group + NE in Apple Developer portal. |
| macOS cannot create the VPN profile | Enable App Groups + Network Extensions for both macOS identifiers and refresh their provisioning profiles. |
| Stealth shows connected but no egress | Wait for stealth readiness probe; on node check `wg show` endpoint is `127.0.0.1:…` not the client IP. |
