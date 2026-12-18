# S2 — headless Linux workload package

Package: `erebrus-headless`

Description: userspace sing-box config for one Linux workload. Mixed inbound on `127.0.0.1` only, no TUN, no root on the default path. One process holds one identity. Share is off unless the caller passes one `TunnelShare`. This package does not enforce host egress.

No route is installed and sing-box is not started. Nothing here was run against a live interface.

## What the entry writes

`bin/erebrus_headless.dart` calls `SingboxConfigBuilder.build` with `useSystemTunnel: false`. That is the existing desktop CLI proxy mode: a mixed inbound on `127.0.0.1:10808`, no TUN inbound, Clash API on `127.0.0.1` when the builder adds it. Allow LAN stays off. The entry does not change the host proxy or the host routing table, and it does not ask for root.

The client private key is read from `EREBRUS_CLIENT_PRIVATE_KEY` or from `--private-key-file`. An optional local PSK is read from `EREBRUS_LOCAL_PSK` or from `--psk-file`. A file argument wins over the environment variable. Those values are not accepted as command-line arguments and are not written to stdout or stderr. The config file contains the private key sing-box needs; the entry restricts that file to the owner on non-Windows and does not print it.

One process accepts one workload identity (`--identity`). A second identity in that process is refused. Two workloads are two processes.

Share stays null unless `--share-peer` and `--share-port` are both set. Those two fields become one `TunnelShare` and are passed through to the builder. There is no second share.

## Limits

A process with its own host network can bypass this proxy. Traffic is covered only when that process sends it to the loopback mixed inbound. Anything that opens its own path onto the host network never enters the config.

Enforceable egress needs an isolated runtime that cannot open that path. This package does not provide that runtime, and it does not claim that the loopback proxy is one.

`test/headless_workload_test.dart` checks the generated listen address and the second-identity refusal. That is a config fact, not a runtime proof of egress.
