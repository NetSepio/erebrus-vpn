/// S4 feasibility result for sing-box 1.11.15.
///
/// The pinned engine writes WireGuard peers once when the endpoint starts.
/// [add], [remove], and [update] return an error. They do not restart the
/// tunnel and they do not change a running peer list.
///
/// See `docs/adaptive-networking/s4-peer-manager-feasibility.md`.
class WireGuardPeerManager {
  const WireGuardPeerManager();

  DynamicPeerError add({required String publicKey}) => _refuse(publicKey);

  DynamicPeerError remove({required String publicKey}) => _refuse(publicKey);

  DynamicPeerError update({required String publicKey}) => _refuse(publicKey);

  DynamicPeerError _refuse(String publicKey) {
    return DynamicPeerError(
      DynamicPeerError.onSingBox1115,
      publicKey: publicKey,
    );
  }
}

/// Returned by [WireGuardPeerManager]. The peer was not changed.
class DynamicPeerError implements Exception {
  const DynamicPeerError(this.message, {required this.publicKey});

  static const String onSingBox1115 =
      'Dynamic peers are unsupported on sing-box 1.11.15';

  final String message;
  final String publicKey;

  @override
  String toString() => message;
}
