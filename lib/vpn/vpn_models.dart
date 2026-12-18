import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../platform/platform_capabilities.dart';
import 'gateway_http.dart';
import 'egress_ip_probe.dart';
import 'local_proxy_access.dart';
import 'concurrent_route_plan.dart';
import 'pq/pq_models.dart';

/// User-facing connection modes shown in the UI.
enum ConnectMode { auto, stealth, wireguard }

extension ConnectModeX on ConnectMode {
  String get label => switch (this) {
    ConnectMode.auto => 'Auto',
    ConnectMode.stealth => 'Stealth',
    ConnectMode.wireguard => 'WireGuard',
  };

  String get blurb => switch (this) {
    ConnectMode.auto => 'Fastest path, falls back to stealth if blocked',
    ConnectMode.stealth => 'Disguises traffic as normal HTTPS / QUIC',
    ConnectMode.wireguard => 'Fast direct tunnel for normal use',
  };

  /// Ordered transports the controller tries for this mode.
  List<Transport> get transports => switch (this) {
    ConnectMode.auto => const [
      Transport.wireguard,
      Transport.vlessReality,
      Transport.hysteria2,
    ],
    ConnectMode.stealth => const [Transport.vlessReality, Transport.hysteria2],
    ConnectMode.wireguard => const [Transport.wireguard],
  };
}

/// Concrete transport the sing-box engine runs.
enum Transport { wireguard, vlessReality, hysteria2 }

extension TransportX on Transport {
  String get label => switch (this) {
    Transport.wireguard => 'WireGuard',
    Transport.vlessReality => 'VLESS · REALITY',
    Transport.hysteria2 => 'Hysteria2',
  };

  /// UI protocol segment for the transport actually running the tunnel.
  ConnectMode get connectMode => switch (this) {
    Transport.wireguard => ConnectMode.wireguard,
    Transport.vlessReality || Transport.hysteria2 => ConnectMode.stealth,
  };
}

/// Org summary embedded on gateway node discovery (`GET /api/v2/nodes`) and the
/// operator node view (`GET /api/v2/operator/nodes`). Mirrors the gateway
/// `orgSummary` shape (api/org_views.go): `verification_status` (string),
/// `slug`, `display_name`, `description`, `website_url`, `plan`, and `id` (only
/// present for any org member).
class VpnNodeOrg {
  const VpnNodeOrg({
    required this.name,
    this.id,
    this.kind,
    this.verified = false,
    this.verificationStatus,
    this.slug,
    this.displayName,
    this.description,
    this.website,
    this.plan,
  });

  final String name;
  final String? id;
  final String? kind;

  /// Derived from [verificationStatus] == 'verified'.
  final bool verified;
  final String? verificationStatus;
  final String? slug;
  final String? displayName;
  final String? description;
  final String? website;
  final String? plan;

  /// Preferred display label: `display_name` falls back to `name`.
  String get label =>
      (displayName != null && displayName!.isNotEmpty) ? displayName! : name;

  factory VpnNodeOrg.fromJson(Map<String, dynamic> j) {
    String? str(String key) {
      final v = (j[key] ?? '').toString().trim();
      return v.isEmpty ? null : v;
    }

    final verificationStatus = str('verification_status');
    return VpnNodeOrg(
      name: (j['name'] ?? '').toString(),
      id: str('id'),
      kind: str('kind'),
      // Gateway sends `verification_status`; tolerate a legacy bool `verified`.
      verified: verificationStatus == 'verified' || j['verified'] == true,
      verificationStatus: verificationStatus,
      slug: str('slug'),
      displayName: str('display_name'),
      description: str('description'),
      // Gateway field is `website_url`; tolerate legacy `website`.
      website: str('website_url') ?? str('website'),
      plan: str('plan'),
    );
  }
}

/// An organization the signed-in user belongs to (`GET /api/v2/orgs`). The org
/// UUID (`id`) is returned for any org member; [slug] is always present
/// and is the stable key used to scope nodes to an org.
class VpnOrg {
  const VpnOrg({
    required this.name,
    required this.slug,
    this.id,
    this.role,
    this.plan,
    this.verificationStatus,
  });

  final String name;
  final String slug;
  final String? id;
  final String? role;
  final String? plan;
  final String? verificationStatus;

  bool get verified => verificationStatus == 'verified';

  factory VpnOrg.fromJson(Map<String, dynamic> j) {
    String? str(String key) {
      final v = (j[key] ?? '').toString().trim();
      return v.isEmpty ? null : v;
    }

    return VpnOrg(
      name: (j['name'] ?? '').toString(),
      slug: (j['slug'] ?? '').toString(),
      id: str('id'),
      role: str('role'),
      plan: str('plan'),
      verificationStatus: str('verification_status'),
    );
  }
}

/// Capability flags advertised by a node.
class VpnNodeCapabilities {
  const VpnNodeCapabilities({
    this.accessMode,
    this.appHosting = false,
    this.wildcardDomain,
  });

  final String? accessMode;
  final bool appHosting;
  final String? wildcardDomain;

  factory VpnNodeCapabilities.fromJson(Map<String, dynamic> j) {
    final wildcard = (j['wildcard_domain'] ?? '').toString().trim();
    final accessMode = (j['access_mode'] ?? '').toString().trim();
    return VpnNodeCapabilities(
      accessMode: accessMode.isEmpty ? null : accessMode,
      appHosting: j['app_hosting'] == true,
      wildcardDomain: wildcard.isEmpty ? null : wildcard,
    );
  }
}

/// A node from the gateway discovery list (`GET /api/v2/nodes`).
class VpnNode {
  VpnNode({
    required this.id,
    required this.name,
    required this.region,
    required this.did,
    required this.protocols,
    required this.loadPct,
    this.status = 'online',
    this.accessMode = 'public',
    this.deploymentProfile = 'standard',
    this.minTier = 0,
    this.zone,
    this.peerId,
    this.walletAddress,
    this.chain,
    this.ipHash,
    this.version,
    this.rxBytes,
    this.txBytes,
    this.lastHeartbeat,
    this.lastPeerHandshake,
    this.createdAt,
    this.latencyMs,
    this.downloadMbps,
    this.uploadMbps,
    this.speedtestMeasuredAt,
    this.org,
    this.capabilities,
    this.probeHost,
    this.probePorts = const [],
    this.wgPeersRegistered,
    this.wgPeersConnected,
    this.acceptingClients,
    this.pqCapable = false,
    this.pq,
  });

  final String id;
  final String name;
  final String region;
  final String did;
  final List<String> protocols;
  final double loadPct;
  final String status;
  final String accessMode;

  /// Node type: `standard` | `shield` | `sentinel`.
  final String deploymentProfile;
  final int minTier;
  final String? zone;
  final String? peerId;
  final String? walletAddress;
  final String? chain;
  final String? ipHash;
  final String? version;
  final int? rxBytes;
  final int? txBytes;
  final String? lastHeartbeat;
  final String? lastPeerHandshake;
  final String? createdAt;
  final int? latencyMs;
  final double? downloadMbps;
  final double? uploadMbps;
  final int? speedtestMeasuredAt;
  final VpnNodeOrg? org;
  final VpnNodeCapabilities? capabilities;
  final String? probeHost;
  final List<int> probePorts;
  final int? wgPeersRegistered;
  final int? wgPeersConnected;
  final bool? acceptingClients;

  /// The gateway verified the node's signed age recipient (`pq_capable`).
  /// The client verifies the signature again before sealing.
  final bool pqCapable;

  /// `capabilities.pq` plus the WireGuard key it is signed with (C1).
  final NodePqCapability? pq;

  /// The node offers a sealed PSK this client can try (V2).
  bool get offersSealedPsk => pqCapable && (pq?.isComplete ?? false);

  bool get supportsStealth =>
      protocols.contains('vless-reality') || protocols.contains('hysteria2');

  bool get isDraining => status.toLowerCase() == 'draining';
  bool get isOffline => status.toLowerCase() == 'offline';
  bool get isPrivateAccess => accessMode.toLowerCase() == 'private';

  bool get isShield => deploymentProfile.toLowerCase() == 'shield';
  bool get isSentinel => deploymentProfile.toLowerCase() == 'sentinel';
  bool get isStandard => deploymentProfile.toLowerCase() == 'standard';

  /// Human node-type label for the private picker (Standard / Shield / Sentinel).
  String get nodeTypeLabel {
    switch (deploymentProfile.toLowerCase()) {
      case 'shield':
        return 'Shield';
      case 'sentinel':
        return 'Sentinel';
      default:
        return 'Standard';
    }
  }

  bool get requiresHigherTier => minTier > 0;

  bool get hasLatency => latencyMs != null && latencyMs! > 0;
  bool get hasDownloadMbps => downloadMbps != null && downloadMbps! > 0;
  bool get hasUploadMbps => uploadMbps != null && uploadMbps! > 0;

  /// Node-reported Cloudflare speedtest (node → internet), not phone → node.
  bool get hasReportedSpeedtest =>
      speedtestMeasuredAt != null &&
      speedtestMeasuredAt! > 0 &&
      (hasLatency || hasDownloadMbps || hasUploadMbps);

  bool get hasHeartbeat => lastHeartbeat != null && lastHeartbeat!.isNotEmpty;

  bool get hasPeerHandshake =>
      lastPeerHandshake != null && lastPeerHandshake!.isNotEmpty;

  bool get isSolana => chain?.toUpperCase() == 'SOLANA';

  bool get canProbe =>
      probeHost != null && probeHost!.isNotEmpty && probePorts.isNotEmpty;

  /// True when the node is online and has room for another VPN peer.
  bool get canAcceptClients => acceptingClients != false && !isOffline;

  String get protocolsLabel {
    final parts = <String>[];
    if (protocols.contains('wireguard')) parts.add('WG');
    if (protocols.contains('vless-reality')) parts.add('VLESS');
    if (protocols.contains('hysteria2')) parts.add('Hy2');
    return parts.isEmpty ? 'VPN' : parts.join(' · ');
  }

  factory VpnNode.fromJson(Map<String, dynamic> j) {
    final caps = (j['capabilities'] as Map?)?.cast<String, dynamic>();
    final speedtest = (j['speedtest'] as Map?)?.cast<String, dynamic>();
    final orgMap = (j['org'] as Map?)?.cast<String, dynamic>();
    final org = orgMap == null ? null : VpnNodeOrg.fromJson(orgMap);
    final endpoints = (j['endpoints'] as Map?)?.cast<String, dynamic>();
    final probe = _parseProbeTargets(endpoints);
    final zone = (j['zone'] ?? '').toString().trim();
    final peerId = (j['peer_id'] ?? '').toString().trim();
    final walletAddress = (j['wallet_address'] ?? '').toString().trim();
    final chain = (j['chain'] ?? '').toString().trim();
    final ipHash = (j['ip_hash'] ?? '').toString().trim();
    final version = (j['version'] ?? '').toString().trim();
    final lastHeartbeat = (j['last_heartbeat'] ?? '').toString().trim();
    final lastPeerHandshake = (j['last_peer_handshake'] ?? '')
        .toString()
        .trim();
    final createdAt = (j['created_at'] ?? '').toString().trim();
    return VpnNode(
      id: (j['node_id'] ?? j['id'] ?? '').toString(),
      name: (j['name'] ?? 'Erebrus node').toString(),
      region: (j['region'] ?? '').toString(),
      did: (j['did'] ?? '').toString(),
      protocols: ((j['protocols'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList(),
      loadPct: (j['load_pct'] as num?)?.toDouble() ?? 0,
      status: (j['status'] ?? 'online').toString(),
      accessMode: (j['access_mode'] ?? caps?['access_mode'] ?? 'public')
          .toString(),
      deploymentProfile: (j['deployment_profile'] ?? 'standard').toString(),
      minTier: (j['min_tier'] as num?)?.toInt() ?? 0,
      zone: zone.isEmpty ? null : zone,
      peerId: peerId.isEmpty ? null : peerId,
      walletAddress: walletAddress.isEmpty ? null : walletAddress,
      chain: chain.isEmpty ? null : chain,
      ipHash: ipHash.isEmpty ? null : ipHash,
      version: version.isEmpty ? null : version,
      rxBytes: (j['rx_bytes'] as num?)?.toInt(),
      txBytes: (j['tx_bytes'] as num?)?.toInt(),
      lastHeartbeat: lastHeartbeat.isEmpty ? null : lastHeartbeat,
      lastPeerHandshake: lastPeerHandshake.isEmpty ? null : lastPeerHandshake,
      createdAt: createdAt.isEmpty ? null : createdAt,
      latencyMs: (speedtest?['latency_ms'] as num?)?.toInt(),
      downloadMbps: (speedtest?['download_mbps'] as num?)?.toDouble(),
      uploadMbps: (speedtest?['upload_mbps'] as num?)?.toDouble(),
      speedtestMeasuredAt: (speedtest?['measured_at'] as num?)?.toInt(),
      org: org,
      capabilities: caps == null ? null : VpnNodeCapabilities.fromJson(caps),
      probeHost: probe.$1,
      probePorts: probe.$2,
      wgPeersRegistered: (j['wg_peers_registered'] as num?)?.toInt(),
      wgPeersConnected: (j['wg_peers_connected'] as num?)?.toInt(),
      acceptingClients: j['accepting_clients'] == true
          ? true
          : (j['accepting_clients'] == false ? false : null),
      pqCapable: j['pq_capable'] == true,
      pq: NodePqCapability.fromNodeJson(caps, endpoints),
    );
  }

  static (String?, List<int>) _parseProbeTargets(
    Map<String, dynamic>? endpoints,
  ) {
    if (endpoints == null) return (null, const []);
    final wg = (endpoints['wireguard'] as Map?)?.cast<String, dynamic>();
    final vless = (endpoints['vless_reality'] as Map?)?.cast<String, dynamic>();
    final hy2 = (endpoints['hysteria2'] as Map?)?.cast<String, dynamic>();
    final host = (wg?['host'] ?? '').toString().trim();
    final ports = <int>[];
    void addPort(dynamic value) {
      final port = (value as num?)?.toInt();
      if (port != null && port > 0 && !ports.contains(port)) ports.add(port);
    }

    addPort(vless?['port']);
    addPort(hy2?['port']);
    addPort(wg?['port']);
    return (host.isEmpty ? null : host, ports);
  }
}

/// Sorts nodes for the picker: client ping (if measured) → load → name.
List<VpnNode> sortNodesForPicker(
  Iterable<VpnNode> nodes, {
  Map<String, int>? clientPingMs,
}) {
  final list = nodes.toList();
  list.sort((a, b) => _compareNodesForPicker(a, b, clientPingMs: clientPingMs));
  return list;
}

int _clientPingSortKey(VpnNode node, Map<String, int>? clientPingMs) {
  final ms = clientPingMs?[node.id];
  if (ms == null || ms <= 0) return 1 << 20;
  return ms;
}

int _compareNodesForPicker(
  VpnNode a,
  VpnNode b, {
  Map<String, int>? clientPingMs,
}) {
  // Prefer nodes that are actively accepting new clients.
  final aAccept = a.canAcceptClients ? 1 : 0;
  final bAccept = b.canAcceptClients ? 1 : 0;
  if (aAccept != bAccept) return bAccept - aAccept;

  if (clientPingMs != null && clientPingMs.isNotEmpty) {
    final ping = _clientPingSortKey(
      a,
      clientPingMs,
    ).compareTo(_clientPingSortKey(b, clientPingMs));
    if (ping != 0) return ping;
  }

  final load = a.loadPct.compareTo(b.loadPct);
  if (load != 0) return load;
  return a.name.toLowerCase().compareTo(b.name.toLowerCase());
}

/// The unified credential bundle returned by the gateway when a VPN client is
/// provisioned (`POST /api/v2/vpn/clients`) — it is the node's bundle: a
/// WireGuard config plus carrier share URIs and a ready sing-box profile.
class CredentialBundle {
  CredentialBundle({
    required this.serverPublicKey,
    required this.endpoint,
    required this.address,
    required this.dns,
    required this.vlessUri,
    required this.hysteria2Uri,
    required this.singboxProfile,
    this.pskMode = '',
    this.localPsk,
  });

  /// `wireguard.psk_mode`: [pskModeSealed] for a peer registered with a
  /// sealed PSK, empty for any other.
  static const pskModeSealed = 'sealed';

  final String serverPublicKey;
  final String endpoint; // host:port of the node's WireGuard listener
  final String address; // client tunnel address CIDR, e.g. 10.0.0.2/32
  final String dns;
  final String vlessUri;
  final String hysteria2Uri;
  final Map<String, dynamic> singboxProfile;
  final String pskMode;

  /// The WireGuard PSK this device sealed for this peer. Held in memory for
  /// the config builder only: never serialised by [toJson], never cached
  /// with the bundle, never logged. Set by the sealed provisioner when the
  /// node confirmed [pskModeSealed].
  final String? localPsk;

  bool get isSealed => pskMode == pskModeSealed;

  /// The PSK goes into the tunnel config (V2): sealed bundle, key at hand.
  bool get installsSealedPsk =>
      isSealed && localPsk != null && localPsk!.isNotEmpty;

  /// A copy carrying [psk] (or none).
  CredentialBundle withLocalPsk(String? psk) => CredentialBundle(
    serverPublicKey: serverPublicKey,
    endpoint: endpoint,
    address: address,
    dns: dns,
    vlessUri: vlessUri,
    hysteria2Uri: hysteria2Uri,
    singboxProfile: singboxProfile,
    pskMode: pskMode,
    localPsk: psk,
  );

  factory CredentialBundle.fromJson(Map<String, dynamic> j) {
    final wg = (j['wireguard'] as Map?)?.cast<String, dynamic>() ?? const {};
    final profile =
        (j['singbox_profile'] as Map?)?.cast<String, dynamic>() ??
        <String, dynamic>{};
    // Gateway may put the WG endpoint at wireguard.endpoint or transports[0].uri.
    var endpoint = (wg['endpoint'] ?? '').toString();
    if (endpoint.isEmpty) {
      final transports = (j['transports'] as List?) ?? const [];
      for (final t in transports) {
        if (t is Map && (t['kind'] ?? '').toString().contains('wireguard')) {
          endpoint = (t['uri'] ?? '').toString();
          break;
        }
      }
    }
    return CredentialBundle(
      serverPublicKey: (wg['server_public_key'] ?? '').toString(),
      endpoint: endpoint,
      address: (wg['address'] ?? '').toString(),
      dns: (wg['dns'] ?? '1.1.1.1').toString(),
      vlessUri: (j['vless_uri'] ?? '').toString(),
      hysteria2Uri: (j['hysteria2_uri'] ?? '').toString(),
      singboxProfile: profile,
      pskMode: (wg['psk_mode'] ?? '').toString(),
    );
  }

  /// Never includes [localPsk].
  Map<String, dynamic> toJson() => {
    'wireguard': {
      'server_public_key': serverPublicKey,
      'endpoint': endpoint,
      'address': address,
      'dns': dns,
      if (pskMode.isNotEmpty) 'psk_mode': pskMode,
    },
    'vless_uri': vlessUri,
    'hysteria2_uri': hysteria2Uri,
    'singbox_profile': singboxProfile,
  };

  bool get hasWireGuard =>
      serverPublicKey.isNotEmpty && endpoint.isNotEmpty && address.isNotEmpty;

  bool get hasStealth =>
      singboxProfile.isNotEmpty &&
      (vlessUri.isNotEmpty || hysteria2Uri.isNotEmpty);

  /// Host:port the client actually dials for [transport] (for logs / diagnostics).
  String dialTarget(Transport transport) {
    switch (transport) {
      case Transport.wireguard:
        return endpoint;
      case Transport.vlessReality:
        final m = RegExp(
          r'^vless://[^@]+@([^:/?#]+):(\d+)',
        ).firstMatch(vlessUri);
        if (m != null) return '${m.group(1)}:${m.group(2)}';
        return endpoint;
      case Transport.hysteria2:
        final m = RegExp(
          r'^hysteria2://[^@]+@([^:/?#]+):(\d+)',
        ).firstMatch(hysteria2Uri);
        if (m != null) return '${m.group(1)}:${m.group(2)}';
        return endpoint;
    }
  }
}

/// One peer prefix and one destination port allowed in from the tunnel.
/// [SingboxConfigBuilder.build] takes this only when the caller passes it.
class TunnelShare {
  const TunnelShare({required this.peerCidr, required this.port});

  /// Matched as `source_ip_cidr`: the peer that arrived on `wg-out`.
  final String peerCidr;

  /// The one destination port [peerCidr] may reach.
  final int port;
}

/// Builds the sing-box configuration the on-device engine runs, from a
/// credential bundle, a chosen transport, and the client's locally-held
/// WireGuard private key. WireGuard is always the endpoint; stealth transports
/// wrap it (the node profile already encodes the carriers + REALITY params).
class SingboxConfigBuilder {
  static const String clientKeyPlaceholder = 'REPLACE_WITH_CLIENT_PRIVATE_KEY';
  static const String wgEndpointTag = 'wg-out';
  static const String carrierVlessTag = 'carrier-vless';
  static const String carrierHy2Tag = 'carrier-hysteria2';

  /// sing-box TUN address. [tunDnsAddress] is the tunnel DNS resolver on-device.
  static const String tunAddress = '172.19.0.1/30';
  static const String tunDnsAddress = '172.19.0.2';

  /// Resolver used on the physical network for names that must resolve
  /// before (or without) a tunnel: peer and carrier hosts, and the gateway
  /// while the kill switch blocks.
  static const String dnsBootstrapServer = '1.1.1.1';

  /// Destinations kept off the tunnel when "Allow LAN access" is on: private
  /// (RFC 1918 / ULA), link-local and multicast ranges, so another app can
  /// reach a computer on the same Wi-Fi while the VPN is connected.
  ///
  /// 172.16.0.0/12 contains the TUN's own [tunAddress] network, which carries
  /// the tunnel DNS resolver at [tunDnsAddress]. That /30 stays routed into
  /// the TUN; the rest of 172.16.0.0/12 is excluded as smaller prefixes.
  static final List<String> lanExcludeAddresses = List.unmodifiable([
    '10.0.0.0/8',
    ..._ipv4RangeWithout('172.16.0.0/12', tunAddress),
    '192.168.0.0/16',
    '169.254.0.0/16',
    '224.0.0.0/4',
    'fc00::/7',
    'fe80::/10',
    'ff00::/8',
  ]);

  /// Loopback mixed inbound: the system proxy on Windows and Linux, and the
  /// egress probe everywhere. [localProxyPort] is the fixed, open desktop
  /// port; system-tunnel configs (Android, iOS, macOS) take a per-install port
  /// and credentials from [LocalProxyAccess].
  static const String localProxyHost = '127.0.0.1';
  static const int localProxyPort = 10808;

  /// The mixed inbound port of a config built with [systemTunnel].
  static int localProxyListenPort({required bool systemTunnel}) =>
      systemTunnel ? LocalProxyAccess.current.port : localProxyPort;

  /// The mixed inbound as an HTTP `PROXY` authority, with this install's
  /// credentials under the system tunnel.
  static String localProxyAuthority({required bool systemTunnel}) =>
      systemTunnel
          ? LocalProxyAccess.current.proxyAuthority(localProxyHost)
          : '$localProxyHost:$localProxyPort';
  static const sealedProbePrefix = 'sealed-wg-';
  static const String localMixedInboundTag = 'mixed-in';

  /// sing-box log level for a tunnel config. At `info` sing-box logs every
  /// connection with its destination, and the platform log keeps it (os_log,
  /// logcat), so a release build logs at `warn` unless the user turned on
  /// "Detailed tunnel logs".
  static String tunnelLogLevel({
    required bool verbose,
    bool release = kReleaseMode,
  }) => release && !verbose ? 'warn' : 'info';

  /// Enables the local Clash API, which the Windows and Linux runner reads for
  /// live traffic stats. System-tunnel builds take their counters from libbox's
  /// command server and open no API port.
  static Map<String, dynamic> _withClashApi(Map<String, dynamic> config) {
    final out = Map<String, dynamic>.from(config);
    final experimental = Map<String, dynamic>.from(
      (out['experimental'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
    final secret = _generateClashApiSecret();
    experimental['clash_api'] = {
      'external_controller': '127.0.0.1:9090',
      'secret': secret,
    };
    out['experimental'] = experimental;
    return out;
  }

  static String _generateClashApiSecret() {
    final bytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    return base64Encode(bytes);
  }

  /// Resolves dial hostnames to IPv4 so WireGuard can handshake before tunnel DNS
  /// (hostname → dns-remote → wg-out chicken-and-egg on Android).
  static Future<Map<String, String>> resolveDialHosts(
    CredentialBundle bundle,
  ) async {
    final hosts = <String>{};
    final (wgHost, _) = _splitHostPort(bundle.endpoint);
    if (wgHost.isNotEmpty && !_isIpLiteral(wgHost)) hosts.add(wgHost);

    for (final t in Transport.values) {
      if (t == Transport.wireguard) continue;
      final target = bundle.dialTarget(t);
      final (h, _) = _splitHostPort(target);
      if (h.isNotEmpty && !_isIpLiteral(h)) hosts.add(h);
    }

    final out = <String, String>{};
    for (final host in hosts) {
      try {
        final ips = await GatewayHttp.resolveHost(host);
        if (ips.isNotEmpty) {
          out[host] = ips.first.address;
          debugPrint('[VPN] resolved dial host $host → ${ips.first.address}');
        }
      } catch (e) {
        debugPrint('[VPN] dial host resolve failed for $host: $e');
      }
    }
    return out;
  }

  static String _peerHost(String host, Map<String, String>? resolvedHosts) {
    if (host.isEmpty) return host;
    return resolvedHosts?[host] ?? host;
  }

  /// Returns a complete sing-box config map for [transport]. [clientPrivateKey]
  /// is the base64 WireGuard private key generated and stored on-device.
  static Map<String, dynamic> build({
    required CredentialBundle bundle,
    required Transport transport,
    required String clientPrivateKey,

    /// When false (desktop CLI / unsigned macOS), only the local mixed proxy
    /// inbound is used — no TUN (avoids needing root). Pair with system HTTP proxy.
    bool useSystemTunnel = true,

    /// Hostname → IPv4 from [resolveDialHosts]; avoids WG handshake DNS deadlock.
    Map<String, String>? resolvedHosts,

    /// "Allow LAN access": keep [lanExcludeAddresses] off the TUN and route
    /// private destinations `direct`. False is a strict full tunnel.
    bool allowLan = false,

    /// One explicit inbound share. Null shares nothing.
    TunnelShare? share,

    /// Extra private networks on this same TUN. Null leaves the public VPN
    /// route table unchanged.
    ConcurrentRoutePlan? concurrent,

    /// "Detailed tunnel logs": sing-box logs at `info`, one line per
    /// connection with its destination, even in a release build.
    bool verboseLogs = false,
  }) {
    if (!bundle.hasWireGuard) {
      throw StateError('credential bundle is missing wireguard fields');
    }
    var config = transport == Transport.wireguard
        ? _buildDirectWireGuard(bundle: bundle, clientPrivateKey: clientPrivateKey,
            useSystemTunnel: useSystemTunnel, resolvedHosts: resolvedHosts,
            allowLan: allowLan, share: share, concurrent: concurrent)
        : _buildStealth(bundle: bundle, transport: transport, clientPrivateKey: clientPrivateKey,
            useSystemTunnel: useSystemTunnel, resolvedHosts: resolvedHosts,
            allowLan: allowLan, share: share, concurrent: concurrent);
    if (!useSystemTunnel) config = _withClashApi(config);
    config['log'] = {'level': tunnelLogLevel(verbose: verboseLogs)};
    if (bundle.installsSealedPsk) {
      // Mark this installation on the existing loopback proxy. Probe traffic
      // must use its WG peer, including when a carrier adds bypass rules.
      final tag = '$sealedProbePrefix${_generateClashApiSecret()}';
      final inbound = (config['inbounds'] as List).singleWhere((i) => i['tag'] == localMixedInboundTag);
      inbound['tag'] = tag;
      (config['route']['rules'] as List).insertAll(0, <Map<String, dynamic>>[
        {'inbound': [tag], 'ip_cidr': <String>['${EgressIpProbe.ipLiteral}/32'], 'port': 443, 'outbound': wgEndpointTag},
        {'inbound': [tag], 'domain': EgressIpProbe.hosts, 'port': 443, 'outbound': wgEndpointTag},
      ]);
    }
    return config;
  }

  /// Direct UDP WireGuard — mirrors the gateway's `client_conf` / wg-quick layout.
  static Map<String, dynamic> _buildDirectWireGuard({
    required CredentialBundle bundle,
    required String clientPrivateKey,
    bool useSystemTunnel = true,
    Map<String, String>? resolvedHosts,
    bool allowLan = false,
    TunnelShare? share,
    ConcurrentRoutePlan? concurrent,
  }) {
    final (host, port) = _splitHostPort(bundle.endpoint);
    final peerHost = _peerHost(host, resolvedHosts);
    final dnsServer = bundle.dns.isNotEmpty ? bundle.dns : '1.1.1.1';

    return {
      'dns': _dnsConfig(
        remoteServer: dnsServer,
        wgTag: wgEndpointTag,
        tunInbound: useSystemTunnel,
        bootstrapDomains: [if (host.isNotEmpty && !_isIpLiteral(host)) host],
        concurrent: concurrent,
      ),
      'inbounds': _inbounds(includeTun: useSystemTunnel, allowLan: allowLan),
      'outbounds': [
        {'type': 'direct', 'tag': 'direct'},
      ],
      'endpoints': [
        ...?concurrent?.endpointMaps(),
        {
          'type': 'wireguard',
          'tag': wgEndpointTag,
          'address': _interfacePrefixes(bundle.address),
          'private_key': clientPrivateKey,
          'mtu': 1280,
          'peers': [
            {
              'address': peerHost,
              'port': port,
              'public_key': bundle.serverPublicKey,
              if (bundle.installsSealedPsk) 'pre_shared_key': bundle.localPsk,
              'allowed_ips': ['0.0.0.0/0', '::/0'],
              'persistent_keepalive_interval': 25,
            },
          ],
        },
      ],
      'route': _route(
        finalTag: wgEndpointTag,
        wgServerHost: peerHost,
        allowLan: allowLan,
        share: share,
        concurrent: concurrent,
      ),
    };
  }

  /// Stealth carriers reuse the node-provided sing-box profile (loopback WG peer).
  static Map<String, dynamic> _buildStealth({
    required CredentialBundle bundle,
    required Transport transport,
    required String clientPrivateKey,
    bool useSystemTunnel = true,
    Map<String, String>? resolvedHosts,
    bool allowLan = false,
    TunnelShare? share,
    ConcurrentRoutePlan? concurrent,
  }) {
    final profile =
        jsonDecode(jsonEncode(bundle.singboxProfile)) as Map<String, dynamic>;
    final endpoints =
        (profile['endpoints'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    if (endpoints.isEmpty) {
      throw StateError(
        'credential bundle has no sing-box endpoints for stealth',
      );
    }
    final wg = endpoints.first;
    wg['private_key'] = clientPrivateKey;
    if (bundle.address.isNotEmpty) {
      wg['address'] = _interfacePrefixes(bundle.address);
    }
    final peers = (wg['peers'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    if (peers.isNotEmpty && bundle.serverPublicKey.isNotEmpty) {
      peers.first['public_key'] = bundle.serverPublicKey;
    }
    // A sealed peer's PSK never comes back from the node (C2); this device
    // holds it. Every carrier wraps the same WireGuard peer, so it applies to
    // VLESS+REALITY and Hysteria2 alike.
    if (bundle.installsSealedPsk) {
      if (endpoints.length != 1 || wg['type'] != 'wireguard' ||
          wg['tag'] != wgEndpointTag || peers.length != 1) {
        throw StateError('Sealed profile requires a single WireGuard peer');
      }
      peers.first['pre_shared_key'] = bundle.localPsk;
    }

    switch (transport) {
      case Transport.vlessReality:
        wg['detour'] = carrierVlessTag;
        break;
      case Transport.hysteria2:
        wg['detour'] = carrierHy2Tag;
        break;
      case Transport.wireguard:
        break;
    }

    final dnsServer = bundle.dns.isNotEmpty ? bundle.dns : '1.1.1.1';
    final profileRoute =
        (profile['route'] as Map?)?.cast<String, dynamic>() ?? const {};
    final extraRules =
        (profileRoute['rules'] as List?)?.cast<Map<String, dynamic>>() ??
        const [];

    final outbounds =
        ((profile['outbounds'] as List?)?.cast<Map<String, dynamic>>() ?? [])
            .map((o) => Map<String, dynamic>.from(o))
            .toList();
    // Node profiles ship carrier outbounds only; local bypass rules need `direct`.
    if (!outbounds.any((o) => o['tag'] == 'direct')) {
      outbounds.add({'type': 'direct', 'tag': 'direct'});
    }
    _patchStealthOutbounds(
      outbounds,
      transport,
      bundle,
      resolvedHosts: resolvedHosts,
    );

    // Dial the carrier (VLESS/Hy2) on the underlying network, not through the TUN.
    final carrierHost = _carrierBypassHost(outbounds, transport, bundle);
    final bypassHost = carrierHost == null
        ? null
        : _peerHost(carrierHost, resolvedHosts);
    // Only the carrier host is dialed on the physical network in stealth — the
    // inner WG peer is the node-local loopback, so bundle.endpoint's host never
    // needs a bootstrap resolver here.
    final bootstrapDomains = <String>{
      if (carrierHost != null &&
          carrierHost.isNotEmpty &&
          !_isIpLiteral(carrierHost))
        carrierHost,
    };

    return {
      'dns': _dnsConfig(
        remoteServer: dnsServer,
        wgTag: wgEndpointTag,
        tunInbound: useSystemTunnel,
        bootstrapDomains: bootstrapDomains.toList(),
        concurrent: concurrent,
      ),
      'inbounds': _inbounds(includeTun: useSystemTunnel, allowLan: allowLan),
      'endpoints': [...?concurrent?.endpointMaps(), ...endpoints],
      'outbounds': outbounds,
      'route': _route(
        finalTag: wgEndpointTag,
        wgServerHost: bypassHost ?? carrierHost,
        extraRules: extraRules,
        allowLan: allowLan,
        share: share,
        concurrent: concurrent,
      ),
    };
  }

  /// Ensures carrier outbounds carry REALITY/TLS params (from [bundle.vlessUri]
  /// when the cached profile is stale or incomplete).
  static void _patchStealthOutbounds(
    List<Map<String, dynamic>> outbounds,
    Transport transport,
    CredentialBundle bundle, {
    Map<String, String>? resolvedHosts,
  }) {
    for (final ob in outbounds) {
      final tag = ob['tag']?.toString() ?? '';
      if (transport == Transport.vlessReality && tag == carrierVlessTag) {
        _patchVlessFromUri(ob, bundle.vlessUri);
      }
      final server = ob['server']?.toString() ?? '';
      if (server.isNotEmpty) {
        ob['server'] = _peerHost(server, resolvedHosts);
      }
    }
  }

  static void _patchVlessFromUri(
    Map<String, dynamic> outbound,
    String vlessUri,
  ) {
    if (vlessUri.isEmpty) return;
    final m = RegExp(
      r'^vless://([^@]+)@([^:/?#]+):(\d+)\?([^#]*)',
    ).firstMatch(vlessUri);
    if (m == null) return;
    final uuid = m.group(1) ?? '';
    final host = m.group(2) ?? '';
    final port = int.tryParse(m.group(3) ?? '') ?? 443;
    final q = Uri.splitQueryString(m.group(4) ?? '');
    if (uuid.isNotEmpty) outbound['uuid'] = uuid;
    if (host.isNotEmpty) outbound['server'] = host;
    outbound['server_port'] = port;
    if (q['flow']?.isNotEmpty == true) outbound['flow'] = q['flow'];
    final tls = Map<String, dynamic>.from(
      (outbound['tls'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
    tls['enabled'] = true;
    tls['server_name'] = q['sni'] ?? tls['server_name'] ?? 'www.microsoft.com';
    tls['utls'] = {'enabled': true, 'fingerprint': q['fp'] ?? 'chrome'};
    final reality = Map<String, dynamic>.from(
      (tls['reality'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
    if (q['pbk']?.isNotEmpty == true) reality['public_key'] = q['pbk'];
    if (q['sid']?.isNotEmpty == true) reality['short_id'] = q['sid'];
    reality['enabled'] = true;
    tls['reality'] = reality;
    outbound['tls'] = tls;
  }

  static String? _carrierBypassHost(
    List<Map<String, dynamic>> outbounds,
    Transport transport,
    CredentialBundle bundle,
  ) {
    final tag = switch (transport) {
      Transport.vlessReality => carrierVlessTag,
      Transport.hysteria2 => carrierHy2Tag,
      Transport.wireguard => null,
    };
    if (tag != null) {
      for (final ob in outbounds) {
        if (ob['tag'] == tag) {
          final host = ob['server']?.toString() ?? '';
          if (host.isNotEmpty) return host;
        }
      }
    }
    final (host, _) = _splitHostPort(bundle.endpoint);
    return host.isNotEmpty ? host : null;
  }

  // NOTE: the pinned sing-box (v1.11.15) rejects unknown DNS fields at config
  // decode — validate additions with `bin/sing-box/<os>/sing-box check` first.
  static Map<String, dynamic> _dnsConfig({
    required String remoteServer,
    required String wgTag,
    required bool tunInbound,
    List<String> bootstrapDomains = const [],
    ConcurrentRoutePlan? concurrent,
  }) {
    // Native TUN: bootstrap resolver on the underlying network so peer
    // hostnames can be resolved before the WireGuard endpoint is up.
    final servers = <Map<String, dynamic>>[
      {'tag': 'dns-direct', 'address': dnsBootstrapServer, 'detour': 'direct'},
      {'tag': 'dns-remote', 'address': remoteServer, 'detour': wgTag},
    ];
    final privateServer = concurrent?.privateDnsServer();
    final privateRule = concurrent?.privateDnsRule();
    final rules = <Map<String, dynamic>>[
      ?privateRule,
      for (final domain in bootstrapDomains)
        if (domain.isNotEmpty)
          {
            'domain': [domain],
            'server': 'dns-direct',
          },
    ];
    return {
      'servers': [
        ...servers,
        ?privateServer,
      ],
      if (rules.isNotEmpty) 'rules': rules,
      'final': 'dns-remote',
      'strategy': 'prefer_ipv4',
    };
  }

  static List<Map<String, dynamic>> _inbounds({
    required bool includeTun,
    bool allowLan = false,
  }) {
    final inbounds = <Map<String, dynamic>>[];
    if (includeTun) {
      inbounds.add({
        'type': 'tun',
        'tag': 'tun-in',
        'address': [tunAddress],
        'auto_route': true,
        'strict_route': true,
        // Native code turns these into excluded routes (Android 13+
        // excludeRoute, Apple excludedRoutes); older Android gets the full
        // route set with them already subtracted (inet4/6RouteRange).
        if (allowLan) 'route_exclude_address': lanExcludeAddresses,
        'stack': 'gvisor',
        'sniff': true,
      });
    }
    inbounds.add(_mixedInbound(systemTunnel: includeTun));
    return inbounds;
  }

  /// The loopback mixed inbound. With the system tunnel it takes this
  /// install's port and requires its credentials ([LocalProxyAccess]); the
  /// desktop proxy port stays fixed and open for the system proxy.
  static Map<String, dynamic> _mixedInbound({required bool systemTunnel}) {
    return {
      'type': 'mixed',
      'tag': localMixedInboundTag,
      'listen': localProxyHost,
      'listen_port': localProxyListenPort(systemTunnel: systemTunnel),
      if (systemTunnel) 'users': [LocalProxyAccess.current.user],
      'sniff': true,
    };
  }

  /// WireGuard interface addresses as sing-box prefixes. Nodes send a wg-quick
  /// `Address` list (`"100.64.0.8/32, fd00:64:64::8/128"`) or a bare address.
  static List<String> _interfacePrefixes(String address) => [
    for (final a in address.split(','))
      if (a.trim().isNotEmpty)
        a.contains('/')
            ? a.trim()
            : '${a.trim()}/${a.contains(':') ? 128 : 32}',
  ];

  /// sing-box `ip_cidr` rules require literal IPs; hostnames must use `domain`.
  static bool _isIpLiteral(String host) {
    if (host.contains(':')) {
      // IPv6 — reject zone id and bracketed forms.
      final h = host.replaceAll(RegExp(r'^\[|\]$'), '');
      return RegExp(r'^[0-9a-fA-F:.]+$').hasMatch(h);
    }
    final parts = host.split('.');
    if (parts.length != 4) return false;
    return parts.every((p) {
      final n = int.tryParse(p);
      return n != null && n >= 0 && n <= 255;
    });
  }

  static Map<String, dynamic> _directBypassRule(String host) {
    if (_isIpLiteral(host)) {
      final cidr = host.contains(':') ? '$host/128' : '$host/32';
      return {
        'ip_cidr': [cidr],
        'outbound': 'direct',
      };
    }
    return {
      'domain': [host],
      'outbound': 'direct',
    };
  }

  /// Local rules before [final], in order:
  ///
  /// 1. Handshake bypass for a non-loopback [wgServerHost] (unchanged).
  /// 2. At most one [share]: inbound [wgEndpointTag], that peer's
  ///    `source_ip_cidr`, that destination port, outbound `direct`.
  /// 3. Reject every other packet that entered on [wgEndpointTag].
  /// 4. DNS capture, then `127.0.0.0/8` direct, then Allow LAN direct.
  ///
  /// DNS capture stays ahead of the loopback and LAN directs so queries to
  /// [tunDnsAddress] reach sing-box locally (`hijack-dns`). The reject stays
  /// ahead of those directs so tunnel ingress cannot use them. With
  /// [allowLan], private destinations that still reach sing-box from this
  /// device leave on the physical network instead of the exit node.
  static List<Map<String, dynamic>> _localRouteRules({
    String? wgServerHost,
    bool allowLan = false,
    TunnelShare? share,
    ConcurrentRoutePlan? concurrent,
  }) {
    final rules = <Map<String, dynamic>>[
      if (share != null)
        {
          'inbound': [wgEndpointTag],
          'source_ip_cidr': [share.peerCidr],
          'port': [share.port],
          'outbound': 'direct',
        },
      {
        'inbound': [wgEndpointTag],
        'action': 'reject',
      },
      {'protocol': 'dns', 'action': 'hijack-dns'},
      ...?concurrent?.pinnedRouteRules(),
      {
        'ip_cidr': ['127.0.0.0/8'],
        'outbound': 'direct',
      },
      if (allowLan) {'ip_is_private': true, 'outbound': 'direct'},
    ];
    if (wgServerHost != null &&
        wgServerHost.isNotEmpty &&
        wgServerHost != '127.0.0.1') {
      rules.insert(0, _directBypassRule(wgServerHost));
    }
    return rules;
  }

  static Map<String, dynamic> _route({
    required String finalTag,
    String? wgServerHost,
    List<Map<String, dynamic>> extraRules = const [],
    bool allowLan = false,
    TunnelShare? share,
    ConcurrentRoutePlan? concurrent,
  }) => {
    'rules': [
      ..._localRouteRules(
        wgServerHost: wgServerHost,
        allowLan: allowLan,
        share: share,
        concurrent: concurrent,
      ),
      ...extraRules,
    ],
    'final': finalTag,
    'auto_detect_interface': true,
  };

  /// IPv4 [range] minus the network of [hole] (both CIDR), as the fewest
  /// prefixes, in address order. Returns [range] unchanged when they do not
  /// overlap and nothing when [hole] covers it.
  static List<String> _ipv4RangeWithout(String range, String hole) {
    (int, int) parse(String cidr) {
      final [ip, bits] = cidr.split('/');
      final value = ip
          .split('.')
          .fold(0, (acc, octet) => (acc << 8) | int.parse(octet));
      final len = int.parse(bits);
      final mask = len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF;
      return (value & mask, len);
    }

    String format(int value, int len) =>
        '${[for (var s = 24; s >= 0; s -= 8) (value >> s) & 0xFF].join('.')}/$len';

    final (holeBase, holeLen) = parse(hole);
    List<String> split(int base, int len) {
      final size = 1 << (32 - len);
      final holeSize = 1 << (32 - holeLen);
      // Disjoint: keep the whole prefix.
      if (holeBase + holeSize <= base || base + size <= holeBase) {
        return [format(base, len)];
      }
      // The hole covers this prefix entirely.
      if (holeLen <= len) return const [];
      final half = size >> 1;
      return [...split(base, len + 1), ...split(base + half, len + 1)];
    }

    final (base, len) = parse(range);
    return split(base, len);
  }

  static (String, int) _splitHostPort(String hostPort) {
    // Bracketed IPv6 with port: [2001:db8::1]:51820
    final v6 = RegExp(r'^\[([^\]]+)\]:(\d+)$').firstMatch(hostPort);
    if (v6 != null) {
      return (v6.group(1)!, int.tryParse(v6.group(2)!) ?? 51820);
    }
    if (hostPort.startsWith('[') && hostPort.endsWith(']')) {
      return (hostPort.substring(1, hostPort.length - 1), 51820);
    }
    // Bare IPv6 (multiple colons, no brackets) has no port to split off —
    // lastIndexOf(':') would otherwise truncate the address.
    if (hostPort.indexOf(':') != hostPort.lastIndexOf(':')) {
      return (hostPort, 51820);
    }
    final i = hostPort.lastIndexOf(':');
    if (i < 0) return (hostPort, 51820);
    final host = hostPort.substring(0, i);
    final port = int.tryParse(hostPort.substring(i + 1)) ?? 51820;
    return (host, port);
  }

  /// Blocks all traffic when the VPN tunnel drops unexpectedly.
  ///
  /// Desktop (proxy-only) uses the local mixed inbound so the system proxy is
  /// pointed at a dead end; mobile uses the TUN to block system-wide.
  ///
  /// With [allowLan] the TUN keeps [lanExcludeAddresses] off its routes, as the
  /// connected tunnel does: LAN destinations never cross the internet, so a
  /// dropped tunnel exposes nothing that "Allow LAN access" did not already
  /// send outside it. Everything that does reach sing-box is still blocked.
  ///
  /// [gatewayHost] on [gatewayPort] is the one exception on mobile: the
  /// app's connections to the Erebrus gateway, and the lookup of its name
  /// through [dnsBootstrapServer], leave on the physical network. The app can
  /// then provision a node and swap the tunnel in without lifting the block.
  /// A connection is matched by its TLS server name and then dialled to that
  /// name, never to the address it was opened to, so naming the gateway
  /// reaches nothing else. Every other lookup is refused and every other
  /// connection blocked.
  static Map<String, dynamic> killSwitchBlockConfig({
    bool allowLan = false,
    String? gatewayHost,
    int gatewayPort = 443,
  }) {
    if (PlatformCapabilities.usesDesktopVpnRunner) {
      return _withClashApi({
        'log': {'level': 'warn'},
        'inbounds': [
          {
            'type': 'mixed',
            'tag': localMixedInboundTag,
            'listen': localProxyHost,
            'listen_port': localProxyPort,
            'sniff': true,
          },
        ],
        'outbounds': [
          {'type': 'block', 'tag': 'block'},
        ],
        'route': {'final': 'block', 'auto_detect_interface': true},
      });
    }

    final gateway = gatewayHost?.trim() ?? '';
    final reachGateway = gateway.isNotEmpty;
    final lookUpGateway = reachGateway && !_isIpLiteral(gateway);
    return {
      'log': {'level': 'warn'},
      if (lookUpGateway)
        'dns': {
          'servers': [
            {
              'tag': 'dns-direct',
              'address': dnsBootstrapServer,
              'detour': 'direct',
            },
            {'tag': 'dns-refused', 'address': 'rcode://refused'},
          ],
          'rules': [
            {
              'domain': [gateway],
              'server': 'dns-direct',
            },
          ],
          'final': 'dns-refused',
          'strategy': 'ipv4_only',
        },
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'address': [tunAddress],
          'auto_route': true,
          'strict_route': true,
          if (allowLan) 'route_exclude_address': lanExcludeAddresses,
          'stack': 'gvisor',
          // The gateway rule matches the TLS server name, and the direct
          // outbound dials that name rather than the address asked for.
          if (lookUpGateway) ...{
            'sniff': true,
            'sniff_override_destination': true,
          },
        },
        _mixedInbound(systemTunnel: true),
      ],
      'outbounds': [
        {'type': 'block', 'tag': 'block'},
        if (reachGateway) {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {
        if (reachGateway)
          'rules': [
            if (lookUpGateway) {'protocol': 'dns', 'action': 'hijack-dns'},
            {
              if (lookUpGateway)
                'domain': [gateway]
              else
                'ip_cidr': [
                  gateway.contains(':') ? '$gateway/128' : '$gateway/32',
                ],
              'port': [gatewayPort],
              'outbound': 'direct',
            },
          ],
        'final': 'block',
        'auto_detect_interface': true,
      },
    };
  }
}
