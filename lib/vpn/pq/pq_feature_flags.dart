import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// Per-platform switch for sealed PSKs (V4 in docs/PQ_PLAN.md).
///
/// Every platform is off until V1–V3 pass on a real device there. Turn one on
/// at build time with a comma-separated list:
///
///     flutter build apk --dart-define=EREBRUS_PQ_PSK_PLATFORMS=android
///
/// Windows and Linux run the sing-box CLI and link no Go library, so they have
/// no SealPSK bridge and stay off whatever the list says.
abstract final class PqFeatureFlags {
  static const _platforms = String.fromEnvironment('EREBRUS_PQ_PSK_PLATFORMS');

  /// Platforms whose app links erebruspq (Android in libbox.aar, iOS and
  /// macOS in Runner's Erebruspq.xcframework).
  static const bridgePlatforms = {'android', 'ios', 'macos'};

  static String get currentPlatform {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'other';
  }

  /// True when this build seals PSKs on this platform.
  static bool get sealedPskEnabled =>
      isEnabled(platform: currentPlatform, platforms: _platforms);

  /// The rule behind [sealedPskEnabled], separated for tests.
  static bool isEnabled({required String platform, required String platforms}) {
    if (!bridgePlatforms.contains(platform)) return false;
    return platforms
        .split(',')
        .map((p) => p.trim().toLowerCase())
        .contains(platform);
  }
}
