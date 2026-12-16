import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// Where the app can seal a post-quantum PSK.
///
/// Sealing needs the erebruspq Go bridge: Android links it in libbox.aar, iOS
/// and macOS in Runner's Erebruspq.xcframework, and Windows and Linux bundle
/// it as the `erebrus-seal` helper beside sing-box.
abstract final class PqPlatformSupport {
  /// Platforms that ship erebruspq.
  static const bridgePlatforms = {
    'android',
    'ios',
    'macos',
    'windows',
    'linux',
  };

  static String get currentPlatform {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'other';
  }

  /// True when this device can seal PSKs.
  static bool get canSeal => bridgePlatforms.contains(currentPlatform);
}
