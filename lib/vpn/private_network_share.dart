import 'vpn_models.dart';

/// One peer CIDR and one port. Sharing stays off until this returns a share.
class PrivateNetworkShareException implements Exception {
  const PrivateNetworkShareException(this.message);
  final String message;

  @override
  String toString() => message;
}

final RegExp _onePeerCidr = RegExp(
  r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$',
);

/// Builds the existing [TunnelShare] when [enabled] and the fields are one
/// peer plus one port. A disabled flag returns null and does not share.
TunnelShare? buildExplicitTunnelShare({
  required bool enabled,
  required String peerCidr,
  required String portText,
}) {
  if (!enabled) return null;
  final cidr = peerCidr.trim();
  final rawPort = portText.trim();
  if (rawPort.contains(',') ||
      rawPort.contains('-') ||
      rawPort.contains(' ') ||
      cidr.contains(',') ||
      cidr.contains(' ') ||
      cidr.contains('-')) {
    throw const PrivateNetworkShareException(
      'Share is one peer CIDR and one port',
    );
  }
  final port = int.tryParse(rawPort);
  if (!_isOnePeerCidr(cidr) || port == null || port < 1 || port > 65535) {
    throw const PrivateNetworkShareException(
      'Share is one peer CIDR and one port',
    );
  }
  return TunnelShare(peerCidr: cidr, port: port);
}

bool _isOnePeerCidr(String cidr) {
  final match = _onePeerCidr.firstMatch(cidr);
  if (match == null) return false;
  final octets = <int>[for (var i = 1; i <= 4; i++) int.parse(match.group(i)!)];
  if (octets.any((octet) => octet > 255)) return false;
  final prefix = int.parse(match.group(5)!);
  if (prefix > 32) return false;
  // Loopback is not a remote peer on the tunnel.
  if (octets[0] == 127) return false;
  return true;
}
