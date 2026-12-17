import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'desktop_prefs_storage.dart';
import 'platform_capabilities.dart';

/// Encrypts **persisted app secrets at rest** (gateway session token, stored WG
/// private key string, etc.). This is unrelated to WireGuard cryptography —
/// WG client keys are still generated as Curve25519 (x25519) via libbox
/// `genWgKeys` in `SingboxEngine.generateWireGuardKeyPair`.
///
/// On Android the plugin wraps an AES-GCM data key with an RSA key held in the
/// Android Keystore.
///
/// [instance] holds the session (see `AuthSessionStore`). [read], [write] and
/// [delete] hold key material — the WireGuard private key, credential bundles
/// and guest configs — under one rule, the same as `PskStore` (VPN-05):
/// - Apple keychain items are "this device only" and never synchronised, so
///   no backup, Migration Assistant or Time Machine copy carries them to
///   another device. macOS uses the data-protection keychain, which honours
///   that; the login keychain does not.
/// - No plaintext fallback outside debug builds. A release build whose store
///   refuses a write keeps the value in memory for this session only.
/// - Entries stored under the old rules (the default keychain item, or
///   plaintext desktop preferences) move on first read and the old copy is
///   deleted.
class ErebrusSecureStorage {
  const ErebrusSecureStorage._();

  static const FlutterSecureStorage instance = FlutterSecureStorage(
    aOptions: AndroidOptions(
      // The Keystore key cannot be exported, backed up or rebuilt, so once it
      // is gone the stored ciphertext is unreadable for good — and that is a
      // state real devices reach: a restore from backup carries the encrypted
      // preferences to a device whose Keystore has no matching key, and a
      // reinstall can land on a new uid whose key the old blob was not wrapped
      // with. Observed on a Seeker as "Failed to unwrap key" on every single
      // operation, which broke sign-in and left the app unusable.
      //
      // With this false the plugin threw for ever and nothing could clear it.
      // Resetting discards data that was already unreadable: the user signs in
      // again and the client re-provisions. Migration is not the answer here —
      // it preserves data across a deliberate cipher change, and cannot help
      // when the wrapping key itself is gone.
      resetOnError: true,
      migrateOnAlgorithmChange: false,
    ),
    mOptions: MacOsOptions(
      usesDataProtectionKeychain: false,
    ),
  );

  /// Key material store. A separate keychain service from [instance], so
  /// old items are told apart from migrated ones.
  static const FlutterSecureStorage keyStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      resetOnError: true,
      migrateOnAlgorithmChange: false,
    ),
    iOptions: IOSOptions(
      accountName: keyService,
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
    mOptions: MacOsOptions(
      accountName: keyService,
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
      usesDataProtectionKeychain: true,
    ),
  );

  static const keyService = 'io.erebrus.vpn.keys';

  /// Plaintext preferences when the OS store refuses a write. Debug builds
  /// only: an unsigned dev build may have no keychain entitlement.
  @visibleForTesting
  static bool plaintextFallback = kDebugMode;

  /// Values the OS store refused in a build without [plaintextFallback]:
  /// kept for this session only.
  static final Map<String, String> _sessionOnly = {};

  /// Whether the old keychain item is a different item from the new one.
  /// Only on iOS and macOS; elsewhere both options reach the same store.
  static bool? _legacyKeychainDistinct;

  @visibleForTesting
  static void resetForTesting() {
    _sessionOnly.clear();
    _legacyKeychainDistinct = null;
    plaintextFallback = kDebugMode;
  }

  static Future<String?> read(String key) async {
    try {
      final value = await keyStorage.read(key: key);
      if (value != null && value.isNotEmpty) return value;
    } catch (e) {
      debugPrint('[SecureStorage] read failed for $key (${e.runtimeType})');
    }
    final held = _sessionOnly[key];
    if (held != null) return held;
    return _migrate(key);
  }

  static Future<void> write(String key, String value) async {
    try {
      await keyStorage.write(key: key, value: value);
      _sessionOnly.remove(key);
      await _deleteLegacy(key);
      return;
    } catch (e) {
      debugPrint('[SecureStorage] write failed for $key (${e.runtimeType})');
    }

    if (plaintextFallback && PlatformCapabilities.isDesktop) {
      try {
        await DesktopPrefsStorage.write(key, value);
        return;
      } catch (e) {
        debugPrint('[SecureStorage] desktop fallback write failed for $key: $e');
      }
    }
    _sessionOnly[key] = value;
  }

  static Future<void> delete(String key) async {
    _sessionOnly.remove(key);
    try {
      await keyStorage.delete(key: key);
    } catch (e) {
      debugPrint('[SecureStorage] delete failed for $key (${e.runtimeType})');
    }
    await _deleteLegacy(key);
  }

  /// Moves [key] from where the old rules stored it. The old copy is deleted
  /// only once the new store holds the value.
  static Future<String?> _migrate(String key) async {
    String? legacy;
    var fromKeychain = false;
    // Reading the old item is harmless even where the stores coincide; only
    // deleting it needs them told apart.
    if (_isApple) {
      try {
        legacy = await instance.read(key: key);
        fromKeychain = legacy != null && legacy.isNotEmpty;
      } catch (e) {
        debugPrint(
          '[SecureStorage] legacy read failed for $key (${e.runtimeType})',
        );
      }
    }
    if ((legacy == null || legacy.isEmpty) && PlatformCapabilities.isDesktop) {
      try {
        legacy = await DesktopPrefsStorage.read(key);
      } catch (e) {
        debugPrint('[SecureStorage] desktop fallback read failed for $key: $e');
      }
    }
    if (legacy == null || legacy.isEmpty) return null;
    try {
      await keyStorage.write(key: key, value: legacy);
      await _deleteLegacy(key);
      final from = fromKeychain
          ? 'the old keychain item'
          : 'plaintext preferences';
      debugPrint('[SecureStorage] moved $key from $from');
    } catch (e) {
      // Left where it is; read from there until a move succeeds.
      debugPrint(
        '[SecureStorage] migration failed for $key (${e.runtimeType})',
      );
    }
    return legacy;
  }

  static Future<void> _deleteLegacy(String key) async {
    if (await _legacyKeychainIsDistinct()) {
      try {
        await instance.delete(key: key);
      } catch (e) {
        debugPrint(
          '[SecureStorage] legacy delete failed for $key (${e.runtimeType})',
        );
      }
    }
    if (PlatformCapabilities.isDesktop) {
      try {
        await DesktopPrefsStorage.delete(key);
      } catch (e) {
        debugPrint('[SecureStorage] desktop fallback delete failed for $key: $e');
      }
    }
  }

  static bool get _isApple =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS;

  /// A store that ignores the keychain options holds one item for both, and
  /// deleting the "old" one would delete the new. Probed once with a
  /// throwaway key.
  static Future<bool> _legacyKeychainIsDistinct() async {
    final known = _legacyKeychainDistinct;
    if (known != null) return known;
    if (!_isApple) return _legacyKeychainDistinct = false;
    const probeKey = 'erebrus_keys_keychain_probe';
    try {
      await keyStorage.write(key: probeKey, value: '1');
      final shared = await instance.read(key: probeKey);
      await keyStorage.delete(key: probeKey);
      if (shared != '1') await instance.delete(key: probeKey);
      return _legacyKeychainDistinct = shared != '1';
    } catch (e) {
      debugPrint('[SecureStorage] keychain probe failed (${e.runtimeType})');
      return false;
    }
  }
}
