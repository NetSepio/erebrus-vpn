import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../platform/platform_capabilities.dart';
import '../vpn/vpn_controller.dart';
import '../vpn/vpn_models.dart';
import '../vpn/singbox_engine.dart';
import '../vpn/vpn_session_store.dart';
import 'split_tunnel_config.dart';

/// Persisted user preferences (protocol default, kill switch, diagnostics).
class AppSettingsController extends GetxController {
  static const _kDefaultProtocol = 'settings.default_protocol';
  static const _kAutoConnect = 'settings.auto_connect';
  static const _kKillSwitch = 'settings.kill_switch';
  static const _kDiagnostics = 'settings.anonymous_diagnostics';
  static const _kOnboardingSeen = 'settings.onboarding_seen';
  static const _kDnsResolver = 'settings.dns_resolver';
  static const _kBrowserDarkPages = 'settings.browser_dark_pages';
  static const _kAllowLan = 'settings.allow_lan';
  static const _kPrivateNetworks = 'settings.private_networks';
  static const _kVerboseTunnelLogs = 'settings.verbose_tunnel_logs';
  static const _kSplitTunnelEnabled = 'settings.split_tunnel_enabled';
  static const _kSplitTunnelMode = 'settings.split_tunnel_mode';
  static const _kSplitTunnelInclude = 'settings.split_tunnel_include';
  static const _kSplitTunnelExclude = 'settings.split_tunnel_exclude';
  // Legacy key from the first split-tunnel build.
  static const _kSplitTunnelExcludedLegacy = 'settings.split_tunnel_excluded';

  final defaultProtocol = ConnectMode.auto.obs;
  final autoConnectOnLaunch = false.obs;
  final killSwitchEnabled = true.obs;
  final anonymousDiagnostics = false.obs;
  final dnsResolver = 'system'.obs;
  final splitTunnelEnabled = false.obs;

  /// Keep local-network destinations (private, link-local, multicast) off the
  /// tunnel so apps can reach devices on the same Wi-Fi. Off is a strict full
  /// tunnel. Takes effect on the next connect.
  final allowLan = true.obs;

  /// Private networks tab. Off until the user turns it on. The compile flag
  /// `EREBRUS_PRIVATE_NETWORKS` can also enable the tab.
  final privateNetworks = false.obs;

  /// "Detailed tunnel logs": sing-box logs every connection's destination to
  /// the system log. Off by default; for troubleshooting only. Takes effect on
  /// the next connect.
  final verboseTunnelLogs = false.obs;

  /// Render light-only web pages dark in the in-app browser (pages with a
  /// native dark theme get it via `prefers-color-scheme` either way).
  final browserDarkPages = true.obs;
  final splitTunnelMode = SplitTunnelMode.exclude.obs;
  final splitTunnelIncludePackages = <String>[].obs;
  final splitTunnelExcludePackages = <String>[].obs;

  /// Whether first-launch onboarding has been completed (persisted).
  final onboardingSeen = false.obs;

  final diagnosticsStatus = RxnString();

  RxList<String> get splitTunnelActivePackages =>
      switch (splitTunnelMode.value) {
        SplitTunnelMode.include => splitTunnelIncludePackages,
        SplitTunnelMode.exclude => splitTunnelExcludePackages,
      };

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    defaultProtocol.value = _parseMode(prefs.getString(_kDefaultProtocol));
    autoConnectOnLaunch.value = prefs.getBool(_kAutoConnect) ?? false;
    killSwitchEnabled.value = prefs.getBool(_kKillSwitch) ?? true;
    anonymousDiagnostics.value = prefs.getBool(_kDiagnostics) ?? false;
    dnsResolver.value = prefs.getString(_kDnsResolver) ?? 'system';
    onboardingSeen.value = prefs.getBool(_kOnboardingSeen) ?? false;
    splitTunnelEnabled.value = prefs.getBool(_kSplitTunnelEnabled) ?? false;
    allowLan.value = prefs.getBool(_kAllowLan) ?? true;
    privateNetworks.value = prefs.getBool(_kPrivateNetworks) ?? false;
    verboseTunnelLogs.value = prefs.getBool(_kVerboseTunnelLogs) ?? false;
    browserDarkPages.value = prefs.getBool(_kBrowserDarkPages) ?? true;
    splitTunnelMode.value = SplitTunnelMode.fromName(
      prefs.getString(_kSplitTunnelMode),
    );
    splitTunnelIncludePackages.value =
        prefs.getStringList(_kSplitTunnelInclude) ?? [];
    var excluded = prefs.getStringList(_kSplitTunnelExclude) ?? [];
    if (excluded.isEmpty) {
      excluded = prefs.getStringList(_kSplitTunnelExcludedLegacy) ?? [];
    }
    splitTunnelExcludePackages.value = excluded;

    if (Get.isRegistered<VpnController>()) {
      Get.find<VpnController>().setMode(defaultProtocol.value);
    }
    if (PlatformCapabilities.supportsOnDemand && autoConnectOnLaunch.value) {
      await _armOnDemand();
    }
    debugPrint(
      '[Settings] loaded default=${defaultProtocol.value.label} killSwitch=${killSwitchEnabled.value}',
    );
  }

  Future<void> setDefaultProtocol(ConnectMode mode) async {
    defaultProtocol.value = mode;
    if (Get.isRegistered<VpnController>()) {
      Get.find<VpnController>().setMode(mode);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDefaultProtocol, mode.name);
  }

  Future<void> markOnboardingSeen() async {
    if (onboardingSeen.value) return;
    onboardingSeen.value = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kOnboardingSeen, true);
  }

  Future<void> setAutoConnect(bool value) async {
    autoConnectOnLaunch.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoConnect, value);
    if (PlatformCapabilities.supportsOnDemand) {
      if (value) {
        await _armOnDemand();
      } else {
        await SingboxEngine.instance.setOnDemandEnabled(false);
      }
    }
  }

  /// Turns On Demand on for the saved profile. When that is the kill-switch
  /// block profile, it is armed only while a kill-switch session is active:
  /// after a user disconnect the block profile stays saved, and On Demand
  /// would block the device again at the next network change.
  Future<void> _armOnDemand() async {
    await SingboxEngine.instance.setOnDemandEnabled(
      true,
      allowBlockProfile: await killSwitchSessionActive(),
    );
  }

  /// True while the kill switch holds the device blocked: the persisted
  /// session says so. A disconnect clears that session.
  @visibleForTesting
  static Future<bool> killSwitchSessionActive() async {
    try {
      return (await VpnSessionStore.load())?.killSwitchActive == true;
    } catch (_) {
      return false;
    }
  }

  Future<void> setBrowserDarkPages(bool value) async {
    browserDarkPages.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kBrowserDarkPages, value);
  }

  Future<void> setSplitTunnelEnabled(bool value) async {
    splitTunnelEnabled.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSplitTunnelEnabled, value);
  }

  Future<void> setAllowLan(bool value) async {
    allowLan.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAllowLan, value);
  }

  Future<void> setPrivateNetworks(bool value) async {
    privateNetworks.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPrivateNetworks, value);
  }

  Future<void> setVerboseTunnelLogs(bool value) async {
    verboseTunnelLogs.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kVerboseTunnelLogs, value);
  }

  Future<void> setSplitTunnelMode(SplitTunnelMode mode) async {
    splitTunnelMode.value = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSplitTunnelMode, mode.name);
  }

  Future<void> _persistActivePackages(List<String> packages) async {
    final unique = packages.toSet().toList()..sort();
    final prefs = await SharedPreferences.getInstance();
    switch (splitTunnelMode.value) {
      case SplitTunnelMode.include:
        splitTunnelIncludePackages.value = unique;
        await prefs.setStringList(_kSplitTunnelInclude, unique);
      case SplitTunnelMode.exclude:
        splitTunnelExcludePackages.value = unique;
        await prefs.setStringList(_kSplitTunnelExclude, unique);
    }
  }

  Future<void> toggleSplitTunnelApp(String packageName, bool selected) async {
    final next = splitTunnelActivePackages.toSet();
    if (selected) {
      next.add(packageName);
    } else {
      next.remove(packageName);
    }
    await _persistActivePackages(next.toList());
  }

  Future<void> clearSplitTunnelSelection() async {
    await _persistActivePackages(const []);
  }

  SplitTunnelConfig activeSplitTunnelConfig() {
    if (!PlatformCapabilities.supportsSplitTunnel ||
        !splitTunnelEnabled.value) {
      return const SplitTunnelConfig();
    }
    return SplitTunnelConfig(
      enabled: true,
      mode: splitTunnelMode.value,
      packages: splitTunnelActivePackages.toList(),
    );
  }

  Future<void> setKillSwitch(bool value) async {
    killSwitchEnabled.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kKillSwitch, value);
    if (!value && Get.isRegistered<VpnController>()) {
      await Get.find<VpnController>().releaseKillSwitchIfActive();
    }
  }

  Future<void> setDnsResolver(String value) async {
    dnsResolver.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDnsResolver, value);
  }

  String get dnsResolverLabel {
    return switch (dnsResolver.value) {
      'system' => 'System DNS',
      'cloudflare' => 'Cloudflare DoH',
      'quad9' => 'Quad9 DoH',
      'adguard' => 'AdGuard DoH',
      final String custom when custom.startsWith('https://') => 'Custom',
      _ => 'System DNS',
    };
  }

  Future<void> setAnonymousDiagnostics(bool value) async {
    anonymousDiagnostics.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kDiagnostics, value);
    if (value) {
      _sendMockDiagnostic('opt-in', vpn: _vpnOrNull());
    } else {
      diagnosticsStatus.value = null;
    }
  }

  VpnController? _vpnOrNull() =>
      Get.isRegistered<VpnController>() ? Get.find<VpnController>() : null;

  /// Mock telemetry — Dart-only, works on Android/iOS/macOS/Windows/Linux.
  /// No network call yet; logs locally when enabled.
  void _sendMockDiagnostic(String event, {VpnController? vpn}) {
    if (!anonymousDiagnostics.value) return;
    final v = vpn ?? _vpnOrNull();
    final node = v?.selectedNode.value;
    final payload = <String, dynamic>{
      'event': event,
      'platform': PlatformCapabilities.platformLabel,
      'os': defaultTargetPlatform.name,
      'ts': DateTime.now().toUtc().toIso8601String(),
      'default_protocol': defaultProtocol.value.name,
      if (v != null) ...{
        'vpn_stage': v.stage.value.name,
        'active_transport': v.activeTransport.value?.name,
        'kill_switch': v.killSwitchBlocking.value,
        if (node != null) ...{'node_id': node.id, 'node_region': node.region},
      },
    };
    debugPrint('[Diagnostics] mock upload: $payload');
    final ping = DateTime.now().toLocal().toString().substring(11, 19);
    final region = node?.region;
    diagnosticsStatus.value = region == null || region.isEmpty
        ? 'Last mock ping: $ping · ${PlatformCapabilities.platformLabel}'
        : 'Last mock ping: $ping · $region · ${PlatformCapabilities.platformLabel}';
  }

  void pingDiagnosticsIfEnabled({VpnController? vpn}) {
    if (anonymousDiagnostics.value) _sendMockDiagnostic('heartbeat', vpn: vpn);
  }

  static ConnectMode _parseMode(String? raw) => switch (raw) {
    'stealth' => ConnectMode.stealth,
    'wireguard' => ConnectMode.wireguard,
    _ => ConnectMode.auto,
  };
}
