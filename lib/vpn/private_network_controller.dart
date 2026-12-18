import 'package:get/get.dart';

import '../auth/wallet_auth_controller.dart';
import '../settings/app_settings_controller.dart';
import 'concurrent_session.dart';
import 'gateway_client.dart';
import 'network_route_ownership.dart';
import 'private_network_client.dart';
import 'private_network_flag.dart';
import 'private_network_models.dart';
import 'private_network_share.dart';
import 'vpn_models.dart';

/// Lists private networks and holds the one explicit [TunnelShare].
///
/// [loadNetworks] and [openNetwork] return without calling the client while
/// the flag is off. Internet VPN connect does not use this client.
class PrivateNetworkController extends GetxController {
  PrivateNetworkController({PrivateNetworkApi? api, this.enabledOverride})
    : _api = api ?? PrivateNetworkClient();

  final PrivateNetworkApi _api;

  /// Test hook. The app leaves this null and reads the flag plus the setting.
  final bool Function()? enabledOverride;

  final networks = <PrivateNetwork>[].obs;
  final selected = Rxn<PrivateNetwork>();
  final loading = false.obs;
  final opening = false.obs;
  final errorMessage = RxnString();
  final detailError = RxnString();

  /// Null until the share control builds one peer and one port.
  final share = Rxn<TunnelShare>();

  Worker? _settingWorker;
  int _loadGeneration = 0;

  bool get enabled {
    final override = enabledOverride;
    if (override != null) return override();
    final setting =
        Get.isRegistered<AppSettingsController>() &&
        Get.find<AppSettingsController>().privateNetworks.value;
    return privateNetworksEnabled(setting: setting);
  }

  @override
  void onInit() {
    super.onInit();
    final api = _api;
    if (api is PrivateNetworkClient &&
        Get.isRegistered<WalletAuthController>()) {
      api.sessions = Get.find<WalletAuthController>().sessions;
    }
    if (Get.isRegistered<AppSettingsController>()) {
      _settingWorker = ever<bool>(
        Get.find<AppSettingsController>().privateNetworks,
        (_) {
          if (!enabled) clearShare();
        },
      );
    }
  }

  @override
  void onClose() {
    _settingWorker?.dispose();
    super.onClose();
  }

  Future<void> loadNetworks(List<String> orgIds) async {
    final generation = ++_loadGeneration;
    if (!enabled) {
      networks.clear();
      selected.value = null;
      errorMessage.value = null;
      loading.value = false;
      return;
    }
    if (orgIds.isEmpty) {
      networks.clear();
      errorMessage.value = null;
      loading.value = false;
      return;
    }
    loading.value = true;
    errorMessage.value = null;
    try {
      final loaded = <PrivateNetwork>[];
      for (final orgId in orgIds) {
        if (!enabled || generation != _loadGeneration) return;
        loaded.addAll(await _api.listNetworks(orgId));
      }
      if (!enabled || generation != _loadGeneration) return;
      networks.assignAll(loaded);
    } catch (e) {
      if (generation != _loadGeneration) return;
      networks.clear();
      errorMessage.value = _errorText(e);
    } finally {
      if (generation == _loadGeneration) loading.value = false;
    }
  }

  Future<void> openNetwork(String orgId, String networkId) async {
    if (!enabled) return;
    opening.value = true;
    detailError.value = null;
    try {
      final network = await _api.getNetwork(orgId, networkId);
      if (!enabled) return;
      selected.value = network;
      if (Get.isRegistered<ConcurrentSession>() && network.cidrV4.isNotEmpty) {
        try {
          Get.find<ConcurrentSession>().attachNetwork(
            networkId: network.id,
            prefixes: [network.cidrV4],
          );
        } on RouteOwnershipException catch (e) {
          detailError.value = e.message;
        }
      }
    } catch (e) {
      detailError.value = _errorText(e);
    } finally {
      opening.value = false;
    }
  }

  void selectListed(PrivateNetwork network) {
    selected.value = network;
    detailError.value = null;
    if (network.orgId.isEmpty || network.id.isEmpty) return;
    openNetwork(network.orgId, network.id);
  }

  void closeDetail() {
    selected.value = null;
    detailError.value = null;
  }

  /// Stores one share. Does nothing while the flag is off.
  void shareOne({required String peerCidr, required String portText}) {
    final built = buildExplicitTunnelShare(
      enabled: enabled,
      peerCidr: peerCidr,
      portText: portText,
    );
    if (built == null) return;
    share.value = built;
  }

  void clearShare() => share.value = null;

  String _errorText(Object error) {
    if (error is GatewayException && error.message.isNotEmpty) {
      return error.message;
    }
    return 'Could not load private networks';
  }
}
