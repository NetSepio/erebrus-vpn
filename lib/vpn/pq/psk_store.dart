import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Holds the WireGuard PSK of each sealed peer, keyed by node and client key,
/// so a reconnect to the same peer can install it again: the node never
/// returns a sealed peer's PSK.
///
/// Stricter than the app's general secure storage on purpose:
/// - Apple keychain items are "this device only", so they never reach a
///   backup or another device, and are not synchronised.
/// - Android keeps them in the Keystore-wrapped store, which the backup rules
///   already exclude.
/// - There is no plain-preferences fallback. If the OS store fails, the PSK
///   is not kept and the next connect registers a new one.
class PskStore {
  PskStore({FlutterSecureStorage? storage})
    : _storage = storage ?? defaultStorage;

  static const FlutterSecureStorage defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      resetOnError: true,
      migrateOnAlgorithmChange: false,
    ),
    iOptions: IOSOptions(
      accountName: 'io.erebrus.vpn.pq',
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
    mOptions: MacOsOptions(
      accountName: 'io.erebrus.vpn.pq',
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
      // The file-based login keychain ignores "this device only" and goes into
      // Time Machine and Migration Assistant copies. The data protection
      // keychain honours it; the Runner's keychain-access-groups entitlement
      // lets it in.
      usesDataProtectionKeychain: true,
    ),
  );

  /// The login keychain, where PSKs written before the data-protection switch
  /// still sit. Queries without this flag no longer see them.
  static const MacOsOptions _legacyMacOptions = MacOsOptions(
    accountName: 'io.erebrus.vpn.pq',
    accessibility: KeychainAccessibility.first_unlock_this_device,
    synchronizable: false,
    usesDataProtectionKeychain: false,
  );

  final FlutterSecureStorage _storage;
  bool _legacySwept = false;
  bool? _macLegacyDistinct;

  /// Key names only (no secrets), so [deleteAll] can find every entry.
  static const _indexKey = 'erebrus_pq_psk_index';

  static String keyFor(String nodeId, String wgPublicKey) =>
      'erebrus_pq_psk_v1_${nodeId}_$wgPublicKey';

  Future<String?> read({
    required String nodeId,
    required String wgPublicKey,
  }) async {
    try {
      await _sweepLegacyMacOs();
      final v = await _storage.read(key: keyFor(nodeId, wgPublicKey));
      return (v == null || v.isEmpty) ? null : v;
    } catch (e) {
      debugPrint('[PQ] PSK store read failed (${e.runtimeType})');
      return null;
    }
  }

  /// Returns false when the OS store refused the write; the caller then holds
  /// the PSK in memory for this session only.
  Future<bool> write({
    required String nodeId,
    required String wgPublicKey,
    required String psk,
  }) async {
    final key = keyFor(nodeId, wgPublicKey);
    try {
      await _sweepLegacyMacOs();
      final prefs = await SharedPreferences.getInstance();
      final index = prefs.getStringList(_indexKey) ?? <String>[];
      if (!index.contains(key) && !await prefs.setStringList(_indexKey, [...index, key])) {
        return false;
      }
      await _storage.write(key: key, value: psk);
      await _retireLegacyMacItem(key);
      return true;
    } catch (e) {
      debugPrint('[PQ] PSK store write failed (${e.runtimeType})');
      return false;
    }
  }

  Future<void> delete({required String nodeId, required String wgPublicKey}) =>
      _deleteKey(keyFor(nodeId, wgPublicKey));

  /// Deletes every PSK for [wgPublicKey], on any node (key rotation).
  Future<void> deleteForClientKey(String wgPublicKey) async {
    await _sweepLegacyMacOs();
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getStringList(_indexKey) ?? const <String>[];
    for (final key in index.where((k) => k.endsWith('_$wgPublicKey'))) {
      await _deleteKey(key);
    }
  }

  Future<void> deleteAll() async {
    await _sweepLegacyMacOs();
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getStringList(_indexKey) ?? const <String>[];
    for (final key in index) {
      await _deleteKey(key);
    }
    if ((prefs.getStringList(_indexKey) ?? []).isEmpty) {
      await prefs.remove(_indexKey);
    }
  }

  /// Copies an indexed login-keychain PSK into the data-protection keychain
  /// and deletes the login copy, which Time Machine would otherwise keep.
  /// A store that ignores the keychain flag is left untouched.
  Future<void> _sweepLegacyMacOs() async {
    if (_legacySwept) return;
    if (!await _macLegacyKeychainIsDistinct()) {
      _legacySwept = true;
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final index = List<String>.from(prefs.getStringList(_indexKey) ?? const <String>[]);
    var ok = true;
    for (final key in index) {
      if (!await _retireLegacyMacItem(key)) ok = false;
    }
    if (ok) _legacySwept = true;
  }

  Future<bool> _macLegacyKeychainIsDistinct() async {
    final known = _macLegacyDistinct;
    if (known != null) return known;
    if (defaultTargetPlatform != TargetPlatform.macOS) {
      return _macLegacyDistinct = false;
    }
    const probeKey = 'erebrus_pq_psk_keychain_probe';
    try {
      await _storage.write(key: probeKey, value: '1');
      final legacy = await _storage.read(key: probeKey, mOptions: _legacyMacOptions);
      await _storage.delete(key: probeKey);
      await _storage.delete(key: probeKey, mOptions: _legacyMacOptions);
      return _macLegacyDistinct = legacy != '1';
    } catch (e) {
      debugPrint('[PQ] legacy PSK keychain probe failed (${e.runtimeType})');
      return _macLegacyDistinct = false;
    }
  }

  Future<bool> _retireLegacyMacItem(String key) async {
    if (!await _macLegacyKeychainIsDistinct()) return true;
    try {
      final legacy = await _storage.read(key: key, mOptions: _legacyMacOptions);
      if (legacy != null && legacy.isNotEmpty) {
        final current = await _storage.read(key: key);
        if (current == null || current.isEmpty) {
          await _storage.write(key: key, value: legacy);
        }
      }
      await _storage.delete(key: key, mOptions: _legacyMacOptions);
      return true;
    } catch (e) {
      debugPrint('[PQ] legacy PSK keychain cleanup failed (${e.runtimeType})');
      return false;
    }
  }

  Future<void> _deleteKey(String key) async {
    try {
      await _retireLegacyMacItem(key);
      await _storage.delete(key: key);
    } catch (e) {
      debugPrint('[PQ] PSK store delete failed (${e.runtimeType})');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final index = prefs.getStringList(_indexKey) ?? const <String>[];
    if (index.contains(key)) {
      await prefs.setStringList(
        _indexKey,
        index.where((k) => k != key).toList(),
      );
    }
  }
}
