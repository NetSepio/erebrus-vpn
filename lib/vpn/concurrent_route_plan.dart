import 'network_route_ownership.dart';

/// One private network's own tunnel on the single device TUN.
///
/// [clientPrivateKey] stays in the local config. It is not a relay field.
class PrivateTunnelSpec {
  const PrivateTunnelSpec({
    required this.networkId,
    required this.prefixes,
    required this.peerPublicKey,
    required this.endpointHost,
    required this.endpointPort,
    required this.clientPrivateKey,
    required this.address,
    this.preSharedKey,
    this.tag,
    this.dnsAddress,
  });

  final String networkId;
  final List<String> prefixes;
  final String peerPublicKey;
  final String endpointHost;
  final int endpointPort;
  final String clientPrivateKey;
  final String address;
  final String? preSharedKey;
  final String? tag;

  /// Resolver reached through this tunnel. Absent means private names are
  /// refused instead of being sent to the public resolver.
  final String? dnsAddress;

  PrivateTunnelSpec withTag(String tag) => PrivateTunnelSpec(
    networkId: networkId,
    prefixes: prefixes,
    peerPublicKey: peerPublicKey,
    endpointHost: endpointHost,
    endpointPort: endpointPort,
    clientPrivateKey: clientPrivateKey,
    address: address,
    preSharedKey: preSharedKey,
    tag: tag,
    dnsAddress: dnsAddress,
  );
}

/// Route decisions for one connect. Null from [planFromOwnership] means the
/// public VPN config must stay as it is.
class ConcurrentRoutePlan {
  const ConcurrentRoutePlan({
    required this.internetExitId,
    required this.tunnels,
    required this.rejectedPrefixes,
    this.privateDnsSuffixes = const ['erebrus.internal'],
  });

  final String? internetExitId;
  final List<PrivateTunnelSpec> tunnels;
  final List<String> rejectedPrefixes;
  final List<String> privateDnsSuffixes;

  bool get affectsConfig =>
      tunnels.isNotEmpty || rejectedPrefixes.isNotEmpty;

  /// Destination rules. They are inserted after the tunnel-ingress reject and
  /// before loopback and Allow LAN, so a private prefix is not sent direct.
  List<Map<String, dynamic>> pinnedRouteRules() {
    final rules = <Map<String, dynamic>>[];
    for (final tunnel in tunnels) {
      rules.add({
        'ip_cidr': tunnel.prefixes,
        'outbound': tunnel.tag,
      });
    }
    if (rejectedPrefixes.isNotEmpty) {
      rules.add({'ip_cidr': rejectedPrefixes, 'action': 'reject'});
    }
    if (privateDnsSuffixes.isNotEmpty) {
      final outbound = tunnels.isEmpty ? null : tunnels.first.tag;
      final suffixRule = <String, dynamic>{
        'domain_suffix': [
          for (final suffix in privateDnsSuffixes) '.$suffix',
        ],
      };
      if (outbound == null) {
        suffixRule['action'] = 'reject';
      } else {
        suffixRule['outbound'] = outbound;
      }
      rules.add(suffixRule);
    }
    return rules;
  }

  List<Map<String, dynamic>> endpointMaps() => [
    for (final tunnel in tunnels)
      {
        'type': 'wireguard',
        'tag': tunnel.tag,
        'address': [tunnel.address],
        'private_key': tunnel.clientPrivateKey,
        'mtu': 1280,
        'peers': [
          {
            'address': tunnel.endpointHost,
            'port': tunnel.endpointPort,
            'public_key': tunnel.peerPublicKey,
            if (tunnel.preSharedKey != null && tunnel.preSharedKey!.isNotEmpty)
              'pre_shared_key': tunnel.preSharedKey,
            'allowed_ips': tunnel.prefixes,
            'persistent_keepalive_interval': 25,
          },
        ],
      },
  ];

  /// DNS rule for the private suffix. A tunnel with [PrivateTunnelSpec.dnsAddress]
  /// is asked. Otherwise the name is rejected and is not sent to dns-direct.
  Map<String, dynamic>? privateDnsRule() {
    if (privateDnsSuffixes.isEmpty) return null;
    final suffixes = [
      for (final suffix in privateDnsSuffixes) '.$suffix',
    ];
    for (final tunnel in tunnels) {
      final address = tunnel.dnsAddress;
      if (address == null || address.isEmpty) continue;
      return {'domain_suffix': suffixes, 'server': 'dns-${tunnel.tag}'};
    }
    return {'domain_suffix': suffixes, 'action': 'reject'};
  }

  Map<String, dynamic>? privateDnsServer() {
    for (final tunnel in tunnels) {
      final address = tunnel.dnsAddress;
      if (address == null || address.isEmpty) continue;
      return {
        'tag': 'dns-${tunnel.tag}',
        'address': address,
        'detour': tunnel.tag,
      };
    }
    return null;
  }
}

const _reservedTags = {'wg-out', 'direct', 'reject', 'dns-direct', 'dns-remote'};

/// Builds a plan from ownership. Returns null when private networks are off
/// or no private prefix is attached, so a normal VPN connect is unchanged.
/// A prefix with no usable tunnel spec is rejected, not given to the Internet
/// exit. Overlaps are already rejected by [NetworkRouteOwnership].
ConcurrentRoutePlan? planFromOwnership({
  required NetworkRouteOwnership ownership,
  required bool enabled,
  required List<PrivateTunnelSpec> specs,
}) {
  if (!enabled) return null;
  final ids = ownership.networkIds;
  if (ids.isEmpty) return null;
  final used = <String>{};
  final tunnels = <PrivateTunnelSpec>[];
  final rejected = <String>[];
  for (final id in ids) {
    final prefixes = ownership.prefixesOf(id);
    PrivateTunnelSpec? spec;
    for (final candidate in specs) {
      if (candidate.networkId == id) spec = candidate;
    }
    if (spec == null || !_specUsable(spec, prefixes)) {
      rejected.addAll(prefixes);
      continue;
    }
    final tag = _acceptTag(spec.tag, id, used);
    if (tag == null) {
      rejected.addAll(prefixes);
      continue;
    }
    used.add(tag);
    tunnels.add(spec.withTag(tag));
  }
  return ConcurrentRoutePlan(
    internetExitId: ownership.internetExitId,
    tunnels: tunnels,
    rejectedPrefixes: rejected,
  );
}

bool _specUsable(PrivateTunnelSpec spec, List<String> owned) {
  if (spec.clientPrivateKey.trim().isEmpty) return false;
  if (spec.peerPublicKey.trim().isEmpty) return false;
  if (spec.endpointHost.trim().isEmpty || spec.endpointPort <= 0) return false;
  if (spec.address.trim().isEmpty) return false;
  final left = [...spec.prefixes]..sort();
  final right = [...owned]..sort();
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

String? _acceptTag(String? requested, String networkId, Set<String> used) {
  final raw = (requested == null || requested.trim().isEmpty)
      ? 'pn-$networkId'
      : requested.trim();
  final tag = raw.toLowerCase();
  if (tag.length > 32 || !RegExp(r'^[a-z0-9-]+$').hasMatch(tag)) return null;
  if (_reservedTags.contains(tag) || used.contains(tag)) return null;
  return tag;
}
