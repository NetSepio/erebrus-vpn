import 'dart:convert';

import 'package:erebrus_vpn/platform/platform_capabilities.dart';
import 'package:erebrus_vpn/vpn/local_proxy_access.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// VPN-01 (log level), VPN-11 (loopback listeners) and the kill-switch block
/// profile's gateway exception (VPN-02).

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

CredentialBundle _bundle() => CredentialBundle.fromJson({
  'wireguard': {
    'server_public_key': _key,
    'endpoint': '192.0.2.1:51820',
    'address': '10.0.0.2/32',
  },
});

Map<String, dynamic> _build({bool systemTunnel = true, bool verbose = false}) =>
    SingboxConfigBuilder.build(
      bundle: _bundle(),
      transport: Transport.wireguard,
      clientPrivateKey: _key,
      useSystemTunnel: systemTunnel,
      verboseLogs: verbose,
    );

Map<String, dynamic> _mixed(Map<String, dynamic> config) =>
    (config['inbounds'] as List).cast<Map<String, dynamic>>().firstWhere(
      (i) => i['type'] == 'mixed',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const access = LocalProxyAccess(
    port: 23456,
    username: '0123456789abcdef',
    password: '00112233445566778899aabbccddeeff', // gitleaks:allow
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LocalProxyAccess.current = access;
  });

  group('tunnel log level (VPN-01)', () {
    test('release builds log warnings only unless detailed logs are on', () {
      expect(
        SingboxConfigBuilder.tunnelLogLevel(verbose: false, release: true),
        'warn',
      );
      expect(
        SingboxConfigBuilder.tunnelLogLevel(verbose: true, release: true),
        'info',
      );
      expect(
        SingboxConfigBuilder.tunnelLogLevel(verbose: false, release: false),
        'info',
      );
    });

    test('every tunnel config carries the level for this build', () {
      final level = SingboxConfigBuilder.tunnelLogLevel(verbose: false);
      expect((_build()['log'] as Map)['level'], level);
      expect((_build(verbose: true)['log'] as Map)['level'], 'info');
    });
  });

  group('loopback listeners (VPN-11)', () {
    test('the system tunnel opens no Clash API', () {
      expect(_build().containsKey('experimental'), isFalse);
    });

    test(
      'the system tunnel proxy takes this install\'s port and credentials',
      () {
        final mixed = _mixed(_build());
        expect(mixed['listen'], '127.0.0.1');
        expect(mixed['listen_port'], access.port);
        expect(mixed['users'], [
          {'username': access.username, 'password': access.password},
        ]);
        expect(
          SingboxConfigBuilder.localProxyAuthority(systemTunnel: true),
          '${access.username}:${access.password}@127.0.0.1:${access.port}',
        );
      },
    );

    test('the desktop proxy keeps its fixed open port and the Clash API', () {
      final config = _build(systemTunnel: false);
      final mixed = _mixed(config);
      expect(mixed['listen_port'], SingboxConfigBuilder.localProxyPort);
      expect(mixed.containsKey('users'), isFalse);
      expect((config['experimental'] as Map)['clash_api'], isNotNull);
      expect(
        SingboxConfigBuilder.localProxyAuthority(systemTunnel: false),
        '127.0.0.1:${SingboxConfigBuilder.localProxyPort}',
      );
    });

    test('generated values stay in range and are hex', () {
      for (var i = 0; i < 200; i++) {
        final a = LocalProxyAccess.generate();
        expect(a.port, inInclusiveRange(20000, 29999));
        expect(a.username, matches(RegExp(r'^[0-9a-f]{16}$')));
        expect(a.password, matches(RegExp(r'^[0-9a-f]{32}$')));
      }
    });

    test('load keeps one set per install', () async {
      LocalProxyAccess.current = LocalProxyAccess.generate();
      await LocalProxyAccess.load();
      final first = LocalProxyAccess.current;
      LocalProxyAccess.current = access;
      await LocalProxyAccess.load();
      expect(LocalProxyAccess.current.port, first.port);
      expect(LocalProxyAccess.current.username, first.username);
      expect(LocalProxyAccess.current.password, first.password);
    });

    test('a stored value out of range or not hex is replaced', () async {
      for (final stored in [
        {'port': 10808, 'username': 'aaaaaaaa', 'password': 'bbbbbbbb'},
        {'port': 23456, 'username': 'user:x@y', 'password': 'bbbbbbbb'},
        {'port': '23456', 'username': 'aaaaaaaa', 'password': 'bbbbbbbb'},
      ]) {
        SharedPreferences.setMockInitialValues({
          'vpn.local_proxy_access.v1': jsonEncode(stored),
        });
        await LocalProxyAccess.load();
        final now = LocalProxyAccess.current;
        expect(now.port, inInclusiveRange(20000, 29999));
        expect(now.username, matches(RegExp(r'^[0-9a-f]+$')));
        final prefs = await SharedPreferences.getInstance();
        expect(
          jsonDecode(prefs.getString('vpn.local_proxy_access.v1')!)['port'],
          now.port,
        );
      }
    });
  });

  group('block profile gateway exception', () {
    Map<String, dynamic> block({String? gateway, int port = 443}) =>
        SingboxConfigBuilder.killSwitchBlockConfig(
          allowLan: true,
          gatewayHost: gateway,
          gatewayPort: port,
        );

    // The mobile branch; Windows and Linux block through the system proxy.
    final mobile = !PlatformCapabilities.usesDesktopVpnRunner;

    test('without a gateway everything is blocked', () {
      final config = block();
      final route = config['route'] as Map;
      expect(route['final'], 'block');
      expect(route.containsKey('rules'), isFalse);
      expect(config.containsKey('dns'), isFalse);
      expect((config['outbounds'] as List).map((o) => (o as Map)['type']), [
        'block',
      ]);
    }, skip: !mobile);

    test('only the gateway name on its port leaves, dialled by name', () {
      final config = block(gateway: 'gateway.example.test', port: 8443);
      final route = config['route'] as Map;
      expect(route['final'], 'block');
      final rules = (route['rules'] as List).cast<Map>();
      expect(rules.first, {'protocol': 'dns', 'action': 'hijack-dns'});
      expect(rules.last, {
        'domain': ['gateway.example.test'],
        'port': [8443],
        'outbound': 'direct',
      });
      final tun = (config['inbounds'] as List).first as Map;
      expect(tun['sniff'], isTrue);
      // A connection naming the gateway reaches the gateway, not the address
      // it was opened to.
      expect(tun['sniff_override_destination'], isTrue);
      final dns = config['dns'] as Map;
      expect(dns['final'], 'dns-refused');
      expect((dns['rules'] as List).single, {
        'domain': ['gateway.example.test'],
        'server': 'dns-direct',
      });
    }, skip: !mobile);

    test('a gateway given by address is matched by address', () {
      final config = block(gateway: '203.0.113.7');
      final rules = ((config['route'] as Map)['rules'] as List).cast<Map>();
      expect(rules.single, {
        'ip_cidr': ['203.0.113.7/32'],
        'port': [443],
        'outbound': 'direct',
      });
      expect(config.containsKey('dns'), isFalse);
    }, skip: !mobile);

    test('the block profile proxy needs this install\'s credentials', () {
      final mixed = _mixed(block(gateway: 'gateway.example.test'));
      expect(mixed['listen_port'], access.port);
      expect(mixed['users'], isNotEmpty);
    }, skip: !mobile);
  });
}
