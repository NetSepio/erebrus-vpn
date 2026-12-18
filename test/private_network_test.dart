import 'package:erebrus_vpn/settings/app_settings_controller.dart';
import 'package:erebrus_vpn/vpn/private_network_client.dart';
import 'package:erebrus_vpn/vpn/private_network_controller.dart';
import 'package:erebrus_vpn/vpn/private_network_flag.dart';
import 'package:erebrus_vpn/vpn/private_network_models.dart';
import 'package:erebrus_vpn/vpn/private_network_share.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('formats service.network.erebrus.internal and hides loopback', () {
    expect(
      formatPrivateServiceDnsName(serviceLabel: 'Files', networkLabel: 'Lab'),
      'files.lab.erebrus.internal',
    );
    expect(
      privateServiceDisplayAddress(
        serviceLabel: 'files',
        networkLabel: 'lab',
        advertised: '127.0.0.1',
      ),
      'files.lab.erebrus.internal',
    );
    expect(
      privateServiceDisplayAddress(
        serviceLabel: '127.0.0.1',
        networkLabel: 'lab',
        advertised: '127.0.0.1',
      ),
      isNot(contains('127.0.0.1')),
    );
    expect(kPrivateNetworkPathText, 'Via private node');
    expect(kPrivateNetworkPathText.toLowerCase(), isNot(contains('direct')));
    expect(kPrivateNetworkPathText.toLowerCase(), isNot(contains('relay')));

    final network = PrivateNetwork.fromJson({
      'id': 'net-1',
      'name': 'Lab',
      'dns_label': 'lab',
      'node_peer_id': '12D3KooWLab',
      'cidr_v4': '100.64.0.0/24',
      'status': 'online',
      'policy_version': 3,
      'members': [
        {
          'id': 'mem-1',
          'display_name': 'Ada',
          'dns_label': 'ada',
          'principal_type': 'user',
          'tunnel_address': '127.0.0.1',
          'state': 'active',
        },
      ],
      'services': [
        {
          'id': 'svc-1',
          'name': 'Files',
          'dns_label': 'files',
          'protocol': 'tcp',
          'port': 8080,
          'visibility': 'members',
          'address': '127.0.0.1',
        },
      ],
      'grants': [
        {
          'id': 'grant-1',
          'service_id': 'svc-1',
          'member_id': 'mem-1',
          'apply_status': 'pending',
        },
        {'id': 'grant-2', 'service_id': 'svc-1', 'status': 'online'},
      ],
    }, orgId: 'org-1');

    expect(network.orgId, 'org-1');
    expect(network.nodePeerId, '12D3KooWLab');
    expect(network.policyVersion, 3);
    expect(network.status, 'online');
    expect(network.members.single.displayTunnel, isNull);
    expect(
      network.services.single.displayAddress(network.dnsLabel),
      'files.lab.erebrus.internal',
    );
    expect(
      network.services.single.displayAddress(network.dnsLabel),
      isNot(contains('127.0.0.1')),
    );
    expect(grantApplyStatusForService(network, 'svc-1'), 'pending');
    expect(network.grants[1].applyStatus, isNull);
    expect(
      readGrantApplyStatus({
        'apply': {'status': 'applied'},
      }),
      'applied',
    );
    expect(readGrantApplyStatus({'status': 'saved'}), 'saved');
    expect(readGrantApplyStatus({'status': 'error'}), 'error');
    expect(readGrantApplyStatus({'status': 'online'}), isNull);
  });

  test('private networks flag defaults off', () {
    expect(kPrivateNetworksFlagName, 'EREBRUS_PRIVATE_NETWORKS');
    expect(kPrivateNetworksCompileFlag, isFalse);
    expect(privateNetworksEnabled(), isFalse);
    expect(privateNetworksEnabled(setting: false), isFalse);
    final settings = AppSettingsController();
    expect(settings.privateNetworks.value, isFalse);
    expect(
      privateNetworksEnabled(setting: settings.privateNetworks.value),
      isFalse,
    );
    expect(privateNetworksEnabled(setting: true), isTrue);
  });

  test('share stays unset until one peer and one port are explicit', () {
    expect(
      buildExplicitTunnelShare(
        enabled: false,
        peerCidr: '100.64.0.9/32',
        portText: '8080',
      ),
      isNull,
    );
    final share = buildExplicitTunnelShare(
      enabled: true,
      peerCidr: ' 100.64.0.9/32 ',
      portText: '8080',
    );
    expect(share?.peerCidr, '100.64.0.9/32');
    expect(share?.port, 8080);
    expect(
      () => buildExplicitTunnelShare(
        enabled: true,
        peerCidr: '100.64.0.9/32,100.64.0.10/32',
        portText: '8080',
      ),
      throwsA(isA<PrivateNetworkShareException>()),
    );
    expect(
      () => buildExplicitTunnelShare(
        enabled: true,
        peerCidr: '100.64.0.9/32',
        portText: '8080-8081',
      ),
      throwsA(isA<PrivateNetworkShareException>()),
    );
    expect(
      () => buildExplicitTunnelShare(
        enabled: true,
        peerCidr: '127.0.0.1/32',
        portText: '8080',
      ),
      throwsA(isA<PrivateNetworkShareException>()),
    );
  });

  test('flag off does not call the private network client', () async {
    var calls = 0;
    final controller = PrivateNetworkController(
      api: _CountingApi(() => calls++),
      enabledOverride: () => false,
    );
    expect(controller.share.value, isNull);
    await controller.loadNetworks(const ['org-1']);
    await controller.openNetwork('org-1', 'net-1');
    controller.shareOne(peerCidr: '100.64.0.9/32', portText: '8080');
    expect(calls, 0);
    expect(controller.networks, isEmpty);
    expect(controller.share.value, isNull);
    expect(PrivateNetworkPaths.list('org/1'), '/api/v2/orgs/org%2F1/networks');
    expect(
      PrivateNetworkPaths.detail('org-1', 'net 1'),
      '/api/v2/orgs/org-1/networks/net%201',
    );
  });
}

class _CountingApi implements PrivateNetworkApi {
  _CountingApi(this.onCall);
  final void Function() onCall;

  @override
  Future<PrivateNetwork> getNetwork(String orgId, String networkId) async {
    onCall();
    throw StateError('client called');
  }

  @override
  Future<List<PrivateNetwork>> listNetworks(String orgId) async {
    onCall();
    throw StateError('client called');
  }
}
