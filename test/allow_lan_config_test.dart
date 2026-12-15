import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:erebrus_vpn/platform/platform_capabilities.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// Node-style bundle with a WG endpoint and both carriers, so every transport
// can be built.
final _bundle = CredentialBundle.fromJson({
  'wireguard': {
    'server_public_key': base64Encode(List<int>.filled(32, 2)),
    'endpoint': '203.0.113.10:51820',
    'address': '10.0.0.7/32, fd00:64:64::7/128',
    'dns': '10.0.0.1',
  },
  'vless_uri':
      'vless://b831381d-6324-4d53-ad4f-8cda48b30811@203.0.113.10:8443?security=reality&pbk=AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM&sid=0123abcd#node',
  'hysteria2_uri': 'hysteria2://pw@203.0.113.10:4443?#node',
  'singbox_profile': {
    'endpoints': [
      {
        'type': 'wireguard',
        'tag': 'wg-out',
        'address': ['10.0.0.7/32'],
        'private_key': 'REPLACE_WITH_CLIENT_PRIVATE_KEY',
        'peers': [
          {
            'address': '127.0.0.1',
            'port': 51820,
            'public_key': 'srv',
            'allowed_ips': ['0.0.0.0/0'],
          },
        ],
        'detour': 'carrier-vless',
      },
    ],
    'outbounds': [
      {
        'type': 'vless',
        'tag': 'carrier-vless',
        'server': '203.0.113.10',
        'server_port': 8443,
      },
      {
        'type': 'hysteria2',
        'tag': 'carrier-hysteria2',
        'server': '203.0.113.10',
        'server_port': 4443,
        'password': 'pw',
        'tls': {'enabled': true, 'server_name': 'example.com'},
      },
    ],
    'route': {'final': 'wg-out'},
  },
});

final _key = base64Encode(List<int>.filled(32, 1));

Map<String, dynamic> _build(Transport t, {required bool allowLan}) =>
    SingboxConfigBuilder.build(
      bundle: _bundle,
      transport: t,
      clientPrivateKey: _key,
      allowLan: allowLan,
    );

bool _hasTun(Map<String, dynamic> cfg) =>
    (cfg['inbounds'] as List).cast<Map>().any((i) => i['type'] == 'tun');

Map _tun(Map<String, dynamic> cfg) => (cfg['inbounds'] as List)
    .cast<Map>()
    .singleWhere((i) => i['type'] == 'tun');

List<Map> _rules(Map<String, dynamic> cfg) =>
    ((cfg['route'] as Map)['rules'] as List).cast<Map>();

/// IPv4 CIDR → (first, last) address as integers.
(int, int) _span(String cidr) {
  final [ip, bits] = cidr.split('/');
  final v = ip.split('.').fold(0, (a, o) => (a << 8) | int.parse(o));
  final size = 1 << (32 - int.parse(bits));
  return (v, v + size - 1);
}

int _ip(String ip) => _span('$ip/32').$1;

bool _covers(List<String> cidrs, String ip) => cidrs
    .where((c) => !c.contains(':'))
    .map(_span)
    .any((s) => s.$1 <= _ip(ip) && _ip(ip) <= s.$2);

void main() {
  group('Allow LAN access on', () {
    for (final t in Transport.values) {
      test('${t.name}: TUN excludes LAN ranges and routes private direct', () {
        final cfg = _build(t, allowLan: true);
        final excludes = (_tun(cfg)['route_exclude_address'] as List)
            .cast<String>();
        expect(excludes, SingboxConfigBuilder.lanExcludeAddresses);
        for (final r in [
          '10.0.0.0/8',
          '192.168.0.0/16',
          '169.254.0.0/16',
          '224.0.0.0/4',
          'fc00::/7',
          'fe80::/10',
          'ff00::/8',
        ]) {
          expect(excludes, contains(r));
        }
        final rules = _rules(cfg);
        final hijack = rules.indexWhere((r) => r['action'] == 'hijack-dns');
        final private = rules.indexWhere((r) => r['ip_is_private'] == true);
        expect(private, greaterThan(hijack), reason: 'DNS capture runs first');
        expect(rules[private]['outbound'], 'direct');
        expect((cfg['route'] as Map)['final'], 'wg-out');
        final outbounds = (cfg['outbounds'] as List).cast<Map>();
        expect(outbounds.any((o) => o['tag'] == 'direct'), isTrue);
      });
    }

    test('172.16.0.0/12 is excluded except the TUN /30 and its DNS', () {
      final excludes = SingboxConfigBuilder.lanExcludeAddresses;
      // The TUN network stays routed into the tunnel.
      for (final ip in [
        '172.19.0.0',
        '172.19.0.1',
        '172.19.0.2',
        '172.19.0.3',
      ]) {
        expect(_covers(excludes, ip), isFalse, reason: ip);
      }
      expect(SingboxConfigBuilder.tunAddress, '172.19.0.1/30');
      expect(SingboxConfigBuilder.tunDnsAddress, '172.19.0.2');
      // Everything else in 172.16/12 is excluded, with no overlap.
      final v4 = excludes.where((c) => c.startsWith('172.')).map(_span).toList()
        ..sort((a, b) => a.$1.compareTo(b.$1));
      var excluded = 0;
      for (var i = 0; i < v4.length; i++) {
        excluded += v4[i].$2 - v4[i].$1 + 1;
        if (i > 0) expect(v4[i].$1, greaterThan(v4[i - 1].$2));
      }
      expect(excluded, (1 << 20) - 4);
      for (final ip in [
        '172.16.0.1',
        '172.18.255.255',
        '172.19.0.4',
        '172.19.255.255',
        '172.31.255.254',
      ]) {
        expect(_covers(excludes, ip), isTrue, reason: ip);
      }
      expect(_covers(excludes, '172.32.0.1'), isFalse);
      expect(_covers(excludes, '172.15.255.255'), isFalse);
      // Public and CGNAT (WireGuard interface) space stays in the tunnel.
      for (final ip in ['8.8.8.8', '1.1.1.1', '100.64.0.8', '203.0.113.10']) {
        expect(_covers(excludes, ip), isFalse, reason: ip);
      }
      expect(_covers(excludes, '192.168.1.20'), isTrue);
    });

    test('kill switch keeps LAN routes off but blocks everything else', () {
      final cfg = SingboxConfigBuilder.killSwitchBlockConfig(allowLan: true);
      if (PlatformCapabilities.usesDesktopVpnRunner) {
        // Windows and Linux block at the local proxy, with no TUN to exclude
        // routes from: LAN traffic never goes through the proxy.
        expect(_hasTun(cfg), isFalse);
      } else {
        expect(
          _tun(cfg)['route_exclude_address'],
          SingboxConfigBuilder.lanExcludeAddresses,
        );
      }
      expect((cfg['route'] as Map)['final'], 'block');
      expect((cfg['route'] as Map)['rules'], isNull);
      expect((cfg['outbounds'] as List).cast<Map>().map((o) => o['type']), [
        'block',
      ]);
    });

    test('desktop proxy mode still routes private destinations direct', () {
      final cfg = SingboxConfigBuilder.build(
        bundle: _bundle,
        transport: Transport.wireguard,
        clientPrivateKey: _key,
        useSystemTunnel: false,
        allowLan: true,
      );
      expect((cfg['inbounds'] as List).any((i) => i['type'] == 'tun'), isFalse);
      expect(_rules(cfg).any((r) => r['ip_is_private'] == true), isTrue);
    });
  });

  group('Allow LAN access off (strict full tunnel)', () {
    for (final t in Transport.values) {
      test('${t.name}: no exclusions, private traffic stays in the tunnel', () {
        final cfg = _build(t, allowLan: false);
        expect(_tun(cfg).containsKey('route_exclude_address'), isFalse);
        expect(_rules(cfg).any((r) => r.containsKey('ip_is_private')), isFalse);
        expect((cfg['route'] as Map)['final'], 'wg-out');
      });
    }

    test('builder and kill switch default to a strict full tunnel', () {
      final cfg = SingboxConfigBuilder.build(
        bundle: _bundle,
        transport: Transport.wireguard,
        clientPrivateKey: _key,
      );
      expect(_tun(cfg).containsKey('route_exclude_address'), isFalse);
      final ks = SingboxConfigBuilder.killSwitchBlockConfig();
      if (PlatformCapabilities.usesDesktopVpnRunner) {
        expect(_hasTun(ks), isFalse);
      } else {
        expect(_tun(ks).containsKey('route_exclude_address'), isFalse);
      }
    });
  });

  // The pinned sing-box (1.11.15) rejects unknown fields at decode, so run the
  // bundled engine's `check` on every generated shape it can find.
  final binary = _bundledSingBox();
  for (final allowLan in [true, false]) {
    test(
      'bundled sing-box accepts generated configs (allowLan: $allowLan)',
      () async {
        final dir = await Directory.systemTemp.createTemp('erebrus-lan-');
        addTearDown(() => dir.delete(recursive: true));
        final configs = {
          for (final t in Transport.values)
            t.name: _build(t, allowLan: allowLan),
          'killSwitch': SingboxConfigBuilder.killSwitchBlockConfig(
            allowLan: allowLan,
          ),
        };
        for (final MapEntry(:key, :value) in configs.entries) {
          final file = File(p.join(dir.path, '$key.json'));
          await file.writeAsString(jsonEncode(value));
          final result = await Process.run(binary!.path, [
            'check',
            '-c',
            file.path,
          ]);
          expect(
            result.exitCode,
            0,
            reason: '$key: ${result.stderr}${result.stdout}',
          );
        }
      },
      skip: binary == null ? 'no bundled sing-box for this host' : false,
    );
  }
}

File? _bundledSingBox() {
  final dir = switch (Abi.current()) {
    Abi.macosArm64 => 'darwin-arm64',
    Abi.macosX64 => 'darwin-amd64',
    Abi.linuxX64 => 'linux-amd64',
    Abi.windowsX64 => 'windows-amd64',
    _ => null,
  };
  if (dir == null) return null;
  final file = File(
    p.join(
      Directory.current.path,
      'bin',
      'sing-box',
      dir,
      Platform.isWindows ? 'sing-box.exe' : 'sing-box',
    ),
  );
  return file.existsSync() ? file : null;
}
