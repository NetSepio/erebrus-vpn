import 'vpn_models.dart';

/// Compile-time opt-in: `--dart-define=EREBRUS_ADAPTIVE_AUTO=true`.
///
/// Off by default. Auto then keeps the existing carrier order.
const String kAdaptiveAutoFlagName = 'EREBRUS_ADAPTIVE_AUTO';

const bool kAdaptiveAutoCompileFlag = bool.fromEnvironment(
  kAdaptiveAutoFlagName,
  defaultValue: false,
);

bool adaptiveAutoEnabled({bool setting = false}) =>
    kAdaptiveAutoCompileFlag || setting;

/// How long a last-good carrier may be preferred.
const Duration kCarrierMemoryTtl = Duration(hours: 12);

/// Last successful permitted carrier for one node and one config.
class CarrierMemory {
  const CarrierMemory({
    required this.nodeId,
    required this.configFingerprint,
    required this.transport,
    required this.at,
  });

  final String nodeId;
  final String configFingerprint;
  final Transport transport;
  final DateTime at;
}

/// Stable identity of the tunnel inputs that a remembered carrier belonged to.
/// A PSK is not part of it.
String carrierFingerprint({
  required String endpoint,
  required String serverPublicKey,
  required ConnectMode mode,
}) => '${endpoint.trim()}|${serverPublicKey.trim()}|${mode.name}';

/// Orders [permitted] for one connect.
///
/// When [enabled] is false the list is returned unchanged. WireGuard mode is
/// never reordered. Stealth never gains WireGuard. A remembered carrier is
/// moved to the front only when it is still permitted, the node and config
/// match, and it is inside [kCarrierMemoryTtl]. [udpAvailable] false keeps
/// only the TCP carrier (VLESS). Null means the signal is unknown and nothing
/// is removed for that reason.
List<Transport> orderCarriers({
  required ConnectMode mode,
  required List<Transport> permitted,
  required bool enabled,
  CarrierMemory? lastGood,
  required DateTime now,
  required String nodeId,
  required String configFingerprint,
  bool? udpAvailable,
}) {
  final ordered = <Transport>[...permitted];
  if (!enabled || mode == ConnectMode.wireguard) return ordered;
  if (udpAvailable == false) {
    ordered.removeWhere((transport) => transport != Transport.vlessReality);
  }
  if (mode == ConnectMode.stealth) {
    ordered.removeWhere((transport) => transport == Transport.wireguard);
  }
  final memory = lastGood;
  if (memory == null) return ordered;
  if (memory.nodeId != nodeId || memory.configFingerprint != configFingerprint) {
    return ordered;
  }
  final age = now.difference(memory.at);
  if (age.isNegative || age > kCarrierMemoryTtl) return ordered;
  if (!ordered.contains(memory.transport)) return ordered;
  ordered.remove(memory.transport);
  ordered.insert(0, memory.transport);
  return ordered;
}
