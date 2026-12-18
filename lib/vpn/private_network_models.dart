/// DNS suffix for a private-network service. The full name is
/// `{service}.{network}.erebrus.internal`.
const String kPrivateNetworkDnsSuffix = 'erebrus.internal';

/// Path copy for a private service. Not a direct or relay claim.
const String kPrivateNetworkPathText = 'Via private node';

const String kPrivateServiceNameUnavailable = 'Name unavailable';

final RegExp _dnsLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);

/// One DNS label, or null when [raw] is empty, dotted, or loopback.
String? privateDnsLabel(String raw) {
  var label = raw.trim().toLowerCase();
  if (label.endsWith('.')) label = label.substring(0, label.length - 1);
  if (label.isEmpty || isLoopbackAddress(label)) return null;
  if (!_dnsLabelPattern.hasMatch(label)) return null;
  return label;
}

/// `{service}.{network}.erebrus.internal`, or null when either label is unusable.
String? formatPrivateServiceDnsName({
  required String serviceLabel,
  required String networkLabel,
}) {
  final service = privateDnsLabel(serviceLabel);
  final network = privateDnsLabel(networkLabel);
  if (service == null || network == null) return null;
  return '$service.$network.$kPrivateNetworkDnsSuffix';
}

/// The address shown for a remote service. Always the internal DNS name.
/// [advertised] is never shown, including when it is `127.0.0.1`.
String privateServiceDisplayAddress({
  required String serviceLabel,
  required String networkLabel,
  String? advertised,
}) {
  final dns = formatPrivateServiceDnsName(
    serviceLabel: serviceLabel,
    networkLabel: networkLabel,
  );
  if (dns != null) return dns;
  // A missing name is not replaced with the advertised address.
  if (advertised != null) return kPrivateServiceNameUnavailable;
  return kPrivateServiceNameUnavailable;
}

bool isLoopbackAddress(String value) {
  final host = value.trim().toLowerCase().split('/').first;
  return host == '127.0.0.1' ||
      host == '::1' ||
      host == 'localhost' ||
      host.startsWith('127.') ||
      host.startsWith('::1%') ||
      host.startsWith('[::1]');
}

/// A tunnel or network address, hidden when it is loopback.
String? displayTunnelAddress(String? address) {
  if (address == null) return null;
  final value = address.trim();
  if (value.isEmpty || isLoopbackAddress(value)) return null;
  return value;
}

const Set<String> kPrivateGrantApplyStatuses = {
  'saved',
  'pending',
  'applied',
  'error',
};

/// Apply status only when the payload names one of [kPrivateGrantApplyStatuses].
/// A node `online` value is not an apply status and is not service health.
String? readGrantApplyStatus(Map<String, dynamic> json) {
  final apply = json['apply'];
  final candidates = <Object?>[
    json['apply_status'],
    if (apply is Map) apply['status'],
    json['status'],
  ];
  for (final candidate in candidates) {
    final status = candidate?.toString().trim().toLowerCase() ?? '';
    if (kPrivateGrantApplyStatuses.contains(status)) return status;
  }
  return null;
}

/// One private network from `GET /api/v2/orgs/{orgId}/networks`.
class PrivateNetwork {
  const PrivateNetwork({
    required this.orgId,
    required this.id,
    required this.name,
    required this.dnsLabel,
    required this.nodePeerId,
    required this.cidrV4,
    required this.status,
    required this.policyVersion,
    required this.members,
    required this.services,
    required this.grants,
  });

  final String orgId;
  final String id;
  final String name;
  final String dnsLabel;
  final String nodePeerId;
  final String cidrV4;

  /// Gateway record status. Not evidence that a service works.
  final String status;
  final int? policyVersion;
  final List<PrivateNetworkMember> members;
  final List<PrivateNetworkService> services;
  final List<PrivateNetworkGrant> grants;

  String? get displayCidr => displayTunnelAddress(cidrV4);

  factory PrivateNetwork.fromJson(
    Map<String, dynamic> json, {
    required String orgId,
  }) {
    return PrivateNetwork(
      orgId: _text(json['org_id']).isEmpty ? orgId : _text(json['org_id']),
      id: _text(json['id']),
      name: _text(json['name']),
      dnsLabel: _text(json['dns_label']),
      nodePeerId: _text(json['node_peer_id']),
      cidrV4: _text(json['cidr_v4']),
      status: _text(json['status']),
      policyVersion: _int(json['policy_version']),
      members: [
        for (final item in _maps(json['members']))
          PrivateNetworkMember.fromJson(item),
      ].where((member) => member.id.isNotEmpty).toList(),
      services: [
        for (final item in _maps(json['services']))
          PrivateNetworkService.fromJson(item),
      ].where((service) => service.id.isNotEmpty).toList(),
      grants: [
        for (final item in _maps(json['grants']))
          PrivateNetworkGrant.fromJson(item),
      ],
    );
  }

  static List<PrivateNetwork> parseList(
    dynamic decoded, {
    required String orgId,
  }) {
    final list = decoded is List
        ? decoded
        : (decoded is Map ? decoded['networks'] : null);
    if (list is! List) return const [];
    return [
      for (final item in list)
        if (item is Map)
          PrivateNetwork.fromJson(
            Map<String, dynamic>.from(item),
            orgId: orgId,
          ),
    ].where((network) => network.id.isNotEmpty).toList();
  }

  static PrivateNetwork parseOne(dynamic decoded, {required String orgId}) {
    if (decoded is Map && decoded['network'] is Map) {
      return PrivateNetwork.fromJson(
        Map<String, dynamic>.from(decoded['network'] as Map),
        orgId: orgId,
      );
    }
    if (decoded is Map) {
      return PrivateNetwork.fromJson(
        Map<String, dynamic>.from(decoded),
        orgId: orgId,
      );
    }
    throw const FormatException('Unexpected private network response');
  }
}

class PrivateNetworkMember {
  const PrivateNetworkMember({
    required this.id,
    required this.displayName,
    required this.dnsLabel,
    required this.principalType,
    required this.tunnelAddress,
    required this.state,
  });

  final String id;
  final String displayName;
  final String dnsLabel;
  final String principalType;
  final String tunnelAddress;
  final String state;

  String? get displayTunnel => displayTunnelAddress(tunnelAddress);

  factory PrivateNetworkMember.fromJson(Map<String, dynamic> json) {
    return PrivateNetworkMember(
      id: _text(json['id']),
      displayName: _text(json['display_name']),
      dnsLabel: _text(json['dns_label']),
      principalType: _text(json['principal_type']),
      tunnelAddress: _text(json['tunnel_address']),
      state: _text(json['state']),
    );
  }
}

class PrivateNetworkService {
  const PrivateNetworkService({
    required this.id,
    required this.name,
    required this.dnsLabel,
    required this.protocol,
    required this.port,
    required this.visibility,
  });

  final String id;
  final String name;
  final String dnsLabel;
  final String protocol;
  final int? port;
  final String visibility;

  /// Remote address is the DNS name for [networkLabel]. Never an IP literal.
  String displayAddress(String networkLabel) => privateServiceDisplayAddress(
    serviceLabel: dnsLabel,
    networkLabel: networkLabel,
  );

  factory PrivateNetworkService.fromJson(Map<String, dynamic> json) {
    return PrivateNetworkService(
      id: _text(json['id']),
      name: _text(json['name']),
      dnsLabel: _text(json['dns_label']),
      protocol: _text(json['protocol']),
      port: _int(json['port']),
      visibility: _text(json['visibility']),
    );
  }
}

class PrivateNetworkGrant {
  const PrivateNetworkGrant({
    required this.id,
    required this.serviceId,
    required this.memberId,
    required this.applyStatus,
  });

  final String id;
  final String? serviceId;
  final String? memberId;

  /// `saved`, `pending`, `applied`, or `error` when the payload says so.
  final String? applyStatus;

  factory PrivateNetworkGrant.fromJson(Map<String, dynamic> json) {
    final service = _optional(json['service_id'] ?? json['serviceId']);
    final member = _optional(
      json['member_id'] ?? json['memberId'] ?? json['principal_id'],
    );
    return PrivateNetworkGrant(
      id: _text(json['id']),
      serviceId: service,
      memberId: member,
      applyStatus: readGrantApplyStatus(json),
    );
  }
}

/// Apply status for [serviceId], if a grant carries one. Null is not "online".
String? grantApplyStatusForService(PrivateNetwork network, String serviceId) {
  String? status;
  for (final grant in network.grants) {
    if (grant.serviceId != serviceId) continue;
    if (grant.applyStatus != null) status = grant.applyStatus;
  }
  return status;
}

String _text(Object? value) => (value ?? '').toString().trim();

String? _optional(Object? value) {
  final text = _text(value);
  return text.isEmpty ? null : text;
}

int? _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(_text(value));
}

List<Map<String, dynamic>> _maps(Object? value) {
  if (value is! List) return const [];
  return [
    for (final item in value)
      if (item is Map) Map<String, dynamic>.from(item),
  ];
}
