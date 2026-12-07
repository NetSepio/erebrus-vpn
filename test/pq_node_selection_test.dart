import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:erebrus_vpn/vpn/gateway_client.dart';
import 'package:erebrus_vpn/vpn/gateway_controller.dart';
import 'package:erebrus_vpn/vpn/pq/pq_models.dart';
import 'package:erebrus_vpn/vpn/pq/pq_services.dart';
import 'package:erebrus_vpn/vpn/pq/quantum_policy_store.dart';
import 'package:erebrus_vpn/vpn/singbox_engine.dart';
import 'package:erebrus_vpn/vpn/vpn_controller.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';

/// G4 on the client: under a `required` workspace policy the node lists offer
/// only nodes that can take a sealed PSK. The org list comes from the
/// gateway's management view, which keeps classical nodes.

class _IdleEngine implements SingboxEngine {
  @override
  Stream<VpnStage> get onStage => const Stream.empty();
  @override
  Stream<VpnStats> get onStats => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeGatewayClient extends GatewayClient {
  _FakeGatewayClient({required this.public, required this.org})
    : super(baseUrl: 'https://gateway.test');

  final List<VpnNode> public;
  final List<VpnNode> org;

  @override
  Future<List<VpnNode>> fetchNodes() async => public;
  @override
  Future<List<VpnOrg>> fetchOrgs() async => const [
    VpnOrg(name: 'Acme', slug: 'acme'),
  ];
  @override
  Future<List<VpnNode>> fetchOrgNodes() async => org;
}

const _acme = VpnNodeOrg(name: 'Acme', slug: 'acme');

VpnNode _node(String id, {required bool pq, bool private = false}) => VpnNode(
  id: id,
  name: id,
  region: 'US',
  did: '',
  protocols: const ['wireguard'],
  loadPct: 10,
  accessMode: private ? 'private' : 'public',
  org: private ? _acme : null,
  pqCapable: pq,
  pq: pq
      ? const NodePqCapability(
          version: NodePqCapability.supportedVersion,
          pskRecipient: '${NodePqCapability.recipientPrefix}qpzry9x8',
          pskRecipientSig: 'sig',
          nodeWgPublicKey: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        )
      : null,
);

const _required = QuantumPolicy(
  policyVersion: 2,
  quantumMode: 'required',
  requireSealedDrop: false,
  allowLocalPlaintext: true,
);

List<String> _ids(List<VpnNode> nodes) => nodes.map((n) => n.id).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late VpnController vpn;
  late GatewayController gateway;

  Future<void> start({
    required List<VpnNode> public,
    required List<VpnNode> org,
  }) async {
    vpn = Get.put(VpnController(engine: _IdleEngine()));
    gateway = Get.put(
      GatewayController(
        client: _FakeGatewayClient(public: public, org: org),
      ),
    );
    await gateway.refreshNodes();
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    Get.testMode = true;
    PqServices.policy = QuantumPolicyStore();
  });

  tearDown(() {
    gateway.onClose();
    vpn.onClose();
    Get.reset();
  });

  final pqPublic = _node('pq-public', pq: true);
  final classicPublic = _node('classic-public', pq: false);
  final pqPrivate = _node('pq-private', pq: true, private: true);
  final classicPrivate = _node('classic-private', pq: false, private: true);

  test('preferred: every online node is offered', () async {
    await start(
      public: [classicPublic, pqPublic],
      org: [classicPrivate, pqPrivate],
    );
    expect(_ids(gateway.publicNodes), ['classic-public', 'pq-public']);
    expect(_ids(gateway.orgNodes), ['classic-private', 'pq-private']);
    expect(gateway.nodes, hasLength(4));
  });

  test('required: only nodes that can take a sealed PSK are offered', () async {
    await PqServices.policy.apply(_required);
    await start(
      public: [classicPublic, pqPublic],
      org: [classicPrivate, pqPrivate],
    );
    expect(_ids(gateway.publicNodes), ['pq-public']);
    expect(_ids(gateway.orgNodes), ['pq-private']);
    expect(_ids(gateway.nodes), ['pq-public', 'pq-private']);
    expect(vpn.selectedNode.value?.id, 'pq-public');
    expect(gateway.warning.value, isNull);
  });

  test(
    'a policy that becomes required replaces a classical selection',
    () async {
      await start(public: [classicPublic], org: [classicPrivate, pqPrivate]);
      vpn.selectNode(classicPrivate);
      expect(gateway.nodes, hasLength(3));

      await PqServices.policy.apply(_required);
      await Future<void>.delayed(Duration.zero);
      expect(_ids(gateway.nodes), ['pq-private']);
      expect(vpn.selectedNode.value?.id, 'pq-private');
    },
  );

  test('required with no capable node says why the list is empty', () async {
    await PqServices.policy.apply(_required);
    await start(public: [classicPublic], org: [classicPrivate]);
    expect(gateway.nodes, isEmpty);
    expect(gateway.warning.value, contains('post-quantum'));
  });

  test('the empty post-quantum warning clears when a capable node is offered', () async {
    await PqServices.policy.apply(_required);
    await start(public: [classicPublic], org: [classicPrivate]);
    expect(gateway.warning.value, contains('post-quantum'));

    await PqServices.policy.apply(QuantumPolicy.defaults);
    await Future<void>.delayed(Duration.zero);
    expect(gateway.nodes, isNotEmpty);
    expect(gateway.warning.value, isNull);
  });
}
