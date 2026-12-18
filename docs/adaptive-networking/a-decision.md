# A — last-good carrier

The client pin is sing-box v1.11.15 (`bc35aca01704497c179da1a03e45ad8e32f1a51b`). Stage U did not move it. Adaptive selection is a reorder of the carriers Auto and Stealth already try. It is off unless `EREBRUS_ADAPTIVE_AUTO=true`.

When it is off, `orderCarriers` returns the permitted list unchanged: Auto is WireGuard, then VLESS, then Hysteria2. WireGuard mode is never reordered. Stealth never gains WireGuard. A remembered carrier is used only for the same node and the same endpoint, server key, and mode, and only for 12 hours. If UDP is known to be unavailable, only VLESS remains. An unknown UDP signal removes nothing.

`VpnController` stores that memory in the process after a successful connect and reads it on the next connect. It does not open a second tunnel, probe around the kill switch, or change nodes. No mid-session switch was added. No phone, impaired-link, or `sing-box check` run was made. The unit tests cover the reorder rules only.
