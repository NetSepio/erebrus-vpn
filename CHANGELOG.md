# Changelog

## 1.1.3+17 — 2026-12-18

### TL;DR

- Internet VPN is unchanged.
- Private network prefixes can sit beside that one Internet connection. They stay off until Private networks is turned on.
- The app still uses sing-box v1.11.15.

### Changed

- **Private networks stay off.** The app can carry private network prefixes beside one Internet exit. Nothing is added until the Private networks setting is turned on, or the build is compiled with `--dart-define=EREBRUS_PRIVATE_NETWORKS=true`. A prefix that has no tunnel of its own is not sent through the Internet exit.
- **The last working carrier is optional.** Auto can try the last carrier that worked for the same node, for 12 hours, only when `EREBRUS_ADAPTIVE_AUTO` is set. It is off otherwise. WireGuard stays on WireGuard, and Stealth does not gain this.

### Fixed

- **Traffic that arrives from the VPN tunnel toward the device is rejected.** Outbound Internet VPN is unchanged.

### Build

- Pull request checks build the unsigned macOS app and skip unsigned iOS. GitHub's hosted macOS runners were failing to start the iOS job and marking the pull request red.

## 1.1.2+16 — 2026-12-18

### TL;DR

- Post-quantum sealing now works on macOS, Windows and Linux too, so a
  workspace that requires it can use every app.
- The kill switch recovers by itself. After a short outage the app
  reconnects without being opened, and on iOS and macOS the system keeps
  blocking even if Erebrus is closed.
- Switching nodes no longer sends traffic outside the tunnel while the new
  node is being set up.
- Release builds no longer write the sites you visit into the system log.
  **Detailed tunnel logs** in Settings turns that on for troubleshooting.

### Added

- **Detailed tunnel logs** setting, off by default. Release builds log the
  tunnel at warning level only, Apple log lines are private, and the app's
  own debug output is silenced. Turn it on to log every connection while
  troubleshooting. It applies on the next connect.

### Changed

- **Post-quantum sealing on every platform.** macOS, Windows and Linux now
  seal the extra tunnel key for nodes that support it, as Android and iOS
  already did, and show the PQ label in the node list. A workspace that
  requires post-quantum sealing can now use every app. Windows and Linux
  ship the seal as `erebrus-seal`, a small helper beside sing-box, so their
  builds need Go 1.25 or newer. Sealing is no longer a build-time setting:
  `EREBRUS_PQ_PSK_PLATFORMS` is gone from `.env`.
- **Switching nodes keeps the old tunnel until the new one is ready.** The
  new node is provisioned and its config built while the current tunnel
  still carries traffic, and only then are they swapped. With the kill
  switch on, any gap is covered by the block. If the block can't be
  confirmed after a second try, the switch stops with an error rather than
  connecting without protection.
- **The kill switch is enforced by the system on iOS and macOS.** Each
  connect writes the kill switch and Allow LAN access settings into the VPN
  profile (`includeAllNetworks`, `excludeLocalNetworks`), so the block holds
  even if the tunnel extension or the app is closed.
- **The kill switch recovers by itself.** While blocked, the app can still
  reach the Erebrus gateway, and only the gateway, so it reconnects when the
  network comes back instead of staying blocked until you open it. The
  gateway's name is looked up through 1.1.1.1, and the gateway sees the
  device's real address during a block.
- **Fewer health checks.** The connection check is skipped while traffic is
  flowing and backs off while the app is in the background. On iOS the
  extension reports traffic stats when asked instead of every second.
- **The kill switch setting says what it covers** on each platform.
- **Android: Always-on VPN is declared unsupported.** The system setting
  started the service with nothing to run, and with "Block connections
  without VPN" the phone had no network at all. It can no longer be turned
  on for Erebrus.

### Fixed

- **Key material is stored under one rule.** The WireGuard private key,
  credential bundles and guest configs are kept like the post-quantum keys:
  "this device only" keychain items on iOS and macOS (the data-protection
  keychain on macOS, which Time Machine and Migration Assistant don't copy),
  with no plaintext fallback outside debug builds. Existing entries move on
  first launch. Before, a Mac set up with Migration Assistant could carry
  the WireGuard key but not the post-quantum key, and the two Macs kept
  breaking each other's tunnel.
- **A deliberate disconnect stays disconnected.** On Demand could re-arm the
  kill-switch block profile at the next network change after you
  disconnected.
- **The WireGuard key rotates only when the gateway no longer knows the
  device** (`CLIENT_NOT_FOUND`). Any error containing "not found", such as a
  missing wallet, used to rotate it, deleting the post-quantum keys for
  every node.
- **Android: revoking the VPN can't race the tunnel,** and the tunnel config,
  keys included, is handed to the VPN service inside the app instead of
  through the system in an Intent.
- **Windows and Linux: release builds run only the sing-box shipped with the
  app,** never one in the working directory or named by `EREBRUS_SINGBOX`.
- **The local proxy on Android, iOS and macOS needs credentials.** It
  listened on a fixed, open port (10808), which let any app on the device
  send traffic through the tunnel past split tunneling. It now uses a
  random port and credentials per install, and the unused Clash API on port
  9090 is gone. A post-quantum tunnel left running by an older version on
  iOS or macOS is reconnected with the new settings after the update.
  Windows and Linux keep the fixed port, because the system proxy setting
  can't carry credentials.

### Build

- Windows and Linux builds include `erebrus-seal`, built with Go or taken
  from a prebuilt copy, and packaging fails if it is missing.
- Third-party GitHub Actions that handle signing secrets are pinned by
  commit.

### Known issues

- Android's Always-on VPN isn't supported yet.
- If the kill-switch block can't be confirmed during a node switch, the app
  shows an error and doesn't return to the previous node.

## 1.1.1+15 — 2026-12-15

### Added

- **Allow LAN access**, a new setting next to Split tunneling, on by default.
  While the VPN is connected, apps can reach devices on the same local
  network, such as Erebrus AI talking to a computer on the same Wi-Fi
  (NetSepio/erebrus-ai#10). Private (10/8, 172.16/12, 192.168/16, fc00::/7),
  link-local (169.254/16, fe80::/10) and multicast (224/4, ff00::/8)
  destinations stay on the physical network. Public traffic still goes
  through the tunnel. Turn it off for a strict full tunnel. A change applies
  on the next connect.
  - Android 13 and later exclude these routes from the VPN with
    `excludeRoute`. Older Android versions leave them out of the VPN's routes.
    iOS and macOS set them as excluded routes.
  - The tunnel's own DNS address (172.19.0.0/30) stays inside the tunnel.
  - With the setting on, the kill switch also leaves the local network
    reachable. It still blocks everything else.
  - On Windows and Linux, private addresses sent to the local proxy go
    direct instead of to the exit node.

### Fixed

- Settings rows with a longer description now show all of it. They were cut
  off after one line: the new Allow LAN access row, App disguise while the
  app is disguised, and Kill switch on Windows and Linux.

## 1.1.0+14 — 2026-12-11

### TL;DR

- The app can give each WireGuard tunnel a preshared key that only the node
  can open, sealed with a hybrid post-quantum key exchange (ML-KEM-768 +
  X25519). A recording of today's traffic cannot be decrypted later by
  breaking WireGuard's classical key exchange alone. It is on in the
  Android and iOS releases, for nodes that support it. macOS, Windows and
  Linux stay classical in this release.
- A workspace can require it. Under a `required` policy the app connects only
  with a sealed key, and refuses rather than falling back to a classical
  tunnel.
- On iOS and macOS the tunnel profile, WireGuard private key included, moved
  out of the system VPN preference into a device-only keychain item.
- The node list marks the nodes that support it with a PQ badge.
- On macOS, turning Auto-connect off now stops the system from reconnecting
  the VPN by itself.
- On Android, a Stealth connection that timed out no longer keeps retrying in
  the background.

### Before a workspace requires it

Under `required`, a device that cannot seal cannot connect at all. That means
macOS, Windows and Linux in this release, and every app older than 1.1.0.
Update members' phones first. The Quantum row in network diagnostics shows
which kind of tunnel a device has.

### Added

- **Sealed preshared keys.** For a node whose signed post-quantum recipient
  verifies against its node id, the app generates a fresh 32-byte PSK, seals
  it to that recipient (`filippo.io/age` v1.3.2) and sends only
  `wg_psk_sealed`. The PSK goes into the tunnel only when the node confirms
  `psk_mode: sealed`. It is kept in a "this device only" keychain item on
  iOS and macOS (the data protection keychain, so Time Machine and Migration
  Assistant do not copy it) and in the backup-excluded secure store on
  Android. There is no fallback to plain preferences. A PSK already in the
  macOS login keychain is copied into the data-protection keychain and the
  login copy is deleted. Each connect reuses the stored PSK, or replaces a
  peer whose PSK this device no longer holds. A peer whose config the gateway
  refuses as unsealed (`SEALED_REQUIRED`) or no longer has (404) is sealed
  again rather than failing the connect.
- **Per-platform switch.** `--dart-define=EREBRUS_PQ_PSK_PLATFORMS=android,ios,macos`
  turns sealing on for the listed platforms. The releases set `android,ios`.
  A build that does not pass it stays classical on every platform. Windows and
  Linux link no Go library and stay classical whatever the list says.
  `scripts/build-android-release.sh` now reads `.env` for it, like
  `build-all-release.sh`, and stops when there is no `.env`.
- **Workspace policy.** The app caches the `quantum_policy` in your profile,
  which the gateway sets to the strictest across your workspaces, and applies
  it from launch. Under `required`:
  - Only nodes that can take a sealed key are listed. If none can, the list
    says so instead of "No servers available".
  - A connect that cannot be sealed is refused with `PQ_UNAVAILABLE` or
    `SEALED_REQUIRED`. An imported or cached classical config is never used
    in its place. Offline, the refusal shows as the network error.
  - A classical tunnel is stopped when the policy turns `required`, including
    one the app shows as failed while the system still has it up. A tunnel
    whose kind the app cannot read is read again 10 seconds later and stopped
    if it is still unreadable. A policy that arrives while the app is checking
    the tunnel (on launch or resume) is applied when that check ends, and a
    classical tunnel that was up is stopped behind the kill switch instead of
    being dropped onto an open network. A switch back to `preferred` cancels a
    pending re-read, so lost traffic engages the kill switch as usual.
  - A sealed tunnel that stops passing traffic is a network problem, not a
    policy breach: it stays up, behind the kill switch when that is on.
    Stopping it would also turn On Demand off.

  An unknown mode is read as `required`. A profile without a policy keeps the
  cached one and marks it stale, so a stale policy never becomes weaker. If
  the app cannot write the policy for the extension at launch, it still
  starts, with the cached policy in force and marked stale. Sign-out and
  switching accounts forget the cached policy.
- **Quantum row in network diagnostics**, showing `pq_psk`, `classical` or
  `blocked`, with the reason and `POLICY_STALE` when it applies. A resumed
  tunnel shows `pq_psk` only after an egress probe proves it is the sealed
  one. Under `required` a tunnel that is up but unproven shows `blocked`.
- **PQ badge in the node list**, under the flag, on nodes whose verified
  recipient lets this app seal a key. A node without it gets a classical
  tunnel. The badge says what the node supports. The Quantum row says what the
  current tunnel uses. It is hidden on devices that cannot seal, where every
  tunnel is classical.

### Changed

- **iOS and macOS tunnel profile.** The sing-box profile is saved in a
  device-only keychain item in the new `com.erebrus.vpn.tunnel-config`
  access group, shared by the app and its extension. The VPN preference keeps
  only a reference to it.
  - The app writes the workspace policy to the app group, and the extension
    refuses a non-sealed profile under `required`, so On Demand cannot start
    one either.
  - Sign-out removes the profile and its keychain item. If that removal
    fails, the saved policy stays in force so the leftover profile cannot
    start as classical.
  - A profile saved inline by an older version still starts after a
    background update, so On Demand keeps working. Until the new app has been
    opened, the extension cannot see the workspace policy, so this holds even
    in a workspace that requires a sealed key. Once a policy write succeeds,
    the policy check applies to that profile. The app moves it into the
    keychain then, or drops it under `required`. A write that does not land
    leaves the inline profile in place. A move that fails is retried on the
    next successful write and before the next connect.
  - On Demand is turned on only for a profile the extension would start. At
    launch and after each policy write, it is turned off when the saved
    profile is empty (after sign-out) or is classical under `required`.
    Otherwise iOS relaunched a failing extension on every network change.
  - Release signing: the Runner and extension entitlements gain the keychain
    access group.
- **Builds.** Android's `libbox.aar` now binds `erebruspq` into the same Go
  runtime as sing-box. Each native build writes `<output>.stamp`, a hash of
  its build scripts, pins, patches, the Go version, the NDK version or deployment
  targets it was built for and, for the bridge, the Go sources of
  `native/erebruspq`. Other files there, such as `.DS_Store` or tests, do not
  change it. The local release scripts rebuild a library whose stamp is
  missing or different, so they no longer ship one built from older sources
  or other settings. The first release build after this change rebuilds every
  native library.
  iOS and macOS link `Erebruspq.xcframework` into the Runner. Builds that
  include the bridge need Go 1.25 or 1.26. CI gains a bridge job that runs
  `gofmt`, `go vet` and `go test -race`. The Apple build job builds and
  caches the framework. A new Android job builds a debug APK with the bridge
  bound into `libbox.aar`.
- **Patched VPN core.** The libbox builds apply two small patches from
  `scripts/patches` to the pinned sing-box and wireguard-go sources. A patch
  that no longer applies fails the build. The sing-box CLI used on Windows and
  Linux is unchanged.

### Fixed

- **Auto-connect on macOS did not control On Demand.** The setting switched
  the system's On Demand rule on iOS only, while on a Mac a connect with the
  setting on enabled the rule too. Turning the setting off then left it
  active, so the system kept bringing the VPN back up. The setting now
  switches On Demand on both, at once and at launch.
- **iOS: a tunnel start that failed late left the VPN core running.** When a
  step after the core had started failed, the extension reported the error
  but did not stop it. It now shuts the core down, as macOS already did.
- **A Stealth connection that timed out kept running in the background.** When
  the node's Stealth port did not answer, stopping the attempt could miss the
  WireGuard device that was still starting. It then retried about once a second
  until the app was closed. Seen on Android; the fix is in the VPN core, so the
  iOS and macOS builds get it too.
- **Stopping a connection while it was starting could close the app.** The VPN
  core's stop and start could each wait for the other, and it ends the process
  when a stop takes longer than 10 seconds.
- **Android: changing the App disguise closed the app without warning.** Android
  closes the app to swap its launcher icon. The app now asks first and says
  which icon to reopen it from. With a VPN connected, it also says that the VPN
  stays up and that its notification keeps the old name until you reconnect.
- **A required tunnel could be stopped without its second read.** Two checks
  that overlapped, such as a policy update during a sync, each counted an
  unreadable tunnel as a miss. A sealed tunnel could then be stopped behind
  the kill switch at once. Checks now share one run, and a second miss counts
  only after the 10-second recheck delay.
- **A node that refused a sealed key gets one more try.** The gateway answers
  502 `PQ_UNAVAILABLE` when the node refused the sealed PSK, for example after
  it rotated its recipient. The app now fetches the node again and seals once
  more when its recipient or WireGuard key changed. Before, that connect went
  classical, or under `required` was blocked until the next node refresh.
- **iOS and macOS: a policy update during a connect could leave a stale
  profile.** A start now runs in the same queue as the profile moves that
  follow a policy write. A move can no longer save the copy it loaded over the
  profile the start just wrote.

### Not covered

Key delivery is post-quantum. Authentication is still classical: the
WireGuard keys, the node identity and TLS. The gateway is still trusted to
name the right node, and the exit node sees your traffic as it does today.

## 1.0.12+13 — 2026-12-01

### TL;DR

- Android release builds are now shrunk and obfuscated by R8. Google Play
  reported DEX code optimisation below its threshold (obfuscation 1%), which
  limits an app's visibility and publishing. The APK also gets smaller, since
  unused classes and resources are dropped along the way.
- Adding a recovery email that already belongs to another account signs you in
  to that account instead of failing. The gateway joins the two and answers with
  a session for the one that held the address; the app adopts it, so you end up
  in that account rather than holding a token for one that no longer exists.

### Changed

- **Release builds run R8.** `minifyEnabled` and `shrinkResources` were both
  off, so every class in the APK shipped under its original name. They are on
  for both store flavors, with keep rules in `android/app/proguard-rules.pro`.

  The fragile part is the VPN core: the Go runtime inside `libbox.aar` resolves
  Java classes and methods by name over JNI, so anything renamed there fails at
  runtime — a tunnel that will not start — rather than at build time. `go.**`,
  `io.nekohasekai.libbox.**` and the four classes on our side of that bridge are
  kept whole. Nothing else of ours is.

  Dart code is unaffected either way: it ships as a native snapshot in
  `libapp.so`, not as DEX, so Play's DEX measurement never saw it.

- **Release workflow archives the R8 mappings.** An obfuscated stack trace is
  unreadable without them. Play reads the copy embedded in the App Bundle; the
  APKs published on GitHub now ship a `mapping.txt` beside them, and the build
  fails if one is missing, which also catches minification silently not running.

### Fixed

- **Adding an email that already had an account left the app holding a dead
  token.** `POST /api/v2/auth/email/verify` answered with the updated profile,
  and the app read every reply as one. The gateway now joins the two accounts
  when the verified address belongs to another one: that account keeps
  everything, this one is absorbed into it, and the reply is a session for the
  survivor — so the bearer the call was made with belongs to an account that no
  longer exists. Read as a profile, that reply produced an empty profile and
  left the dead bearer in place, which looked like a successful link until the
  next request failed. The verify call now reports which of the two happened,
  and the session is installed through the same path every login uses, which
  reloads the profile, referrals and rank for the account that survived. The
  sheet says "Signed in to your existing account" rather than "Email linked"
  when that is what happened.

## 1.0.11+12 — 2026-11-24

### TL;DR

- Dismissing the wallet signature prompt no longer makes the app disappear.
- The app draws its first frame without waiting for the network. Launch used to
  block on three gateway round-trips, so a slow, lossy or blocked connection
  meant a black screen for up to half a minute — reported as the app crashing
  or hanging on launch.
- The app can wear another name and icon in the launcher: Notes, Calculator or
  Weather. The VPN notification follows the disguise, and while one is on the
  app stays out of screenshots and the app switcher — under its own name,
  screenshots work as before.
- On iOS and macOS the UI is covered whenever the app is not frontmost, so the
  app switcher never holds a picture of your nodes or your wallet.
- The plan card no longer claims "23 of 7 days remaining", and sends you where
  plans are actually managed.
- The session token and VPN keys are excluded from Android backups, while
  settings still restore to a new phone; cleartext networking is narrowed from
  "anything" to the engine's own loopback ports.
- The app no longer offers to verify a gating NFT; the gateway stopped granting
  that entitlement and now answers 410.

### Fixed

- **The app vanished when a wallet sign-in was dismissed.** Cancelling the
  wallet's signature prompt — or in some cases returning from it — destroyed the
  app's whole task one second later: the window disappeared, the process was
  left frozen in the background, and the sign-in died mid-flight. It was never a
  crash, which is why nothing turned up in the crash logs. The cause was
  `android:taskAffinity=""` on MainActivity, carried in from the project's first
  commit: with no task affinity, the activity could not be re-parented back into
  its own task when the wallet (started as a single-task activity from another
  app) went away, so the task went with it. Reproduced and fixed on a Seeker —
  cancelling the prompt now returns to the app with the session intact.
- **Sign-in could fail for good on a device whose secure store had become
  unreadable.** The Android Keystore key that wraps the stored secrets cannot be
  exported, backed up or rebuilt, so once it no longer matches the stored
  ciphertext every secure-storage call fails — seen on a Seeker as "Failed to
  unwrap key" on every operation, which broke sign-in and left the app with no
  way out. Two things fixed it:
  - The store is now configured to reset itself when it cannot be read. It
    discards data that was already unreadable; the user signs in again and the
    client re-provisions. Previously the plugin threw for ever and nothing in
    the app could clear it.
  - `AuthSessionStore` no longer lets a storage failure escape into the auth
    flow. A session that cannot be written to disk will not survive a restart,
    which is not a reason to end the sign-in the user just completed.
- **The app could show a black screen for half a minute at launch, or not start
  at all.** `main()` awaited the session restore before `runApp`, and that
  restore awaited a token refresh, an entitlement read and a profile read —
  three sequential gateway round-trips with 8–12s timeouts each. On a slow,
  lossy or blocked network nothing was drawn until they finished or gave up: no
  splash, no error, and long enough for the OS to kill the start-up. For a VPN
  app a blocked gateway is a normal Tuesday, not an edge case.
  - The restore now lifts the splash as soon as secure storage has answered —
    which is what tells the app who the user is — and refreshes from the
    gateway behind the UI. `test/launch_startup_test.dart` stalls the gateway
    and fails if anything starts waiting on it again.
  - `detectDevice()` is bounded to two seconds. It is a platform-channel call
    into device_info_plus and it decides which wallet stack wraps the app, so
    it stays ahead of the first frame — but a channel that never answers no
    longer means an app that never draws.
  - A preference store that cannot be opened no longer stops the app from
    starting; every setting it holds has a default.

### Added

- **The plan card says what is actually true.** It showed "23 of 7 days
  remaining" for anything longer than the trial, because the remaining days were
  measured against the 7-day trial length — and the progress bar, clamped, sat
  permanently full. A paid term's length is not part of the entitlement, so the
  bar is now the trial's alone and a paid plan shows the date it runs to. Both
  states also end somewhere useful: plans belong to a workspace, so the card
  opens the workspace sheet instead of the "upgrade · coming soon" button it
  used to show to subscribers and free accounts alike. The card only takes the
  brand colour when there is a plan to show.

- **Launcher disguise.** The `MAIN`/`LAUNCHER` filter moves off `MainActivity`
  onto four `<activity-alias>` entries, exactly one enabled at a time, so the
  launcher's name and icon change without a reinstall. Settings → App disguise
  picks one. The incoming alias is enabled *before* the outgoing one is
  disabled: several OEM launchers drop an app that passes through a moment with
  no enabled launcher component, and the only way back is to reinstall. The
  `erebrusvpn://` deep link stays on `MainActivity`, so sign-in survives every
  switch.
  - The calculator wears a calculator's face — a light body, a dark display and
    round keys with the operator column in the brand orange — so it sits among
    real utilities in the drawer rather than announcing itself.
  - The copy lives in `lib/settings/disguise_profile.dart` and the aliases in
    the manifest; `test/disguise_profile_test.dart` fails if they drift apart,
    including the launcher labels and the icon resources, because nothing at
    runtime notices — the icon simply fails to change.
  - A disguise hides that Erebrus is *installed*. It does not protect what is
    stored: an unlocked device still hands everything over. The picker says so,
    and so should the marketing copy — "discreet", never "seizure-proof".

### Changed

- `FLAG_SECURE` blanks the recents thumbnail and refuses screenshots and screen
  recording **while a disguise is on**. A calculator icon whose recents preview
  shows a node list has told on itself, and Android writes that preview to
  disk — but under the app's own name there is nothing to give away, and the
  flag would otherwise cost every screenshot a user might legitimately want:
  of a connection problem, for support, or to show someone. The window follows
  the launcher the moment the disguise changes.
- iOS and macOS have no equivalent flag, so `PrivacyCover` in
  `lib/view/root_view.dart` covers the UI on `inactive` — the state the OS
  snapshot is taken in — and uncovers on `resumed`.
- Backup and device-to-device transfer stay enabled, so a new phone still
  restores the user's settings, but the secure store is excluded from both
  (`backup_rules.xml` for API 24–30, `data_extraction_rules.xml` for 31+). Two
  reasons pointing the same way: the key that encrypts it lives in the Android
  Keystore and is never backed up, so a restored copy is ciphertext the new
  device cannot read — and with `resetOnError: false` that unreadable copy
  surfaces as "could not restore the secure session" rather than a clean
  sign-in prompt. Leaving it out means a restored device starts signed out,
  which is the honest state, and the session token, WireGuard private keys and
  stealth credentials never leave the device.
- `android:usesCleartextTraffic="true"` is replaced by a network security config
  that permits cleartext to `127.0.0.1` and `localhost` only — the Clash API on
  :9090 and the mixed inbound on :10808. Everything that leaves the device is
  HTTPS, so the blanket flag was permitting far more than the app has ever used.

### Removed

- NFT gating. The gateway stopped granting a personal NFT entitlement and
  returns 410 on `POST /api/v2/subscriptions/nft/refresh`, so this removes an
  offer the app could not honour: `refreshNftEntitlement` on the auth client and
  the controller, `nftGatingEnabled` on `EntitlementState`, `kNftEntitlementDays`
  and the NFT badge in settings. The entitlement `source` doc now lists
  `onchain`, which is what prepaid USDC terms arrive as.

## 1.0.10+11 — 2026-11-17

### TL;DR (store release notes)

- Coming back to the app no longer flashes "Tunnel stalled" while the
  connection is checked.
- The private browser shows web pages in dark mode, with a setting to turn it
  off.
- A cleaner, more consistent browser: one toolbar on desktop, a stop button
  while pages load, and full tab titles.

### Fixed

- When the app was restored or brought to the foreground, the connect screen
  showed "Tunnel stalled" for a moment before the health check ran. A tunnel
  adopted from the system now reads "Verifying tunnel" until its first egress
  probe answers, and a tunnel that was already verified stays "Protected".
- On phones, the browser menu, tab switcher and link menu open over the
  dimmed page instead of a blank area.
- Tapping the address bar selects the whole address, so typing replaces it
  instead of being appended to the current URL. After editing, the address
  scrolls back to its start.
- Browser toasts sit above the bottom bar instead of covering it.
- Tab titles are no longer cut to 24 characters; each view shortens them only
  when it runs out of room.

### Changed

- The app uses a dark appearance on every platform, so sites with their own
  dark theme use it in the browser. Light-only pages are darkened
  automatically, with photos and video kept in their real colours. "Dark web
  pages" in the browser menu turns this off.
- Browser menus, the tab switcher, the link menu and the loading, error and
  "Connect to browse" screens share the app's sheet and panel styling, and
  every browser row uses the same side margin.
- While a page loads, the reload button becomes a stop button and a progress
  bar shows under the address bar.
- On desktop, back, forward, home, the tab count and the menu are in one
  toolbar; back and forward are greyed out when there is nowhere to go, and
  the bottom bar is gone. "Connect to browse" has an "Open VPN" button.

### Build

- CI and release builds are pinned to Flutter 3.47.7, the version this release
  was tested on. Flutter 3.50 deprecates `package:flutter/material.dart`,
  which failed `flutter analyze` when CI followed the latest stable.
- The Linux release builds on Ubuntu 24.04, so the bundle runs on the same
  distributions as before. Deprecation warnings from system libraries no
  longer stop the Linux build.

## 1.0.9+10 — 2026-11-01

### TL;DR (store release notes)

- Full servers are marked in the server list, and picking one no longer
  disconnects you.
- Server ping is accurate while you are connected.
- A server that connects but passes no traffic is reported after one attempt,
  and the app reconnects you to your previous server.

### Fixed

- Nodes that report `accepting_clients: false` are marked **Full** in the
  picker and can't be picked. Picking a full node no longer disconnects a
  working tunnel.
- Ping is no longer measured through the VPN. Probes through the tunnel
  answered locally and showed 5–16 ms for every node. While connected, the
  picker shows the pings measured before connecting, or none if none exist.
- The node picker opens on the tab that holds the current node. Before, a
  public node run by an organization opened an empty Private tab.
- A server whose tunnel comes up but forwards no traffic now gets one pass
  over its transports, not two. The app then shows "<node> is not passing
  traffic — pick another node". When the user was switching away from a
  working node, the app reconnects to that node, with the kill switch
  blocking traffic in between.

### Build

- CI builds the macOS and iOS apps (unsigned) on every pull request and push
  to `main`, with sing-box libbox cached between runs. Build failures are
  repeated as workflow annotations, so they can be read without signing in.

## 1.0.8+9 — 2026-11-01

### TL;DR (store release notes)

- Fixes a crash on Android when connecting to a VPN server.
- Connects to servers that assign both an IPv4 and an IPv6 address.
- Fixes the app freezing on the splash screen after returning from a wallet
  app such as Jupiter.

### Fixed

- Android 1.0.7 crashed on connect: its sing-box core was built with Go 1.27,
  which leaves an http2 symbol that sing-box v1.11.15 links to unresolved, so
  the library failed to load. Release builds use Go 1.26 again, and the libbox
  build now fails if any Go symbol is left unresolved.
- WireGuard connections failed when a node assigned a dual-stack address list
  (for example `100.64.0.8/32, fd00:64:64::8/128`); each address is now passed
  to sing-box as its own prefix, on every platform.
- The app no longer freezes on the splash screen when Android restarts it
  without ending the process (for example after returning from a wallet such
  as Jupiter on the Seeker).
- iOS archives build with Xcode 27, which rejected an unused CloudKit check in
  the scene delegate.

## 1.0.7+8 — 2026-10-29

### TL;DR (store release notes)

- Stay signed in: your login now renews automatically in the background, so
  you are no longer signed out every day. Open the app at least once every 30
  days to keep your session.
- Safer VPN protection: the app no longer reports you as protected before the
  tunnel is verified, and the kill switch no longer locks your connection when
  the very first connect fails.
- Private browsing through the VPN on Windows and Linux desktops.
- A redesigned account details screen with a clearer account-deletion flow.
- Clearer messages when you reach your plan's device limit or a device is
  paused.

### Added

- Persistent sign-in with rotating refresh tokens on Android, iOS, macOS,
  Windows, and Linux. Access tokens renew shortly before they expire and once
  more after an `ACCESS_TOKEN_EXPIRED` rejection; the 30-day refresh window
  slides forward with each renewal. Existing logins are upgraded in place, so
  updating does not require signing in again.
- Credentials are stored as one item in the platform's secure storage, and
  renewals are serialized across isolates, so
  concurrent requests never spend the same single-use refresh token twice.
- Proxy-routed in-app browsing on Windows and Linux desktops.

### Improved

- Account details and account deletion in Settings have been redesigned.
- Device-limit, paused-device, and billing errors are shown in plain words; the
  remaining retired free-trial text has been removed.
- Wallet and Google sign-in failures show readable error messages.
- Google sign-in on Android is shown only on builds whose signing key is
  registered with Google, and never on the Solana dApp Store build.

### Fixed

- The VPN no longer claims protection before the tunnel is verified, and the
  kill switch is enforced while connected.
- A failed first connection no longer engages the kill switch; an unverified
  blocking tunnel is torn down, and connect errors are logged.
- Sign-in callbacks (deep links) are delivered reliably on every platform,
  including when the app is launched by the callback.
- Platform-specific calls are guarded on platforms that do not support them.
- The in-app browser validates URLs before opening them in a new tab.
- Linux packages install the bundled sing-box runtime and desktop entry in the
  correct locations.

## 1.0.6+7 — 2026-08-21

### TL;DR (store release notes)

- Invite friends and earn XP — your referral card, invite code, redeem option,
  and lifetime XP now appear as soon as you sign in.
- Pending organization invites show up right on the Settings screen, so you
  never miss a workspace invitation.
- The connection timer now shows your true session length, even after
  reopening the app or switching tabs mid-session.
- Cleaner in-app browser: the new-tab address bar is empty and ready to type.
- Polished sign-in screen and more accurate referral wording.

### Improved

- The referrals card (invite code, invited/qualified counts, and the redeem-a-
  code field) now loads on sign-in and on session restore instead of staying
  hidden until a code was already redeemed, making the invite/XP flow reachable.
- Lifetime XP is now shown on the referrals card, sourced from the rank endpoint
  (the authoritative XP source) rather than assumed to arrive with the referral
  or profile responses; the "already applied" state is read from the gateway's
  authoritative binding flag.
- Pending organization invites are fetched on login/restore, so the Settings
  "Pending invites" badge and row appear without first opening the
  Organizations sheet.
- The VPN connection timer is anchored to the tunnel's real connect time,
  persisted across app restarts, so elapsed duration stays accurate through view
  rebuilds, tab switches, and cold starts.
- Login screen now reads "Welcome to Erebrus VPN", and the referrals copy
  reflects how XP is actually earned (no more unbacked "claim XP" wording).
- On macOS, closing or minimizing the window now hides Erebrus to the menu bar
  and removes its Dock icon; opening it from the tray restores the window.

### Fixed

- Signing out now clears pending organization invites and account-deletion
  request state, preventing one account's data from lingering when another
  account signs in during the same session.
- The in-app browser address bar no longer surfaces the internal
  `erebrus://home` scheme on the private start page — it stays empty so the
  "Search or enter address" hint is shown.

## 1.0.5+6 — 2026-08-18

### Improved

- Expired gateway sessions now automatically sign out instead of leaving the
  account and subscription UI in a stale authenticated state.
- Stored sessions are revalidated when the app starts and resumes, with a clear
  prompt to sign in again when authentication has expired.
- Settings now reflects organization-derived plans and no longer advertises the
  retired personal free-trial flow.

### Fixed

- Gateway HTTP errors retain their status and machine-readable code so expired
  sessions can be distinguished from permission and network failures.
- Private cached VPN credentials are not reused after a session-expiry response.

## 1.0.4+5 — 2026-08-07

### Added

- Human-readable personal and business plan labels across subscriptions and
  organization membership details.
- Connection-aware macOS menu-bar icon states: adaptive black/white while the
  VPN is live and a subdued icon while disconnected or transitioning.

### Improved

- Desktop navigation now uses a persistent branded sidebar with live VPN
  status, a wider default window, and a full-width private-browser workspace.
- Onboarding and sign-in layouts stay centered at a readable width in desktop
  windows while retaining their existing mobile behavior.
- Desktop navigation labels now use the same casing as mobile navigation.
- Organization role and plan metadata handles missing legacy plan values and
  long labels without misleading text or overflow.

### Fixed

- Live gateway coverage no longer assumes an obsolete node region while still
  validating production node display data.

## 1.0.3+4 — 2026-07-25

### Added

- Sign in with Apple on iOS and macOS, alongside the existing platform login
  choices. macOS also retains browser and token-based sign-in.
- Guest access from the login screen, with back navigation across supported
  form factors.
- Organization switching and organization-scoped VPN nodes. The server picker
  separates public nodes from private organization nodes and lets members
  change the active organization before connecting.
- Active transport reporting in connection diagnostics, the connect screen,
  desktop tray, and browser session status.
- Brave Search in the private browser and working network-tool shortcuts for
  FAST.com, public IP, DNS leak, WebRTC leak, IPv6, and Cloudflare connection
  diagnostics.
- VPN On Demand support for the iOS system tunnel profile.
- A sandboxed macOS Packet Tunnel Provider with native WireGuard,
  VLESS/REALITY, and Hysteria2 support for Mac App Store distribution.

### Improved

- Mobile guest and configuration-import layouts scale across compact screens
  without clipped controls or unnecessary scrolling.
- WireGuard/stealth controls now reflect whether a usable configuration exists
  and clearly show the transport selected by Auto mode.
- iOS tunnel status delivery is marshalled onto Flutter's platform thread.
- VPN health checks, gateway refreshes, and browser proxy synchronization avoid
  overlapping work that previously caused slowdowns and excessive memory use.
- Android release packaging is explicitly ARM64-only so every supported variant
  includes the native sing-box VPN core.
- Apple app and packet-tunnel targets now inherit the canonical Flutter version.
- Desktop config import is file-only and no longer links or requests camera
  access; Android and iOS retain QR-camera import.

### Fixed

- Missing iOS photo-library purpose metadata required by App Store validation.
- Missing iOS packet-tunnel bundle version during device installation.
- Apple authorization-code forwarding during native Sign in with Apple.
- macOS secure-storage failures now fall back safely when Keychain access is
  unavailable under the current signing identity.
- Android 7 notification and network-callback compatibility.
- Android WebView proxy capability checks and platform-specific plugin calls.
- Browser single-word searches incorrectly being treated as hostnames.
- Several iOS connection hangs, native callback threading issues, and tunnel
  health/probe performance problems.
- Missing macOS Utilities category metadata required for Mac App Store archive
  validation.
