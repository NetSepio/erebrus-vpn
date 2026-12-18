# S0 baseline — client VPN routing

Recorded from the `feat/adaptive-networking` worktree. No client patch, no engine upgrade, no route installed on the host. Runtime proof was not run.

## Git

| Item | Value |
|---|---|
| Remote | `https://github.com/NetSepio/erebrus-vpn.git` |
| `origin/main` | `bef2e5a0f26bbe083332d75f07c0358479872440` |
| Reviewer reference | `e6b12d66ff37b24360997fba18fd1a2813f66ffc` |
| Ancestry | `e6b12d6` is an ancestor of `origin/main` |
| Subjects after `e6b12d6` | `Bundle erebrus-seal with its own CMake target so desktop releases configure` |
| Checkout left on `main` | same SHA as `origin/main`; not reset |
| This branch | `feat/adaptive-networking` at that SHA, worktree only |

`AGENTS.md` is not in the tree. CI read: `.github/workflows/ci.yml` and `.github/workflows/release.yml`. Flutter is pinned to `3.47.7`. App version in `pubspec.yaml` is `1.1.2+16`.

## `_localRouteRules`

The function exists. It is private and static on `SingboxConfigBuilder` in `lib/vpn/vpn_models.dart` (`_localRouteRules`). `_route` is the only caller. It does not reject tunnel-originated traffic.

Rules it emits, in order:

1. If `wgServerHost` is non-empty and not `127.0.0.1`, a `direct` bypass for that host is inserted first (`domain` for a name, `ip_cidr` `/32` or `/128` for a literal). Stealth passes the carrier host here, not the inner WireGuard peer.
2. `protocol: dns` → action `hijack-dns`.
3. `ip_cidr: 127.0.0.0/8` → outbound `direct`. There is no `::1` rule.
4. When `allowLan` is true, `ip_is_private: true` → outbound `direct`.

`_route` then appends `extraRules` copied from the node sing-box profile, sets `final` to `wg-out`, and sets `auto_detect_interface`. When the bundle installs a sealed PSK, `SingboxConfigBuilder.build` inserts two probe rules at index 0. Those match only the renamed loopback inbound, port 443, and the egress-probe destinations, and they send that traffic to `wg-out`.

`docs/topology.md` describes rule 3 as the stealth loopback dial ("stealth loopback peers"), not as a block of traffic that arrives from `wg-out`. There is no route rule whose inbound is `wg-out` and no `reject` action in the builder. The kill-switch profile is separate and ends at outbound `block`.

What `ip_is_private` matches inside sing-box 1.11.15 was not read. That source tree is not in the checkout or the module cache.

## Modes, health, kill switch

`ConnectMode` in `lib/vpn/vpn_models.dart`:

| Mode | Transports tried, in order |
|---|---|
| Auto | WireGuard, VLESS + REALITY, Hysteria2 |
| Stealth | VLESS + REALITY, Hysteria2 |
| WireGuard | WireGuard |

`VpnController` (`lib/vpn/vpn_controller.dart`) builds one config per candidate with `useSystemTunnel: !PlatformCapabilities.usesDesktopVpnRunner` and `allowLan` from settings. A candidate whose tunnel comes up but has no egress is stopped and the next candidate is tried.

Health: native "connected" means the OS tunnel is up, not that the handshake finished. After connect, an egress probe must succeed. A later monitor probes about every 45 seconds in the foreground and every 5 minutes in the background. If received bytes grew by at least 32 KiB since the last check, and the tunnel is already healthy, the probe is skipped. Two failed probes mark the tunnel unhealthy, set the stage to error, and engage the kill switch when that setting is on. Settings default the kill switch to on (`AppSettingsController.killSwitchEnabled`).

Kill switch (`killSwitchBlockConfig`):

- Windows and Linux: mixed inbound on `127.0.0.1:10808`, route `final: block`, no TUN. The UI states that apps which bypass the system proxy are not blocked. The block profile does not add the LAN exclude list.
- Android, iOS, macOS: TUN with `auto_route` and `strict_route`, route `final: block`. The gateway host on its port is the only `direct` exception, looked up through `1.1.1.1` when the host is a name (`dns.final` is `dns-refused` for everything else, strategy `ipv4_only`). With Allow LAN, the same `route_exclude_address` list is set on the TUN.
- iOS and macOS also pass `includeAllNetworks` from the kill-switch setting and `excludeLocalNetworks` from Allow LAN into the VPN profile (`SingboxEngine.start`). `TunnelManager` notes that `excludeLocalNetworks` takes effect only together with `includeAllNetworks`.

## TUN, proxy, LAN, DNS

`PlatformCapabilities.usesDesktopVpnRunner` is Windows or Linux only. Those builds get `useSystemTunnel: false`: mixed inbound only, Clash API on `127.0.0.1:9090`, system proxy via `DesktopSystemProxy`. Android, iOS, and macOS get a TUN (`172.19.0.1/30`, gvisor, `auto_route`, `strict_route`) plus a credentialed mixed inbound on a per-install port. macOS product path is `ErebrusTunnel` (`docs/BUILD.md`, `docs/STATUS.md`). `SingboxDesktopRunner` still contains a macOS administrator TUN start and a proxy fallback that strips `tun` inbounds; `SingboxEngine` does not call that runner on macOS.

Allow LAN defaults to on. The builder's own `allowLan` parameter defaults to false; the controller passes the setting. When the setting is on, TUN `route_exclude_address` is `lanExcludeAddresses`:

- all of `10.0.0.0/8`
- `172.16.0.0/12` except the TUN `/30` (`172.19.0.0`–`172.19.0.3` stay inside)
- `192.168.0.0/16`, `169.254.0.0/16`, `224.0.0.0/4`
- `fc00::/7`, `fe80::/10`, `ff00::/8`

`100.64.0.0/10` is not in that list. `test/allow_lan_config_test.dart` expects `100.64.0.8` to stay covered by the tunnel. Node client addresses in tests and the changelog use both `10.0.0.x` and `100.64.0.8/32`. A narrow route for an old `10.0.0.x` prefix is not what the builder emits today.

DNS (`_dnsConfig`): `dns-direct` is `1.1.1.1` via `direct`, used for bootstrap names; `dns-remote` is `bundle.dns` or else `1.1.1.1`, detour `wg-out`; `final` is `dns-remote`; strategy `prefer_ipv4`. Android sets the VPN DNS to `172.19.0.2` (`ErebrusVpnService`). Apple sets `NEDNSSettings` from libbox's DNS server address. Direct WireGuard peers use `allowed_ips` `0.0.0.0/0` and `::/0`. Stealth peers keep the allowed IPs from the node profile; the client rewrites the private key, the server public key, the interface address, and a sealed PSK.

Split tunnel is Android-only and defaults off (`addAllowedApplication` / `addDisallowedApplication` in `ErebrusVpnService.applySplitTunnel`). iOS and macOS are system-wide Network Extensions. Windows and Linux have no per-app tunnel. On Android 13+ Allow LAN uses `excludeRoute`; older Android uses libbox's pre-subtracted route range.

Direct WireGuard dial hosts are pre-resolved to IPv4 only when not on the desktop runner. The desktop runner skips that resolve.

## Not proven

No phone, live node, or host-interface test was run. An unverified lab note about a second peer and a `127.0.0.1` listener was not re-run and is not evidence. See `s0-isolation-test-plan.md`.
