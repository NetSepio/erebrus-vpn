import 'package:get/get.dart';

import '../settings/app_settings_controller.dart';
import 'concurrent_route_plan.dart';
import 'network_route_ownership.dart';
import 'private_network_flag.dart';

/// In-memory concurrent networks for this process.
///
/// Connect reads [planOrNull]. While the private-network flag is off every
/// method returns without changing ownership, and [planOrNull] is null.
class ConcurrentSession extends GetxController {
  ConcurrentSession({bool Function()? enabled})
    : _enabled = enabled ?? _settingsEnabled,
      ownership = NetworkRouteOwnership(enabled: enabled ?? _settingsEnabled);

  final bool Function() _enabled;
  final NetworkRouteOwnership ownership;
  final List<PrivateTunnelSpec> _specs = [];

  static bool _settingsEnabled() {
    final setting =
        Get.isRegistered<AppSettingsController>() &&
        Get.find<AppSettingsController>().privateNetworks.value;
    return privateNetworksEnabled(setting: setting);
  }

  void attachNetwork({
    required String networkId,
    required List<String> prefixes,
  }) {
    if (!_enabled()) return;
    ownership.attachPrivateNetwork(networkId: networkId, prefixes: prefixes);
  }

  void detachNetwork(String networkId) {
    if (!_enabled()) return;
    ownership.disconnectNetwork(networkId);
    _specs.removeWhere((spec) => spec.networkId == networkId);
  }

  void noteInternetExit(String exitId) {
    if (!_enabled()) return;
    ownership.setInternetExit(exitId);
  }

  void clearInternetExit() {
    if (!_enabled()) return;
    ownership.disconnectInternetExit();
  }

  void setTunnel(PrivateTunnelSpec spec) {
    if (!_enabled()) return;
    _specs.removeWhere((existing) => existing.networkId == spec.networkId);
    _specs.add(spec);
  }

  ConcurrentRoutePlan? planOrNull() => planFromOwnership(
    ownership: ownership,
    enabled: _enabled(),
    specs: _specs,
  );
}
