import 'dart:convert';

import 'package:erebrus_vpn/auth/auth_repository.dart';
import 'package:erebrus_vpn/auth/session_transport.dart';
import 'package:erebrus_vpn/vpn/gateway_client.dart';
import 'package:erebrus_vpn/vpn/pq/pq_feature_flags.dart';
import 'package:erebrus_vpn/vpn/pq/pq_models.dart';
import 'package:erebrus_vpn/vpn/pq/psk_sealer.dart';
import 'package:erebrus_vpn/vpn/pq/psk_store.dart';
import 'package:erebrus_vpn/vpn/pq/quantum_policy_store.dart';
import 'package:erebrus_vpn/vpn/pq/sealed_provisioner.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

// Erebrus Quantum, VPN side (docs/PQ_PLAN.md V2–V4). The SealPSK cryptography
// itself is tested in Go (native/erebruspq); these tests cover what Dart does
// with its result.

const _nodeWgKey = '6RfVDGZnJs4BJSzRk+iR8Ta1ftSMSnEC5fGwSbw7RkM=';
const _recipient = 'age1pq1example';
const _psk = 'cHNrLXRlc3QtdmFsdWUtMzItYnl0ZXMtbG9uZy0tLS0=';

Map<String, dynamic> _nodeJson({
  bool pqCapable = true,
  Map<String, dynamic>? pq,
  bool omitPq = false,
}) => {
  'node_id': 'node-1',
  'name': 'erebrus-nexus',
  'protocols': ['wireguard', 'vless-reality'],
  'status': 'online',
  'pq_capable': pqCapable,
  'capabilities': {
    if (!omitPq)
      'pq':
          pq ??
          {
            'v': 1,
            'psk_recipient': _recipient,
            'psk_recipient_sig': 'c2ln',
            'api_tls_spki_sha256': '',
          },
  },
  'endpoints': {
    'wireguard': {
      'host': '203.0.113.10',
      'port': 51820,
      'public_key': _nodeWgKey,
    },
  },
};

Map<String, dynamic> _bundleJson({bool sealed = false}) => {
  'wireguard': {
    'server_public_key': _nodeWgKey,
    'endpoint': '203.0.113.10:51820',
    'address': '10.0.0.7/32',
    'dns': '1.1.1.1',
    if (sealed) 'psk_mode': 'sealed',
  },
  'vless_uri': 'vless://uuid@203.0.113.10:8443?security=reality#node',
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
      },
    ],
    'route': {'final': 'wg-out'},
  },
};

CredentialBundle _bundle({bool sealed = false}) =>
    CredentialBundle.fromJson(_bundleJson(sealed: sealed));

const _required = QuantumPolicy(
  policyVersion: 3,
  quantumMode: 'required',
  requireSealedDrop: true,
  allowLocalPlaintext: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('C4 VPN label', () {
    test('pq_psk only while connected, healthy and proven', () {
      for (final connected in [true, false]) {
        for (final healthy in [true, false]) {
          for (final proven in [true, false]) {
            final label = computeVpnPqLabel(
              connected: connected,
              healthy: healthy,
              sealedPskProven: proven,
              blockedReason: null,
            );
            expect(
              label,
              connected && healthy && proven
                  ? VpnPqLabel.pqPsk
                  : VpnPqLabel.classical,
              reason: 'connected=$connected healthy=$healthy proven=$proven',
            );
          }
        }
      }
    });

    test('a block reason wins unless a proven tunnel is still up', () {
      expect(
        computeVpnPqLabel(
          connected: false,
          healthy: false,
          sealedPskProven: false,
          blockedReason: PqReason.sealedRequired,
        ),
        VpnPqLabel.blocked,
      );
      expect(
        computeVpnPqLabel(
          connected: true,
          healthy: false,
          sealedPskProven: true,
          blockedReason: PqReason.pqUnavailable,
        ),
        VpnPqLabel.blocked,
      );
      // A refused attempt that left a proven tunnel running does not relabel
      // it.
      expect(
        computeVpnPqLabel(
          connected: true,
          healthy: true,
          sealedPskProven: true,
          blockedReason: PqReason.sealedRequired,
        ),
        VpnPqLabel.pqPsk,
      );
    });

    test('under required, a tunnel that is up but not proven is blocked', () {
      for (final healthy in [true, false]) {
        for (final proven in [true, false]) {
          final label = computeVpnPqLabel(
            connected: true,
            healthy: healthy,
            sealedPskProven: proven,
            blockedReason: null,
            required: true,
          );
          expect(
            label,
            healthy && proven ? VpnPqLabel.pqPsk : VpnPqLabel.blocked,
            reason: 'healthy=$healthy proven=$proven',
          );
        }
      }
      // No tunnel: nothing to label blocked.
      expect(
        computeVpnPqLabel(
          connected: false,
          healthy: false,
          sealedPskProven: false,
          blockedReason: null,
          required: true,
        ),
        VpnPqLabel.classical,
      );
    });

    test('wire strings are the contract strings', () {
      expect(VpnPqLabel.values.map((l) => l.wire), [
        'pq_psk',
        'classical',
        'blocked',
      ]);
    });
  });

  group('C1 node capability', () {
    test('parses capabilities.pq and the WireGuard key verbatim', () {
      final node = VpnNode.fromJson(_nodeJson());
      expect(node.pqCapable, isTrue);
      expect(node.pq, isNotNull);
      expect(node.pq!.version, 1);
      expect(node.pq!.pskRecipient, _recipient);
      expect(node.pq!.pskRecipientSig, 'c2ln');
      expect(node.pq!.nodeWgPublicKey, _nodeWgKey);
      expect(node.pq!.isComplete, isTrue);
      expect(node.offersSealedPsk, isTrue);
    });

    test('not offered when the gateway did not verify the node', () {
      final node = VpnNode.fromJson(_nodeJson(pqCapable: false));
      expect(node.pq, isNotNull);
      expect(node.offersSealedPsk, isFalse);
    });

    test('no pq object, or no recipient, means no capability', () {
      expect(VpnNode.fromJson(_nodeJson(omitPq: true)).pq, isNull);
      expect(
        VpnNode.fromJson(_nodeJson(pq: {'v': 1, 'psk_recipient': ''})).pq,
        isNull,
      );
      // An older gateway: no pq_capable at all.
      final legacy = _nodeJson()..remove('pq_capable');
      expect(VpnNode.fromJson(legacy).offersSealedPsk, isFalse);
    });

    test('incomplete or unknown versions are not offered', () {
      for (final pq in [
        {'v': 2, 'psk_recipient': _recipient, 'psk_recipient_sig': 'c2ln'},
        {'v': 1, 'psk_recipient': 'age1notpq', 'psk_recipient_sig': 'c2ln'},
        {'v': 1, 'psk_recipient': _recipient, 'psk_recipient_sig': ''},
        {'psk_recipient': _recipient, 'psk_recipient_sig': 'c2ln'},
      ]) {
        final node = VpnNode.fromJson(_nodeJson(pq: pq));
        expect(node.offersSealedPsk, isFalse, reason: '$pq');
      }
      final noWgKey = _nodeJson();
      (noWgKey['endpoints'] as Map).remove('wireguard');
      expect(VpnNode.fromJson(noWgKey).offersSealedPsk, isFalse);
    });
  });

  group('C3 quantum policy', () {
    test('parses the contract object', () {
      final p = QuantumPolicy.fromJson({
        'policy_version': 7,
        'quantum_mode': 'preferred',
        'require_sealed_drop': false,
        'allow_local_plaintext': true,
      });
      expect(p.policyVersion, 7);
      expect(p.isRequired, isFalse);
      expect(p.requireSealedDrop, isFalse);
      expect(p.allowLocalPlaintext, isTrue);
      expect(QuantumPolicy.fromJson(p.toJson()), p);
    });

    test('unknown mode and missing flags read as the strict values', () {
      final p = QuantumPolicy.fromJson({'quantum_mode': 'paranoid'});
      expect(p.isRequired, isTrue);
      expect(p.quantumMode, 'required');
      expect(p.requireSealedDrop, isTrue);
      expect(p.allowLocalPlaintext, isFalse);
      final empty = QuantumPolicy.fromJson(const {});
      expect(empty.isRequired, isTrue);
      expect(empty.allowLocalPlaintext, isFalse);
    });

    test('a profile without quantum_policy is an older gateway', () {
      expect(QuantumPolicy.fromProfileJson({'name': 'x'}), isNull);
      expect(
        QuantumPolicy.fromProfileJson({
          'quantum_policy': {'quantum_mode': 'required'},
        })!.isRequired,
        isTrue,
      );
      expect(QuantumPolicy.defaults.isRequired, isFalse);
      expect(QuantumPolicy.defaults.allowLocalPlaintext, isTrue);
    });
  });

  group('V4 feature flags', () {
    test('off unless the platform is listed', () {
      expect(
        PqFeatureFlags.isEnabled(platform: 'android', platforms: ''),
        isFalse,
      );
      expect(
        PqFeatureFlags.isEnabled(platform: 'android', platforms: 'android'),
        isTrue,
      );
      expect(
        PqFeatureFlags.isEnabled(platform: 'ios', platforms: ' Android , IOS '),
        isTrue,
      );
      expect(
        PqFeatureFlags.isEnabled(platform: 'macos', platforms: 'android,ios'),
        isFalse,
      );
    });

    test('platforms without a bridge stay off whatever the list says', () {
      for (final p in ['windows', 'linux', 'web']) {
        expect(
          PqFeatureFlags.isEnabled(platform: p, platforms: p),
          isFalse,
          reason: p,
        );
      }
    });

    test('this test build enables nothing', () {
      expect(PqFeatureFlags.sealedPskEnabled, isFalse);
    });
  });

  group('V2 credential bundle', () {
    test('reads psk_mode; the PSK only rides in memory', () {
      final sealed = _bundle(sealed: true);
      expect(sealed.isSealed, isTrue);
      expect(sealed.installsSealedPsk, isFalse);
      final withPsk = sealed.withLocalPsk(_psk);
      expect(withPsk.installsSealedPsk, isTrue);
      final json = jsonEncode(withPsk.toJson());
      expect(json, isNot(contains(_psk)));
      expect(json, isNot(contains('pre_shared_key')));
      expect(withPsk.toJson()['wireguard']['psk_mode'], 'sealed');
      // A round trip through the cache format loses the PSK on purpose.
      final reread = CredentialBundle.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
      );
      expect(reread.isSealed, isTrue);
      expect(reread.localPsk, isNull);
    });

    test('a classical bundle never installs a PSK, even if handed one', () {
      final classical = _bundle().withLocalPsk(_psk);
      expect(classical.isSealed, isFalse);
      expect(classical.installsSealedPsk, isFalse);
      expect(classical.toJson()['wireguard'].containsKey('psk_mode'), isFalse);
    });

    Map<String, dynamic> peerOf(Map<String, dynamic> cfg) =>
        (((cfg['endpoints'] as List).first as Map)['peers'] as List).first
            as Map<String, dynamic>;

    for (final transport in Transport.values) {
      test('${transport.name}: PSK in the peer only when installed', () {
        final sealed = SingboxConfigBuilder.build(
          bundle: _bundle(sealed: true).withLocalPsk(_psk),
          transport: transport,
          clientPrivateKey: 'PRIV',
        );
        expect(peerOf(sealed)['pre_shared_key'], _psk);

        for (final b in [
          _bundle(),
          _bundle().withLocalPsk(_psk),
          _bundle(sealed: true),
        ]) {
          final cfg = SingboxConfigBuilder.build(
            bundle: b,
            transport: transport,
            clientPrivateKey: 'PRIV',
          );
          expect(peerOf(cfg).containsKey('pre_shared_key'), isFalse);
        }
      });
    }
  });

  group('gateway client sealed calls', () {
    test('createSealedClient sends wg_psk_sealed and never a PSK', () async {
      final sessions = _RecordingSessions();
      final client = GatewayClient(
        baseUrl: 'https://gateway.test',
        sessions: sessions,
      );
      final bundle = await client.createSealedClient(
        nodeId: 'node-1',
        wgPublicKey: 'client-key',
        name: 'Laptop',
        wgPskSealed: 'U0VBTEVE',
      );
      expect(bundle.isSealed, isTrue);
      final req = sessions.requests.single;
      expect(req.method, 'POST');
      expect(req.path, '/api/v2/vpn/clients');
      expect(req.body, {
        'name': 'Laptop',
        'node_id': 'node-1',
        'wg_public_key': 'client-key',
        'wg_psk_sealed': 'U0VBTEVE',
      });
      expect(req.body!.containsKey('wg_preshared_key'), isFalse);
    });

    test(
      'findClient matches the node peer id and key, skipping deleting rows',
      () async {
        // node_id on a row is the gateway's own UUID for the node; the node
        // directory's id is the peer id, which the row carries as
        // node_peer_id.
        final sessions = _RecordingSessions(
          clients: [
            {
              'id': 'a',
              'node_id': 'uuid-1',
              'node_peer_id': 'node-1',
              'wg_public_key': 'k',
              'status': 'deleting',
            },
            {
              'id': 'b',
              'node_id': 'uuid-2',
              'node_peer_id': 'node-2',
              'wg_public_key': 'k',
              'status': 'active',
            },
            {
              'id': 'c',
              'node_id': 'uuid-1',
              'node_peer_id': 'node-1',
              'wg_public_key': 'k',
              'status': 'active',
            },
          ],
        );
        final client = GatewayClient(
          baseUrl: 'https://gateway.test',
          sessions: sessions,
        );
        final row = await client.findClient(nodeId: 'node-1', wgPublicKey: 'k');
        expect(row?.id, 'c');
        expect(
          await client.findClient(nodeId: 'uuid-1', wgPublicKey: 'k'),
          isNull,
          reason: 'the gateway UUID is not the id clients know a node by',
        );
        expect(
          await client.findClient(nodeId: 'node-3', wgPublicKey: 'k'),
          isNull,
        );
      },
    );

    test('a row from a gateway without node_peer_id matches node_id', () async {
      final sessions = _RecordingSessions(
        clients: [
          {
            'id': 'c',
            'node_id': 'node-1',
            'wg_public_key': 'k',
            'status': 'active',
          },
        ],
      );
      final client = GatewayClient(
        baseUrl: 'https://gateway.test',
        sessions: sessions,
      );
      final row = await client.findClient(nodeId: 'node-1', wgPublicKey: 'k');
      expect(row?.id, 'c');
    });

    test('createClient posts without any PSK field', () async {
      final sessions = _RecordingSessions(
        createBody: _bundleJson(sealed: false),
      );
      final client = GatewayClient(
        baseUrl: 'https://gateway.test',
        sessions: sessions,
      );
      final bundle = await client.createClient(
        nodeId: 'node-1',
        wgPublicKey: 'k',
        name: 'n',
      );
      expect(bundle.isSealed, isFalse);
      final req = sessions.requests.single;
      expect(req.method, 'POST');
      expect(req.path, '/api/v2/vpn/clients');
      expect(req.body, {'name': 'n', 'node_id': 'node-1', 'wg_public_key': 'k'});
    });

    test('gateway PQ codes surface as GatewayException codes', () async {
      final sessions = _RecordingSessions(
        createStatus: 409,
        createBody: {
          'error': 'node is not pq capable',
          'code': 'PQ_UNAVAILABLE',
        },
      );
      final client = GatewayClient(
        baseUrl: 'https://gateway.test',
        sessions: sessions,
      );
      await expectLater(
        client.createSealedClient(
          nodeId: 'node-1',
          wgPublicKey: 'k',
          name: 'n',
          wgPskSealed: 's',
        ),
        throwsA(
          isA<GatewayException>()
              .having((e) => e.code, 'code', 'PQ_UNAVAILABLE')
              .having((e) => e.statusCode, 'status', 409),
        ),
      );
    });
  });

  group('V2/V3 sealed provisioner', () {
    late _FakeGateway gw;
    late PskStore store;
    late List<Map<String, String>> sealCalls;
    late Object? sealError;

    Future<SealedPsk> seal({
      required String nodeId,
      required String nodeWgPublicKey,
      required String clientWgPublicKey,
      required String pskRecipient,
      required String pskRecipientSig,
    }) async {
      sealCalls.add({
        'nodeId': nodeId,
        'nodeWgPublicKey': nodeWgPublicKey,
        'clientWgPublicKey': clientWgPublicKey,
        'pskRecipient': pskRecipient,
        'pskRecipientSig': pskRecipientSig,
      });
      if (sealError != null) throw sealError!;
      return const SealedPsk(psk: _psk, sealed: 'U0VBTEVE');
    }

    SealedPskProvisioner provisioner({
      bool enabled = true,
      QuantumPolicy policy = QuantumPolicy.defaults,
      PskStore? pskStore,
      Future<VpnNode?> Function(VpnNode node)? refreshNode,
    }) => SealedPskProvisioner(
      gateway: gw,
      seal: seal,
      pskStore: pskStore ?? store,
      sealingEnabled: () => enabled,
      policy: () => policy,
      refreshNode: refreshNode,
    );

    final pqNode = VpnNode.fromJson(_nodeJson());
    final plainNode = VpnNode.fromJson(_nodeJson(omitPq: true));

    setUp(() {
      gw = _FakeGateway();
      store = PskStore();
      sealCalls = [];
      sealError = null;
    });

    test('preferred, node without PQ: classical, nothing sealed', () async {
      final b = await provisioner().provision(
        node: plainNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isFalse);
      expect(sealCalls, isEmpty);
      expect(gw.calls, ['provision']);
    });

    test('preferred, flag off: classical even on a PQ node', () async {
      final b = await provisioner(
        enabled: false,
      ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop');
      expect(b.installsSealedPsk, isFalse);
      expect(sealCalls, isEmpty);
    });

    test(
      'required, node without PQ: blocked before any gateway call',
      () async {
        await expectLater(
          provisioner(policy: _required).provision(
            node: plainNode,
            wgPublicKey: 'client-key',
            name: 'Laptop',
          ),
          throwsA(_blocked(PqReason.pqUnavailable)),
        );
        expect(gw.calls, isEmpty);
      },
    );

    test('required, flag off: blocked', () async {
      await expectLater(
        provisioner(
          enabled: false,
          policy: _required,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
        throwsA(_blocked(PqReason.pqUnavailable)),
      );
      expect(gw.calls, isEmpty);
    });

    test('fresh sealed registration installs and stores the PSK', () async {
      final b = await provisioner().provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isTrue);
      expect(b.localPsk, _psk);
      expect(sealCalls.single, {
        'nodeId': 'node-1',
        'nodeWgPublicKey': _nodeWgKey,
        'clientWgPublicKey': 'client-key',
        'pskRecipient': _recipient,
        'pskRecipientSig': 'c2ln',
      });
      expect(gw.calls, ['find', 'createSealed']);
      expect(gw.sealedValues, ['U0VBTEVE']);
      expect(
        await store.read(nodeId: 'node-1', wgPublicKey: 'client-key'),
        _psk,
      );
    });

    test(
      'reconnect reuses a sealed peer whose PSK this device holds',
      () async {
        await store.write(
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          psk: _psk,
        );
        gw.existing = VpnClientRow(
          id: 'c1',
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          status: 'active',
        );
        gw.existingSealed = true;
        final b = await provisioner().provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        );
        expect(b.localPsk, _psk);
        expect(sealCalls, isEmpty);
        expect(gw.calls, ['find', 'fetch:c1']);
      },
    );

    for (final (what, error) in [
      (
        'a config the gateway refuses as unsealed',
        GatewayException(
          'workspace policy requires a sealed PSK',
          statusCode: 403,
          code: PqReason.sealedRequired,
        ),
      ),
      ('a peer deleted since it was listed', GatewayException('not found', statusCode: 404)),
    ]) {
      test('$what is sealed again, not blocked', () async {
        await store.write(
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          psk: 'old-psk',
        );
        gw.existing = VpnClientRow(
          id: 'c1',
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          status: 'active',
        );
        gw.fetchError = error;
        final b = await provisioner(policy: _required).provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        );
        expect(b.installsSealedPsk, isTrue);
        expect(b.localPsk, _psk);
        expect(gw.calls, ['find', 'fetch:c1', 'createSealed']);
      });
    }

    test('any other config error still fails the connect', () async {
      await store.write(nodeId: 'node-1', wgPublicKey: 'client-key', psk: _psk);
      gw.existing = VpnClientRow(
        id: 'c1',
        nodeId: 'node-1',
        wgPublicKey: 'client-key',
        status: 'active',
      );
      gw.fetchError = GatewayException('gateway down', statusCode: 503);
      await expectLater(
        provisioner().provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        ),
        throwsA(isA<GatewayException>()),
      );
      expect(gw.calls, ['find', 'fetch:c1']);
    });

    test('a classical peer is replaced by a sealed one', () async {
      gw.existing = VpnClientRow(
        id: 'c1',
        nodeId: 'node-1',
        wgPublicKey: 'client-key',
        status: 'active',
      );
      final b = await provisioner().provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isTrue);
      // Replaced in place: the gateway reuses the row, so nothing is deleted
      // first and a failed registration leaves the old peer working.
      expect(gw.calls, ['find', 'createSealed']);
    });

    test('a sealed peer whose PSK is gone is replaced, sealed again', () async {
      gw.existing = VpnClientRow(
        id: 'c1',
        nodeId: 'node-1',
        wgPublicKey: 'client-key',
        status: 'active',
      );
      gw.existingSealed = true;
      final b = await provisioner().provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isTrue);
      expect(sealCalls, hasLength(1));
      expect(gw.calls, ['find', 'createSealed']);
    });

    test('a PSK the store cannot keep is used now; next connect reseals', () async {
      final failing = provisioner(pskStore: PskStore(storage: _FailingStorage()));
      final b = await failing.provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isTrue);
      expect(b.localPsk, _psk);
      // The peer exists and is sealed, but this device holds no PSK for it.
      gw.existing = VpnClientRow(
        id: 'c1',
        nodeId: 'uuid-1',
        nodePeerId: 'node-1',
        wgPublicKey: 'client-key',
        status: 'active',
      );
      gw.existingSealed = true;
      gw.calls.clear();
      final again = await failing.provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(again.installsSealedPsk, isTrue);
      expect(sealCalls, hasLength(2));
      expect(gw.calls, ['find', 'createSealed']);
    });

    test('a failed replacement drops the PSK it was replacing', () async {
      await store.write(
        nodeId: 'node-1',
        wgPublicKey: 'client-key',
        psk: 'old-psk',
      );
      gw.existing = VpnClientRow(
        id: 'c1',
        nodeId: 'uuid-1',
        nodePeerId: 'node-1',
        wgPublicKey: 'client-key',
        status: 'active',
      );
      // The node's peer is classical, so the stored PSK is stale.
      gw.existingSealed = false;
      gw.createError = GatewayException('node down', statusCode: 502);
      await expectLater(
        provisioner().provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        ),
        throwsA(isA<GatewayException>()),
      );
      expect(gw.calls, ['find', 'fetch:c1', 'createSealed']);
      expect(
        await store.read(nodeId: 'node-1', wgPublicKey: 'client-key'),
        isNull,
      );
    });

    test(
      'signature or bridge failure: preferred falls back, nothing deleted',
      () async {
        gw.existing = VpnClientRow(
          id: 'c1',
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          status: 'active',
        );
        sealError = const PqBlockedException(PqReason.pqUnavailable, 'bad sig');
        final b = await provisioner().provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        );
        expect(b.installsSealedPsk, isFalse);
        expect(gw.calls, ['find', 'provision']);
      },
    );

    test(
      'signature or bridge failure under required: blocked, nothing changed',
      () async {
        gw.existing = VpnClientRow(
          id: 'c1',
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          status: 'active',
        );
        sealError = const PqBlockedException(PqReason.pqUnavailable, 'bad sig');
        await expectLater(
          provisioner(
            policy: _required,
          ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
          throwsA(_blocked(PqReason.pqUnavailable)),
        );
        expect(gw.calls, ['find']);
      },
    );

    test('gateway PQ_UNAVAILABLE: preferred connects classical', () async {
      gw.createError = GatewayException(
        'no',
        statusCode: 409,
        code: 'PQ_UNAVAILABLE',
      );
      final b = await provisioner().provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isFalse);
      expect(gw.calls, ['find', 'createSealed', 'provision']);
      expect(
        await store.read(nodeId: 'node-1', wgPublicKey: 'client-key'),
        isNull,
      );
    });

    test('gateway PQ_UNAVAILABLE under required: blocked', () async {
      gw.createError = GatewayException(
        'no',
        statusCode: 502,
        code: 'PQ_UNAVAILABLE',
      );
      await expectLater(
        provisioner(
          policy: _required,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
        throwsA(_blocked(PqReason.pqUnavailable)),
      );
      expect(gw.calls, ['find', 'createSealed']);
    });

    group('a seal the node refused', () {
      GatewayException refused() => GatewayException(
        'node refused the sealed PSK; fetch the node again and reseal',
        statusCode: 502,
        code: 'PQ_UNAVAILABLE',
      );
      final rotated = VpnNode.fromJson(
        _nodeJson(
          pq: {
            'v': 1,
            'psk_recipient': '${_recipient}rotated',
            'psk_recipient_sig': 'c2ln',
            'api_tls_spki_sha256': '',
          },
        ),
      );

      test('is sealed again once to the recipient the node has now', () async {
        gw.createError = refused();
        var fetched = 0;
        final b = await provisioner(
          policy: _required,
          refreshNode: (node) async {
            fetched++;
            expect(node.id, 'node-1');
            gw.createError = null;
            return rotated;
          },
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop');
        expect(b.installsSealedPsk, isTrue);
        expect(fetched, 1);
        expect(sealCalls.map((c) => c['pskRecipient']), [
          _recipient,
          '${_recipient}rotated',
        ]);
        expect(gw.calls, ['find', 'createSealed', 'find', 'createSealed']);
      });

      test('is not retried when the node advertises the same keys', () async {
        gw.createError = refused();
        await expectLater(
          provisioner(
            policy: _required,
            refreshNode: (_) async => pqNode,
          ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
          throwsA(_blocked(PqReason.pqUnavailable)),
        );
        expect(sealCalls, hasLength(1));
      });

      test('a 409 (the node cannot take one) is not retried', () async {
        gw.createError = GatewayException(
          'node cannot accept a sealed PSK',
          statusCode: 409,
          code: 'PQ_UNAVAILABLE',
        );
        var fetched = 0;
        await expectLater(
          provisioner(
            policy: _required,
            refreshNode: (_) async {
              fetched++;
              return rotated;
            },
          ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
          throwsA(_blocked(PqReason.pqUnavailable)),
        );
        expect(fetched, 0);
      });
    });

    test(
      'gateway SEALED_REQUIRED blocks even with a stale preferred cache',
      () async {
        gw.createError = GatewayException(
          'sealed required',
          statusCode: 403,
          code: 'SEALED_REQUIRED',
        );
        await expectLater(
          provisioner().provision(
            node: pqNode,
            wgPublicKey: 'client-key',
            name: 'Laptop',
          ),
          throwsA(_blocked(PqReason.sealedRequired)),
        );
        expect(gw.calls, isNot(contains('provision')));
      },
    );

    test('other gateway errors pass through unchanged', () async {
      gw.createError = GatewayException(
        'limit',
        statusCode: 409,
        code: 'DEVICE_LIMIT_REACHED',
      );
      await expectLater(
        provisioner().provision(
          node: pqNode,
          wgPublicKey: 'client-key',
          name: 'Laptop',
        ),
        throwsA(
          isA<GatewayException>().having(
            (e) => e.code,
            'code',
            'DEVICE_LIMIT_REACHED',
          ),
        ),
      );
    });

    test('an unconfirmed sealed registration never installs the PSK', () async {
      gw.createReturnsSealed = false;
      final b = await provisioner().provision(
        node: pqNode,
        wgPublicKey: 'client-key',
        name: 'Laptop',
      );
      expect(b.installsSealedPsk, isFalse);
      expect(
        await store.read(nodeId: 'node-1', wgPublicKey: 'client-key'),
        isNull,
      );
      gw.calls.clear();
      await expectLater(
        provisioner(
          policy: _required,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
        throwsA(_blocked(PqReason.pqUnavailable)),
      );
    });

    test(
      'classical path: a reused sealed peer without its PSK is replaced',
      () async {
        gw.provisionSealedTimes = 1;
        gw.existing = VpnClientRow(
          id: 'c1',
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          status: 'active',
        );
        final b = await provisioner(
          enabled: false,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop');
        expect(b.isSealed, isFalse);
        expect(gw.calls, ['provision', 'create']);
      },
    );

    test(
      'classical path: a reused sealed peer with its PSK keeps it',
      () async {
        await store.write(
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          psk: _psk,
        );
        gw.provisionSealedTimes = 1;
        final b = await provisioner(
          enabled: false,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop');
        expect(b.installsSealedPsk, isTrue);
        expect(gw.calls, ['provision']);
      },
    );

    test('classical path: a peer the node keeps sealed is an error', () async {
      gw.provisionSealedTimes = 2;
      await expectLater(
        provisioner(
          enabled: false,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop'),
        throwsA(_blocked(PqReason.pqUnavailable)),
      );
    });

    test(
      'classical path drops a PSK left from an earlier sealed peer',
      () async {
        await store.write(
          nodeId: 'node-1',
          wgPublicKey: 'client-key',
          psk: _psk,
        );
        await provisioner(
          enabled: false,
        ).provision(node: pqNode, wgPublicKey: 'client-key', name: 'Laptop');
        expect(
          await store.read(nodeId: 'node-1', wgPublicKey: 'client-key'),
          isNull,
        );
      },
    );
  });

  group('PSK store', () {
    test(
      'keys by node and client key; deletes by client key and all',
      () async {
        final s = PskStore();
        await s.write(nodeId: 'n1', wgPublicKey: 'k1', psk: 'p11');
        await s.write(nodeId: 'n2', wgPublicKey: 'k1', psk: 'p21');
        await s.write(nodeId: 'n1', wgPublicKey: 'k2', psk: 'p12');
        expect(await s.read(nodeId: 'n2', wgPublicKey: 'k1'), 'p21');
        await s.deleteForClientKey('k1');
        expect(await s.read(nodeId: 'n1', wgPublicKey: 'k1'), isNull);
        expect(await s.read(nodeId: 'n2', wgPublicKey: 'k1'), isNull);
        expect(await s.read(nodeId: 'n1', wgPublicKey: 'k2'), 'p12');
        await s.deleteAll();
        expect(await s.read(nodeId: 'n1', wgPublicKey: 'k2'), isNull);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList('erebrus_pq_psk_index'), isNull);
      },
    );

    test('a macOS login-keychain PSK is copied and the login copy is deleted', () async {
      final split = _SplitKeychain();
      final key = PskStore.keyFor('n1', 'k1');
      split.legacy[key] = _psk;
      FlutterSecureStoragePlatform.instance = split;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('erebrus_pq_psk_index', [key]);
        expect(await PskStore().read(nodeId: 'n1', wgPublicKey: 'k1'), _psk);
        expect(split.legacy.containsKey(key), isFalse);
        expect(split.current[key], _psk);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        FlutterSecureStorage.setMockInitialValues({});
      }
    });

    test('the plain-preferences index never holds a PSK', () async {
      await PskStore().write(nodeId: 'n1', wgPublicKey: 'k1', psk: _psk);
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        expect(prefs.get(key).toString(), isNot(contains(_psk)));
      }
    });
  });

  group('policy store', () {
    test(
      'a failed refresh keeps the cached policy and marks it stale',
      () async {
        final s = QuantumPolicyStore();
        await s.apply(_required);
        expect(s.stale.value, isFalse);
        final p = await s.refresh(() async => throw StateError('offline'));
        expect(p, _required);
        expect(s.stale.value, isTrue);
        // A later success clears it.
        await s.refresh(() async => QuantumPolicy.defaults);
        expect(s.stale.value, isFalse);
        expect(s.policy.value, QuantumPolicy.defaults);
      },
    );

    test('a slow refresh times out into stale', () async {
      final s = QuantumPolicyStore();
      await s.apply(_required);
      await s.refresh(
        () => Future.delayed(const Duration(seconds: 1), () => null),
        timeout: const Duration(milliseconds: 10),
      );
      expect(s.stale.value, isTrue);
      expect(s.policy.value, _required);
    });

    test('the cache survives a restart', () async {
      await QuantumPolicyStore().apply(_required);
      final again = QuantumPolicyStore();
      await again.load();
      expect(again.policy.value, _required);
      expect(again.stale.value, isFalse);
    });

    test('an unreadable cache is enforced as strict and stale', () async {
      SharedPreferences.setMockInitialValues({'pq.policy.v1': '{not json'});
      final s = QuantumPolicyStore();
      await s.load();
      expect(s.policy.value.isRequired, isTrue);
      expect(s.policy.value.allowLocalPlaintext, isFalse);
      expect(s.stale.value, isTrue);
    });

    test('a profile without a policy keeps the cache, marked stale', () async {
      final s = QuantumPolicyStore();
      await s.apply(_required);
      await s.apply(null);
      expect(s.policy.value, _required);
      expect(s.stale.value, isTrue);
      final again = QuantumPolicyStore();
      await again.load();
      expect(again.policy.value, _required);
      // A real policy clears it.
      await s.apply(QuantumPolicy.defaults);
      expect(s.policy.value, QuantumPolicy.defaults);
      expect(s.stale.value, isFalse);
    });

    test('with no cache, a profile without a policy is the defaults', () async {
      final s = QuantumPolicyStore();
      await s.apply(null);
      expect(s.policy.value, QuantumPolicy.defaults);
    });

    test('a failed native write at launch keeps the cache in force, stale', () async {
      await QuantumPolicyStore().apply(_required);
      final s = QuantumPolicyStore(
        publishNative: (_) async => throw StateError('no app group'),
      );
      // main() awaits this before the first frame: it must not throw.
      await s.load();
      expect(s.policy.value, _required);
      expect(s.stale.value, isTrue);
    });

    test('clear forgets the cache and relaxes the extension', () async {
      final published = <bool>[];
      final s = QuantumPolicyStore(publishNative: (r) async => published.add(r));
      await s.apply(_required);
      await s.clear();
      expect(s.policy.value, QuantumPolicy.defaults);
      expect(s.stale.value, isFalse);
      expect(published.last, isFalse);
      final again = QuantumPolicyStore();
      await again.load();
      expect(again.policy.value, QuantumPolicy.defaults);
    });

    test('clear keeps a required policy when the cache delete does not stick', () async {
      final published = <bool>[];
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = _KeepPolicyStore({
        'flutter.pq.policy.v1': jsonEncode(_required.toJson()),
      });
      final s = QuantumPolicyStore(publishNative: (r) async => published.add(r));
      await s.load();
      await s.clear();
      expect(s.policy.value.isRequired, isTrue);
      expect(s.stale.value, isTrue);
      expect(published.last, isTrue);
    });

    test('clear still resets the policy when the native write fails', () async {
      final s = QuantumPolicyStore(publishNative: (required) async {
        if (!required) throw StateError('no app group');
      });
      await s.apply(_required);
      await s.clear();
      expect(s.policy.value, QuantumPolicy.defaults);
    });
  });

  group('PSK sealer channel', () {
    const channel = MethodChannel('dev.erebrus/singbox');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    Future<SealedPsk> callSeal() => const PskSealer().seal(
      nodeId: 'n',
      nodeWgPublicKey: _nodeWgKey,
      clientWgPublicKey: 'c',
      pskRecipient: _recipient,
      pskRecipientSig: 's',
    );

    test('passes the five strings and returns both values', () async {
      MethodCall? seen;
      messenger.setMockMethodCallHandler(channel, (call) async {
        seen = call;
        return {'psk': _psk, 'sealed': 'U0VBTEVE'};
      });
      final r = await callSeal();
      expect(seen!.method, 'sealPsk');
      expect(seen!.arguments, {
        'nodeId': 'n',
        'nodeWgPublicKey': _nodeWgKey,
        'clientWgPublicKey': 'c',
        'pskRecipient': _recipient,
        'pskRecipientSig': 's',
      });
      expect(r.psk, _psk);
      expect(r.sealed, 'U0VBTEVE');
      expect(r.toString(), isNot(contains(_psk)));
    });

    test('native errors, no plugin, or empty results fail closed', () async {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(
          code: 'SEAL_FAILED',
          message: 'erebruspq: recipient signature does not verify',
        ),
      );
      await expectLater(callSeal(), throwsA(_blocked(PqReason.pqUnavailable)));

      messenger.setMockMethodCallHandler(channel, null);
      await expectLater(callSeal(), throwsA(_blocked(PqReason.pqUnavailable)));

      messenger.setMockMethodCallHandler(
        channel,
        (_) async => {'psk': '', 'sealed': 'x'},
      );
      await expectLater(callSeal(), throwsA(_blocked(PqReason.pqUnavailable)));
    });
  });
}

Matcher _blocked(String reason) =>
    isA<PqBlockedException>().having((e) => e.reason, 'reason', reason);

class _KeepPolicyStore extends InMemorySharedPreferencesStore {
  _KeepPolicyStore(super.data) : super.withData();

  @override
  Future<bool> remove(String key) async => false;
}

class _SplitKeychain extends TestFlutterSecureStoragePlatform {
  _SplitKeychain() : super({});

  final legacy = <String, String>{};
  final current = <String, String>{};

  Map<String, String> _bucket(Map<String, String> options) =>
      options['usesDataProtectionKeychain'] == 'false' ? legacy : current;

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    _bucket(options).remove(key);
  }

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
    _bucket(options)[key] = value;
  }
}

class _Req {
  _Req(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

class _RecordingSessions extends AuthRepository {
  _RecordingSessions({
    this.clients = const [],
    this.createStatus = 201,
    this.createBody,
  }) : super(gatewayUrl: 'https://gateway.test');

  final List<Map<String, dynamic>> clients;
  final int createStatus;
  final Map<String, dynamic>? createBody;
  final requests = <_Req>[];

  @override
  Future<SessionResponse> request(
    String method,
    Uri uri, {
    String? body,
    Map<String, String>? headers,
  }) async {
    requests.add(
      _Req(
        method,
        uri.path,
        body == null ? null : (jsonDecode(body) as Map).cast<String, dynamic>(),
      ),
    );
    if (method == 'GET' && uri.path == '/api/v2/vpn/clients') {
      return SessionResponse(200, jsonEncode(clients));
    }
    if (method == 'DELETE') return SessionResponse(200, '{}');
    if (method == 'POST' && uri.path == '/api/v2/vpn/clients') {
      return SessionResponse(
        createStatus,
        jsonEncode(createBody ?? _bundleJson(sealed: true)),
      );
    }
    throw StateError('Unexpected request: $method ${uri.path}');
  }
}

/// Secure storage whose writes fail, as an OS keystore can.
class _FailingStorage extends FlutterSecureStorage {
  _FailingStorage();

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => Future.error(PlatformException(code: 'write failed'));
}

class _FakeGateway implements PqGateway {
  final calls = <String>[];
  final sealedValues = <String>[];
  VpnClientRow? existing;
  bool existingSealed = false;
  bool createReturnsSealed = true;
  GatewayException? createError;

  /// How many provisionClient calls return a sealed bundle before a
  /// classical one (models a reused sealed row).
  int provisionSealedTimes = 0;

  @override
  Future<CredentialBundle> provisionClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
  }) async {
    calls.add('provision');
    if (provisionSealedTimes > 0) {
      provisionSealedTimes--;
      return _bundle(sealed: true);
    }
    return _bundle();
  }

  @override
  Future<VpnClientRow?> findClient({
    required String nodeId,
    required String wgPublicKey,
  }) async {
    calls.add('find');
    return existing;
  }

  /// Thrown by fetchClientConfig when set.
  GatewayException? fetchError;

  @override
  Future<CredentialBundle> fetchClientConfig(String clientId) async {
    calls.add('fetch:$clientId');
    if (fetchError != null) throw fetchError!;
    return _bundle(sealed: existingSealed);
  }

  @override
  Future<CredentialBundle> createClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
  }) async {
    calls.add('create');
    if (provisionSealedTimes > 0) {
      provisionSealedTimes--;
      return _bundle(sealed: true);
    }
    return _bundle();
  }

  @override
  Future<CredentialBundle> createSealedClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
    required String wgPskSealed,
  }) async {
    calls.add('createSealed');
    sealedValues.add(wgPskSealed);
    if (createError != null) throw createError!;
    return _bundle(sealed: createReturnsSealed);
  }
}
