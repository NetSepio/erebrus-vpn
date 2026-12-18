import 'package:erebrus_vpn/vpn/concurrent_route_plan.dart';
import 'package:erebrus_vpn/vpn/network_route_ownership.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  NetworkRouteOwnership ownership() =>
      NetworkRouteOwnership(enabled: () => true);

  PrivateTunnelSpec spec(String id, String prefix) => PrivateTunnelSpec(
    networkId: id,
    prefixes: [prefix],
    peerPublicKey: 'cHVibGljLWtleS1iYXNlNjQ=',
    endpointHost: '203.0.113.10',
    endpointPort: 51820,
    clientPrivateKey: 'cHJpdmF0ZS1rZXk=',
    address: '100.96.1.2/32',
  );

  test('a null plan leaves the public route order unchanged', () {
    final ownershipTable = ownership();
    expect(
      planFromOwnership(
        ownership: ownershipTable,
        enabled: false,
        specs: [spec('net-a', '100.96.1.0/24')],
      ),
      isNull,
    );
    expect(
      planFromOwnership(
        ownership: ownershipTable,
        enabled: true,
        specs: const [],
      ),
      isNull,
    );
  });

  test('two private networks and one exit keep their prefixes', () {
    final table = ownership();
    table.attachPrivateNetwork(
      networkId: 'net-a',
      prefixes: ['100.96.1.0/24'],
    );
    table.attachPrivateNetwork(
      networkId: 'net-b',
      prefixes: ['100.96.2.0/24'],
    );
    table.setInternetExit('exit-1');
    final plan = planFromOwnership(
      ownership: table,
      enabled: true,
      specs: [spec('net-a', '100.96.1.0/24'), spec('net-b', '100.96.2.0/24')],
    );
    expect(plan, isNotNull);
    expect(plan!.internetExitId, 'exit-1');
    expect(plan.tunnels.map((tunnel) => tunnel.tag), ['pn-net-a', 'pn-net-b']);
    expect(plan.rejectedPrefixes, isEmpty);
    final rules = plan.pinnedRouteRules();
    expect(rules[0]['outbound'], 'pn-net-a');
    expect(rules[1]['outbound'], 'pn-net-b');
    expect(rules[2]['domain_suffix'], ['.erebrus.internal']);
    expect(plan.privateDnsRule()!['action'], 'reject');
    expect(plan.endpointMaps().first.containsKey('private_key'), isTrue);

    table.disconnectNetwork('net-a');
    final after = planFromOwnership(
      ownership: table,
      enabled: true,
      specs: [spec('net-b', '100.96.2.0/24')],
    );
    expect(after!.tunnels.single.networkId, 'net-b');
    expect(after.internetExitId, 'exit-1');
  });

  test('a prefix without a tunnel is rejected and not given to the exit', () {
    final table = ownership();
    table.attachPrivateNetwork(
      networkId: 'net-a',
      prefixes: ['100.96.1.0/24'],
    );
    table.setInternetExit('exit-1');
    final plan = planFromOwnership(
      ownership: table,
      enabled: true,
      specs: const [],
    );
    expect(plan!.tunnels, isEmpty);
    expect(plan.rejectedPrefixes, ['100.96.1.0/24']);
    expect(plan.pinnedRouteRules().first['action'], 'reject');
    expect(plan.privateDnsRule()!['server'], isNot('dns-direct'));
  });

  test('the config builder inserts private rules after the ingress reject', () {
    final table = ownership();
    table.attachPrivateNetwork(
      networkId: 'net-a',
      prefixes: ['100.96.1.0/24'],
    );
    final plan = planFromOwnership(
      ownership: table,
      enabled: true,
      specs: [spec('net-a', '100.96.1.0/24')],
    );
    final config = SingboxConfigBuilder.build(
      bundle: _bundle(),
      transport: Transport.wireguard,
      clientPrivateKey: 'Y2xpZW50LWtleQ==',
      concurrent: plan,
    );
    final rules = (config['route'] as Map)['rules'] as List;
    final rejectAt = rules.indexWhere(
      (rule) =>
          rule is Map &&
          rule['action'] == 'reject' &&
          (rule['inbound'] as List?)?.contains('wg-out') == true,
    );
    final privateAt = rules.indexWhere(
      (rule) =>
          rule is Map &&
          (rule['ip_cidr'] as List?)?.contains('100.96.1.0/24') == true,
    );
    final loopbackAt = rules.indexWhere(
      (rule) =>
          rule is Map &&
          (rule['ip_cidr'] as List?)?.contains('127.0.0.0/8') == true,
    );
    expect(rejectAt, greaterThanOrEqualTo(0));
    expect(privateAt, greaterThan(rejectAt));
    expect(loopbackAt, greaterThan(privateAt));
    final endpoints = config['endpoints'] as List;
    expect(
      endpoints.where((endpoint) => endpoint['tag'] == 'pn-net-a'),
      hasLength(1),
    );
    expect((config['route'] as Map)['final'], 'wg-out');
  });
}

CredentialBundle _bundle() {
  return CredentialBundle(
    serverPublicKey: 'c2VydmVyLXB1YmxpYy1rZXk=',
    endpoint: '203.0.113.8:51820',
    address: '10.7.0.2/32',
    dns: '10.7.0.1',
    vlessUri: '',
    hysteria2Uri: '',
    singboxProfile: const {},
  );
}
