import 'package:erebrus_vpn/platform/platform_capabilities.dart';
import 'package:erebrus_vpn/platform/secure_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// VPN-05: key material is device-only, in its own keychain service, with no
/// plaintext fallback outside debug builds; old entries move over.

/// A keychain that keeps the old default item and the new key-material item
/// apart, as iOS and macOS do: by service (account name) and, on macOS, by
/// keychain.
class _AppleKeychain extends TestFlutterSecureStoragePlatform {
  _AppleKeychain() : super({});

  final legacy = <String, String>{};
  final keys = <String, String>{};
  final writeOptions = <Map<String, String>>[];

  Map<String, String> _bucket(Map<String, String> options) =>
      options['accountName'] == ErebrusSecureStorage.keyService ? keys : legacy;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async => _bucket(options)[key];

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    writeOptions.add(options);
    _bucket(options)[key] = value;
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    _bucket(options).remove(key);
  }
}

/// An OS store that refuses every write, as a keychain without the
/// entitlement does.
class _RefusingKeychain extends TestFlutterSecureStoragePlatform {
  _RefusingKeychain() : super({});

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => Future.error(PlatformException(code: 'errSecMissingEntitlement'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    ErebrusSecureStorage.resetForTesting();
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    FlutterSecureStorage.setMockInitialValues({});
    ErebrusSecureStorage.resetForTesting();
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    test('${platform.name}: key material is written device-only', () async {
      final keychain = _AppleKeychain();
      FlutterSecureStoragePlatform.instance = keychain;
      debugDefaultTargetPlatformOverride = platform;

      await ErebrusSecureStorage.write('erebrus_wg_private', 'secret');

      final options = keychain.writeOptions.last;
      expect(options['accountName'], ErebrusSecureStorage.keyService);
      expect(options['accessibility'], 'first_unlock_this_device');
      expect(options['synchronizable'], 'false');
      if (platform == TargetPlatform.macOS) {
        expect(options['usesDataProtectionKeychain'], 'true');
      }
      expect(keychain.keys['erebrus_wg_private'], 'secret');
    });

    test(
      '${platform.name}: an old keychain item moves and the old copy goes',
      () async {
        final keychain = _AppleKeychain();
        keychain.legacy['erebrus_wg_private'] = 'secret';
        FlutterSecureStoragePlatform.instance = keychain;
        debugDefaultTargetPlatformOverride = platform;

        expect(await ErebrusSecureStorage.read('erebrus_wg_private'), 'secret');
        expect(keychain.keys['erebrus_wg_private'], 'secret');
        expect(keychain.legacy.containsKey('erebrus_wg_private'), isFalse);
        // The probe leaves nothing behind.
        expect(keychain.keys.keys, ['erebrus_wg_private']);
        expect(keychain.legacy, isEmpty);
      },
    );
  }

  test('a store that ignores the options never loses the value', () async {
    // The plugin's test store holds one map whatever the options: "old" and
    // "new" are the same item, and deleting the old would delete the new.
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await ErebrusSecureStorage.write('erebrus_wg_private', 'secret');
    ErebrusSecureStorage.resetForTesting();
    expect(await ErebrusSecureStorage.read('erebrus_wg_private'), 'secret');
    await ErebrusSecureStorage.write('erebrus_wg_public', 'public');
    expect(await ErebrusSecureStorage.read('erebrus_wg_private'), 'secret');
  });

  test('plaintext desktop preferences move into the OS store', () async {
    SharedPreferences.setMockInitialValues({
      'erebrus_store_erebrus_wg_private': 'secret',
    });
    expect(await ErebrusSecureStorage.read('erebrus_wg_private'), 'secret');
    expect(
      await ErebrusSecureStorage.keyStorage.read(key: 'erebrus_wg_private'),
      'secret',
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('erebrus_store_erebrus_wg_private'), isFalse);
  }, skip: !PlatformCapabilities.isDesktop);

  test('release builds never fall back to plaintext', () async {
    FlutterSecureStoragePlatform.instance = _RefusingKeychain();
    ErebrusSecureStorage.plaintextFallback = false;

    await ErebrusSecureStorage.write('erebrus_wg_private', 'secret');

    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      expect(prefs.get(key).toString(), isNot(contains('secret')));
    }
    // Still usable for this session.
    expect(await ErebrusSecureStorage.read('erebrus_wg_private'), 'secret');
    await ErebrusSecureStorage.delete('erebrus_wg_private');
    expect(await ErebrusSecureStorage.read('erebrus_wg_private'), isNull);
  });

  test('debug desktop builds may still use plaintext', () async {
    FlutterSecureStoragePlatform.instance = _RefusingKeychain();
    ErebrusSecureStorage.plaintextFallback = true;

    await ErebrusSecureStorage.write('erebrus_wg_private', 'secret');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('erebrus_store_erebrus_wg_private'), 'secret');
  }, skip: !PlatformCapabilities.isDesktop);
}
