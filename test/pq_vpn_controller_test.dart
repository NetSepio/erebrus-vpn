import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:erebrus_vpn/settings/app_settings_controller.dart';
import 'package:erebrus_vpn/settings/split_tunnel_config.dart';
import 'package:erebrus_vpn/vpn/pq/pq_models.dart';
import 'package:erebrus_vpn/vpn/pq/pq_services.dart';
import 'package:erebrus_vpn/vpn/pq/quantum_policy_store.dart';
import 'package:erebrus_vpn/vpn/singbox_engine.dart';
import 'package:erebrus_vpn/vpn/vpn_controller.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:erebrus_vpn/vpn/vpn_session_store.dart';

/// The V3 label as the controller derives it from live tunnel state.

class _Engine implements SingboxEngine {
  final events = StreamController<VpnStage>.broadcast(sync: true);
  VpnStage current = VpnStage.disconnected;
  String? lastProfile;
  String? kind;
  @override
  Future<String?> activeTunnelKind() async => kind;

  @override
  Future<bool> prepare() async => true;
  @override
  Stream<VpnStage> get onStage => events.stream;
  @override
  Stream<VpnStats> get onStats => const Stream.empty();
  @override
  bool get isBlocking => false;
  @override
  Future<VpnStage> stage() async => current;
  @override
  Future<bool> verifyConnection() async => current == VpnStage.connected;
  @override
  Future<bool> verifyBlocking() async => false;
  @override
  Future<void> stop({bool preserveProxy = false}) async {
    kind = null;
    current = VpnStage.disconnected;
    events.add(current);
  }

  @override
  Future<void> start(
    String configJson, {
    String profileName = 'Erebrus',
    SplitTunnelConfig splitTunnel = const SplitTunnelConfig(),
    bool preserveProxy = false,
  }) async {
    lastProfile = profileName;
    final config = jsonDecode(configJson) as Map;
    kind = (config['inbounds'] as List).last['tag'] as String;

    current = VpnStage.connected;
    events.add(current);
  }

  @override
  Future<({String private, String public})> generateWireGuardKeyPair() async =>
      (private: _key, public: _key);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _psk = 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=';

VpnNode _node(String id) => VpnNode(
  id: id,
  name: id,
  region: 'US',
  did: '',
  protocols: const ['wireguard'],
  loadPct: 0,
);

CredentialBundle _bundle({required bool sealed}) {
  final b = CredentialBundle.fromJson({
    'wireguard': {
      'server_public_key': _key,
      'endpoint': '192.0.2.1:51820',
      'address': '10.0.0.2/32',
      if (sealed) 'psk_mode': 'sealed',
    },
  });
  return sealed ? b.withLocalPsk(_psk) : b;
}

const _required = QuantumPolicy(
  policyVersion: 2,
  quantumMode: 'required',
  requireSealedDrop: false,
  allowLocalPlaintext: true,
);

Future<void> _flush() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Engine engine;
  late VpnController controller;

  /// Egress through the tunnel succeeds unless the profile names a node
  /// starting with `Dead`; [probeGate] holds a probe open when set.
  Completer<void>? probeGate;

  VpnController build() {
    final c = VpnController(
      engine: engine,
      provisioner: ({required node, required wgPublicKey, required name}) async =>
          _bundle(sealed: true),
      egressProbe: () async {
        await probeGate?.future;
        return engine.lastProfile?.contains('Dead') == true
            ? null
            : '203.0.113.1';
      },
    );
    c.onInit();
    return c;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    Get.testMode = true;
    Get.put(AppSettingsController());
    PqServices.policy = QuantumPolicyStore();
    probeGate = null;
    engine = _Engine();
    controller = build();
  });

  tearDown(() async {
    controller.onClose();
    await engine.events.close();
    Get.reset();
  });

  test('a proven sealed connect is pq_psk', () async {
    await controller.connect(node: _node('Home'));
    await _flush();
    expect(controller.isConnected, isTrue);
    expect(controller.pqLabel, VpnPqLabel.pqPsk);
    expect(controller.pqLabelReason, isNull);
  });

  test('required: a sealed tunnel that carries no traffic is blocked', () async {
    await PqServices.policy.apply(_required);
    await controller.connect(node: _node('Dead'));
    await _flush();
    expect(controller.isConnected, isFalse);
    expect(controller.pqLabel, VpnPqLabel.blocked);
    expect(controller.pqLabelReason, PqReason.pqUnavailable);
  });

  test('preferred: the same failure is an ordinary error', () async {
    await controller.connect(node: _node('Dead'));
    await _flush();
    expect(controller.isConnected, isFalse);
    expect(controller.pqLabel, VpnPqLabel.classical);
    expect(controller.pqLabelReason, isNull);
    expect(controller.error.value, contains('not passing traffic'));
  });

  test(
    'a refused attempt does not relabel the proven tunnel it leaves up',
    () async {
      await PqServices.policy.apply(_required);
      await controller.connect(node: _node('Home'));
      await _flush();
      expect(controller.pqLabel, VpnPqLabel.pqPsk);
      // An imported config cannot be sealed, so required refuses it and the
      // working tunnel stays.
      await controller.connect(
        node: _node('Imported'),
        providedBundle: _bundle(sealed: false),
        clientPrivateKey: _key,
      );
      expect(controller.isConnected, isTrue);
      expect(controller.pqLabel, VpnPqLabel.pqPsk);
      expect(controller.pqLabelReason, isNull);
    },
  );

  test('a policy refresh stops a live classical tunnel', () async {
    Get.find<AppSettingsController>().killSwitchEnabled.value = false;
    await controller.connect(node: _node('Imported'), providedBundle: _bundle(sealed: false), clientPrivateKey: _key);
    expect(controller.isProtected, isTrue);
    await PqServices.policy.apply(_required);
    await _flush();
    expect(engine.current, VpnStage.disconnected);
    expect(controller.isProtected, isFalse);
    expect(controller.pqLabelReason, PqReason.pqUnavailable);
  });

  group('an adopted session', () {
    Future<void> adopt({required bool sealedPsk}) async {
      controller.onClose();
      await VpnSessionStore.save(
        node: _node('Home'),
        transport: Transport.wireguard,
        mode: ConnectMode.auto,
        profileName: 'Erebrus · Home',
      );
      // Older builds persisted this flag. It cannot establish the current kind.
      final prefs = await SharedPreferences.getInstance();
      final old = jsonDecode(prefs.getString('vpn.session.snapshot')!) as Map;
      old['sealed_psk'] = true;
      await prefs.setString('vpn.session.snapshot', jsonEncode(old));
      engine.current = VpnStage.connected;
      engine.lastProfile = 'Erebrus · Home';
      engine.kind = sealedPsk ? 'sealed-wg-example' : 'mixed-in';
      controller = build();
      await controller.syncWithNative();
    }

    test('is pq_psk only after an egress probe through it', () async {
      probeGate = Completer<void>();
      await adopt(sealedPsk: true);
      await _flush();
      expect(controller.isConnected, isTrue);
      expect(
        controller.pqLabel,
        VpnPqLabel.classical,
        reason: 'the saved flag alone proves nothing',
      );
      probeGate!.complete();
      await _flush();
      expect(controller.pqLabel, VpnPqLabel.pqPsk);
    });

    test('stays unproven when the probe fails', () async {
      engine.lastProfile = 'Dead';
      await adopt(sealedPsk: true);
      engine.lastProfile = 'Dead';
      await _flush();
      expect(controller.pqLabel, isNot(VpnPqLabel.pqPsk));
    });

    test('a stale sealed snapshot cannot promote a different running config', () async {
      await adopt(sealedPsk: true);
      await _flush();
      engine.kind = 'mixed-in';
      await controller.syncWithNative();
      await _flush();
      expect(controller.pqLabel, VpnPqLabel.classical);
    });

    test('under required, a classical session is blocked', () async {
      await PqServices.policy.apply(_required);
      await adopt(sealedPsk: false);
      await _flush();
      expect(controller.isConnected, isFalse);
      expect(engine.current, VpnStage.disconnected);
      expect(controller.pqLabel, VpnPqLabel.blocked);
      expect(controller.pqLabelReason, PqReason.pqUnavailable);
    });

    test('under required, an unreadable kind does not tear the tunnel down', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = true;
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      await _flush();
      expect(engine.current, VpnStage.connected);
      expect(controller.killSwitchBlocking.value, isFalse);
      expect(controller.pqLabel, isNot(VpnPqLabel.pqPsk));
    });
  });
}
