# A — adaptive transport decision

Stage A is not implemented.

The plan forbids adaptive transport on the old engine, and the pin did not move. The client is still sing-box v1.11.15 (`bc35aca01704497c179da1a03e45ad8e32f1a51b`). Retargeting that pin to v1.14.9 was stopped because `scripts/patches/sing-box.patch` and `scripts/patches/wireguard-go.patch` do not apply there. `scripts/libbox-common.sh` and `scripts/singbox-runtime.cmake` still name v1.11.15. See `u-engine-audit.md`.

No behavior change. Nothing in the connect path, the route builder, or the private-network flag was changed to add adaptive transport.
