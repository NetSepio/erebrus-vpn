import 'private_network_flag.dart';

/// In-memory route ownership for one device.
///
/// Several private networks may be attached, and at most one Internet default
/// exit. A private prefix belongs to exactly one network; overlapping CIDRs
/// are rejected. Disconnecting one network leaves every other network's
/// prefixes and the Internet exit in place.
///
/// Not on the VPN connect path. Updates throw while the private-network flag
/// is off, which is the default.
class NetworkRouteOwnership {
  NetworkRouteOwnership({bool Function()? enabled})
    : _enabled = enabled ?? (() => privateNetworksEnabled());

  final bool Function() _enabled;
  final Map<String, List<_Ipv4Prefix>> _prefixes = {};
  String? _internetExitId;

  /// Set only by [setInternetExit]. Null when this device has no default exit.
  String? get internetExitId => _internetExitId;

  /// Private networks that currently own at least one prefix, sorted by id.
  List<String> get networkIds {
    final ids = _prefixes.keys.toList()..sort();
    return List.unmodifiable(ids);
  }

  /// Canonical prefixes owned by [networkId], or empty when it owns none.
  List<String> prefixesOf(String networkId) {
    final owned = _prefixes[networkId.trim()];
    if (owned == null) return const [];
    return List.unmodifiable([for (final prefix in owned) prefix.text]);
  }

  /// Adds [prefixes] to [networkId]. Rejects any CIDR that overlaps a prefix
  /// already owned, including one owned by [networkId], and leaves this table
  /// unchanged when it rejects.
  void attachPrivateNetwork({
    required String networkId,
    required List<String> prefixes,
  }) {
    _requireEnabled();
    final id = _requiredId(networkId, 'Network id is empty');
    if (prefixes.isEmpty) {
      throw const RouteOwnershipException('A private network needs a prefix');
    }
    final incoming = <_Ipv4Prefix>[];
    for (final raw in prefixes) {
      final prefix = _Ipv4Prefix.parse(raw);
      for (final earlier in incoming) {
        if (earlier == prefix) continue;
        if (earlier.overlaps(prefix)) {
          throw RouteOwnershipException(
            'Overlapping CIDRs are rejected: ${prefix.text} and ${earlier.text}',
          );
        }
      }
      if (!incoming.contains(prefix)) incoming.add(prefix);
    }
    for (final entry in _prefixes.entries) {
      for (final existing in entry.value) {
        for (final prefix in incoming) {
          if (entry.key == id && existing == prefix) continue;
          if (existing.overlaps(prefix)) {
            throw RouteOwnershipException(
              'Overlapping CIDRs are rejected: ${prefix.text} and ${existing.text}',
            );
          }
        }
      }
    }
    final next = [..._prefixes[id] ?? const <_Ipv4Prefix>[]];
    for (final prefix in incoming) {
      if (!next.contains(prefix)) next.add(prefix);
    }
    next.sort((a, b) => a.text.compareTo(b.text));
    _prefixes[id] = next;
  }

  /// Holds the single Internet default exit. A second distinct id is rejected.
  void setInternetExit(String exitId) {
    _requireEnabled();
    final id = _requiredId(exitId, 'Internet exit id is empty');
    final current = _internetExitId;
    if (current != null && current != id) {
      throw const RouteOwnershipException(
        'A device has at most one Internet default exit',
      );
    }
    _internetExitId = id;
  }

  /// Drops [networkId]'s prefixes only. The Internet exit and every other
  /// network stay as they were. An unknown id removes nothing.
  void disconnectNetwork(String networkId) {
    _requireEnabled();
    final id = _requiredId(networkId, 'Network id is empty');
    _prefixes.remove(id);
  }

  /// Drops the Internet exit only. Private prefixes stay.
  void disconnectInternetExit() {
    _requireEnabled();
    _internetExitId = null;
  }

  void _requireEnabled() {
    if (_enabled()) return;
    throw const RouteOwnershipException('Private networks are off');
  }

  String _requiredId(String raw, String emptyMessage) {
    final id = raw.trim();
    if (id.isEmpty) throw RouteOwnershipException(emptyMessage);
    return id;
  }
}

class RouteOwnershipException implements Exception {
  const RouteOwnershipException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// IPv4 prefix. Host bits are masked, so `10.0.1.5/24` is `10.0.1.0/24`.
class _Ipv4Prefix {
  const _Ipv4Prefix._({
    required this.network,
    required this.length,
    required this.text,
  });

  final int network;
  final int length;
  final String text;

  static final RegExp _octet = RegExp(r'^\d{1,3}$');
  static final RegExp _lengthText = RegExp(r'^\d{1,2}$');

  factory _Ipv4Prefix.parse(String raw) {
    final text = raw.trim();
    if (text.contains(':') || RegExp(r'\s').hasMatch(text)) {
      throw RouteOwnershipException('Invalid private prefix: $raw');
    }
    final parts = text.split('/');
    if (parts.length != 2) {
      throw RouteOwnershipException('Invalid private prefix: $raw');
    }
    final lengthText = parts[1];
    final length = int.tryParse(lengthText);
    if (length == null || !_lengthText.hasMatch(lengthText) || length > 32) {
      throw RouteOwnershipException('Invalid private prefix: $raw');
    }
    if (length == 0) {
      throw const RouteOwnershipException(
        'A private prefix cannot be the Internet default exit',
      );
    }
    final octets = parts[0].split('.');
    if (octets.length != 4) {
      throw RouteOwnershipException('Invalid private prefix: $raw');
    }
    var value = 0;
    for (final part in octets) {
      if (!_octet.hasMatch(part)) {
        throw RouteOwnershipException('Invalid private prefix: $raw');
      }
      final octet = int.parse(part);
      if (octet > 255) {
        throw RouteOwnershipException('Invalid private prefix: $raw');
      }
      value = (value << 8) | octet;
    }
    final mask = _ipv4Mask(length);
    final network = value & mask;
    return _Ipv4Prefix._(
      network: network,
      length: length,
      text: _formatIpv4(network, length),
    );
  }

  bool overlaps(_Ipv4Prefix other) {
    final common = length < other.length ? length : other.length;
    final bits = _ipv4Mask(common);
    return (network & bits) == (other.network & bits);
  }

  @override
  bool operator ==(Object other) =>
      other is _Ipv4Prefix &&
      other.network == network &&
      other.length == length;

  @override
  int get hashCode => Object.hash(network, length);
}

int _ipv4Mask(int length) {
  if (length <= 0) return 0;
  if (length >= 32) return 0xFFFFFFFF;
  return (0xFFFFFFFF << (32 - length)) & 0xFFFFFFFF;
}

String _formatIpv4(int value, int length) {
  final octets = <int>[
    (value >> 24) & 0xFF,
    (value >> 16) & 0xFF,
    (value >> 8) & 0xFF,
    value & 0xFF,
  ];
  return '${octets.join('.')}/$length';
}
