# S0 isolation test plan

Properties to prove later. Runtime proof: **not run**. Do not install routes, start a system VPN, or run sing-box against the developer machine's interfaces. Phones, live nodes, and an upgraded engine are out of scope until a later approved pass.

A broad reject of loopback destinations is not assumed to be a complete fix. The checks below are the completeness bar. An unverified note that a second peer reached a listener on `127.0.0.1` under sing-box 1.11.15, and that an inbound `wg-out` reject placed first stopped that one case, was not re-run and is not evidence.

## What the current rules already do

Code only, from `SingboxConfigBuilder._localRouteRules` in `lib/vpn/vpn_models.dart`:

- They do not match inbound `wg-out`.
- They send `127.0.0.0/8` to `direct`. `docs/topology.md` documents that rule as the stealth loopback dial.
- They do not name `::1` or other IPv6 loopback forms.
- With Allow LAN (the settings default) they send `ip_is_private` to `direct` and exclude all of `10.0.0.0/8`, not a narrow `10.0.0.x` prefix.
- They do not exclude `100.64.0.0/10`.

That shape does not meet the properties in this plan. No rule was changed.

## Properties

Each row is unproven until a later run records a pass on the pinned engine, and again after any engine upgrade.

| ID | Property | Runtime |
|---|---|---|
| P1 | Traffic that enters from the tunnel (`wg-out`), and was not opened by this device, does not reach a local service. | not run |
| P2 | Return traffic for a session this device opened is delivered. | not run |
| P3 | The node resolver still answers. `bundle.dns` may be a `10.0.0.x` address; the phone's system DNS stays the tunnel DNS (`172.19.0.2` on Android). | not run |
| P4 | An explicit share is one service, one port, and one peer identity. A second peer, a second port, or another address on the same host stays blocked. | not run |
| P5 | Kill switch, Allow LAN, split tunnel, IPv4, IPv6, DNS, and the three carriers still behave as in `s0-baseline.md`. | not run |
| P6 | An old `10.0.0.x` client prefix is a narrow route. It does not exclude or capture all of RFC1918. | not run |
| P7 | `100.64.0.0/10` used as a WireGuard address is tested against another route or interface already using that range. | not run |

P1 has to cover more than `127.0.0.1`. Include `127.0.0.0/8`, `::1`, IPv4-mapped loopback, the unspecified addresses, link-local, the TUN `/30` (`172.19.0.1/30`, DNS `172.19.0.2`), the host's own LAN addresses, and the WireGuard interface address, on TCP and UDP. The stealth inner peer is dialed by this client toward `127.0.0.1` through the carrier. That outbound dial must keep working. P1 is about packets that arrive from a peer.

P2 includes replies for an ordinary outbound connection and replies for the one explicitly shared service in P4. A rule that drops every packet on `wg-out` would fail P2.

P5 matrix, same build, no engine bump:

- Carriers: direct WireGuard, VLESS + REALITY, Hysteria2, and Auto's fallback when the first candidate has no egress.
- Kill switch off, and kill switch on (unexpected drop and the block profile). On Apple, `includeAllNetworks` plus `excludeLocalNetworks`. On Android, the process-lifetime limit in the kill-switch subtitle.
- Allow LAN off (strict full tunnel) and on.
- Android split tunnel off, include, and exclude. iOS and macOS have no per-app split. Windows and Linux have no per-app tunnel.
- IPv4-only, IPv6-only, and dual-stack client addresses (`100.64.0.8/32, fd00:64:64::8/128` is the shape the changelog fixed).
- DNS: hijack to the tunnel resolver, bootstrap of the carrier or endpoint name via `dns-direct`, and a node resolver inside the tunnel.

P6 is not the current Allow LAN list. Today that list contains `10.0.0.0/8`, the rest of RFC1918 (with the TUN `/30` carved out of `172.16.0.0/12`), link-local, and multicast. A later change has to show that a node prefix such as `10.0.0.0/24` does not also exclude `10.1.0.0/16`, `192.168.0.0/16`, or `172.16.0.0/12`.

P7: client addresses already use `100.64.0.8/32`. That range is not in `lanExcludeAddresses`. A collision is a host or network that already routes `100.64.0.0/10` while the tunnel is up, with Allow LAN on and off.

## Platform limits

| Platform | Data plane today | What an isolation test can claim |
|---|---|---|
| Android | TUN via `ErebrusVpnService` + libbox. arm64 only. API 33+ uses `excludeRoute`; older releases use the subtracted route range. | Device TUN. Not run. |
| iOS | TUN via `ErebrusTunnel`. Physical device; the simulator does not run the tunnel. | Device TUN. Not run. |
| macOS | TUN via `ErebrusTunnel`. Not the desktop CLI. | Device TUN. Not run. |
| Windows | sing-box CLI, mixed inbound `127.0.0.1:10808`, system proxy. No TUN. Kill switch blocks proxy traffic only. | Proxy limits only. A TUN isolation result does not apply. Not run. |
| Linux | Same proxy model (`gsettings`; non-GNOME is already an open gap in `docs/STATUS.md`). | Proxy limits only. Not run. |

Windows and Linux also open a Clash API on `127.0.0.1:9090`. System-tunnel configs do not. Any later listener rule has to keep the stealth dial, the tunnel DNS, and these local listeners distinct.

Node profile `route.rules` are appended after `_localRouteRules`. A later isolation rule has to say whether those extra rules can match first.

## Out of scope for this pass

No config was applied. No `sing-box run`. No phone. No live node. Flutter tests were not run.
