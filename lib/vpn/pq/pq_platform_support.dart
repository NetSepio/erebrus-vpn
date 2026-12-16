import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// Where the app can seal a post-quantum PSK.
///
/// Sealing needs the erebruspq Go bridge, which Android links in libbox.aar
/// and iOS and macOS link in Runner's Erebruspq.xcframework. Windows and Linux
/// run the sing-box CLI and link no Go library, so they connect classically.
abstract final class PqPlatformSupport {
  /// Platforms whose app links erebruspq.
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

  /// True when this device can seal PSKs.
  static bool get canSeal => bridgePlatforms.contains(currentPlatform);
}
