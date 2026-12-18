import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:reown_appkit/reown_appkit.dart';

import 'dart:async';

import 'auth/deep_link_handler.dart';
import 'auth/runtime_config.dart';
import 'auth/wallet_auth_controller.dart';
import 'guest/guest_config_store.dart';
import 'platform/desktop_browser.dart';
import 'platform/desktop_shell.dart';
import 'platform/platform_capabilities.dart';
import 'settings/app_settings_controller.dart';
import 'theme/app_theme.dart';
import 'view/auth/desktop_auth_host.dart';
import 'view/auth/reown_host.dart';
import 'view/root_view.dart';
import 'view/browser/browser_controller.dart';
import 'vpn/concurrent_session.dart';
import 'vpn/gateway_controller.dart';
import 'vpn/local_proxy_access.dart';
import 'vpn/pq/pq_services.dart';
import 'vpn/private_network_controller.dart';
import 'vpn/vpn_controller.dart';

Future<void> main() async {
  // Release builds log nothing through debugPrint: its lines (egress IPs,
  // resolved server addresses, node names) end up in the system log.
  if (kReleaseMode) debugPrint = (String? message, {int? wrapWidth}) {};
  WidgetsFlutterBinding.ensureInitialized();
  await RuntimeConfig.load();
  // The tunnel's loopback proxy port and credentials, kept across launches so
  // a tunnel that outlived the app stays reachable to its egress check.
  await LocalProxyAccess.load();
  // The cached workspace quantum policy is in force from the first frame;
  // the gateway refreshes it before every provisioning.
  await PqServices.policy.load();
  DeepLinkHandler.initListener();
  if (PlatformCapabilities.isMobile) {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }
  Get.put(VpnController(), permanent: true);
  Get.put(AppSettingsController(), permanent: true);
  // Local preference reads. A store that cannot be opened must not stop the
  // app from starting: every value here has a default.
  try {
    await Get.find<AppSettingsController>().load();
  } catch (e) {
    debugPrint('[Erebrus] settings unavailable at launch: $e');
  }
  Get.put(GuestConfigController(), permanent: true);
  Get.put(BrowserController(), permanent: true);
  final auth = WalletAuthController();
  Get.put(auth, permanent: true);
  // Which wallet stack wraps the app is decided by this, so it stays ahead of
  // the first frame — but bounded. It is a platform-channel call into
  // device_info_plus, and a channel that never answers would mean an app that
  // never draws. Falling back to the non-Solana-Mobile path is what every
  // other device already does.
  await auth
      .detectDevice()
      .timeout(const Duration(seconds: 2), onTimeout: () {});
  Get.put(GatewayController(), permanent: true);
  Get.put(PrivateNetworkController(), permanent: true);
  Get.put(ConcurrentSession(), permanent: true);

  // Nothing past this point blocks the first frame. The session restore sets
  // `sessionReady`, which RootView covers with the splash, and the node and
  // native-state refreshes run after the first frame.
  unawaited(auth.loadPersistedSession());
  unawaited(auth.loadAuthMethods());
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    await Get.find<GatewayController>().refreshNodes();
    await Get.find<VpnController>().syncWithNative();
  });
  Timer.periodic(const Duration(minutes: 5), (_) {
    if (Get.isRegistered<AppSettingsController>()) {
      Get.find<AppSettingsController>().pingDiagnosticsIfEnabled(
        vpn: Get.isRegistered<VpnController>()
            ? Get.find<VpnController>()
            : null,
      );
    }
  });
  debugPrint(
    '[Erebrus] started — platform=${PlatformCapabilities.platformLabel} '
    'solanaMobile=${auth.isSolanaMobileDevice.value}, restoring session',
  );
  runApp(
    ErebrusVpnApp(
      usesReown: auth.usesReown,
      usesWebLogin: auth.usesWebLogin,
      useDesktopShell: PlatformCapabilities.supportsTray,
    ),
  );
}

class ErebrusVpnApp extends StatelessWidget {
  const ErebrusVpnApp({
    super.key,
    required this.usesReown,
    required this.usesWebLogin,
    required this.useDesktopShell,
  });

  final bool usesReown;
  final bool usesWebLogin;
  final bool useDesktopShell;

  @override
  Widget build(BuildContext context) {
    Widget shell = const RootView();
    if (usesWebLogin) shell = DesktopAuthHost(child: shell);
    if (usesReown) shell = ReownHost(child: shell);
    final home = useDesktopShell ? DesktopShell(child: shell) : shell;

    final app = GetMaterialApp(
      title: 'Erebrus VPN',
      navigatorObservers: [browserRouteObserver],
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(),
      themeMode: ThemeMode.dark,
      home: home,
    );

    if (!usesReown) return app;

    return ReownAppKitModalTheme(isDarkMode: true, child: app);
  }
}
