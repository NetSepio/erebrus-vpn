import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:erebrus_vpn/platform/platform_capabilities.dart';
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
  void Function()? onKindRead;
  @override
  Future<String?> activeTunnelKind() async {
    onKindRead?.call();
    return kind;
  }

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
  /// Replaces the verification when set; a test can change the policy
  /// while a sync waits here.
  Future<bool> Function()? onVerify;
  @override
  Future<bool> verifyConnection() async =>
      onVerify != null ? await onVerify!() : current == VpnStage.connected;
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
    bool killSwitch = false,
    bool allowLan = true,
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

  bool failClear = false;

  @override
  Future<void> clearTunnelConfiguration() async {
    if (failClear) throw StateError('wipe failed');
  }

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

/// [_required] at a later version, so the policy worker fires again.
const _requiredAgain = QuantumPolicy(
  policyVersion: 3,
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

  /// Two failed egress probes in a row, as the health monitor would see them.
  Future<void> loseEgress() async {
    engine.lastProfile = 'Dead';
    for (var i = 0; i < 2; i++) {
      await controller.syncWithNative();
      await _flush();
    }
  }

  test('required: a sealed tunnel that loses egress stays up', () async {
    Get.find<AppSettingsController>().killSwitchEnabled.value = false;
    await PqServices.policy.apply(_required);
    await controller.connect(node: _node('Home'));
    await _flush();
    expect(controller.pqLabel, VpnPqLabel.pqPsk);
    await loseEgress();
    expect(controller.isConnected, isFalse);
    expect(
      engine.current,
      VpnStage.connected,
      reason: 'a network problem is not a policy breach; stopping would also turn On Demand off',
    );
  });

  test('a policy refresh stops a classical tunnel the UI shows as failed', () async {
    Get.find<AppSettingsController>().killSwitchEnabled.value = false;
    await controller.connect(node: _node('Imported'), providedBundle: _bundle(sealed: false), clientPrivateKey: _key);
    await _flush();
    await loseEgress();
    expect(controller.isConnected, isFalse);
    expect(engine.current, VpnStage.connected);
    await PqServices.policy.apply(_required);
    await _flush();
    expect(engine.current, VpnStage.disconnected);
    expect(controller.pqLabelReason, PqReason.pqUnavailable);
  });

  test('a policy refresh keeps a sealed tunnel the UI shows as failed', () async {
    Get.find<AppSettingsController>().killSwitchEnabled.value = false;
    await controller.connect(node: _node('Home'));
    await _flush();
    await loseEgress();
    expect(controller.isConnected, isFalse);
    await PqServices.policy.apply(_required);
    await _flush();
    expect(engine.current, VpnStage.connected);
  });

  test('sign-out forgets the workspace policy', () async {
    final published = <bool>[];
    PqServices.policy = QuantumPolicyStore(publishNative: (r) async => published.add(r));
    await PqServices.policy.apply(_required);
    await controller.resetLocalVpnData();
    expect(PqServices.policy.policy.value.isRequired, isFalse);
    expect(published.last, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pq.policy.v1'), isNull);
  });

  test('sign-out keeps a required policy when the saved profile stays', () async {
    final published = <bool>[];
    PqServices.policy = QuantumPolicyStore(publishNative: (r) async => published.add(r));
    await PqServices.policy.apply(_required);
    engine.failClear = true;
    await controller.resetLocalVpnData();
    expect(PqServices.policy.policy.value.isRequired, isTrue);
    expect(published.last, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pq.policy.v1'), isNotNull);
  });

  group('an adopted session', () {
    Future<void> adopt({
      required bool sealedPsk,
      void Function()? beforeSync,
    }) async {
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
      beforeSync?.call();
      await controller.syncWithNative();
    }

    test('replaces a legacy sealed Apple probe before checking health', () async {
      const channel = MethodChannel('dev.erebrus/singbox');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async =>
          call.method == 'usesLegacyProbe' && call.arguments == 'sealed-wg-example');
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await adopt(sealedPsk: true);
      await _flush();
      expect(controller.isConnected, isTrue);
      expect(engine.kind, startsWith('sealed-wg-'));
      expect(engine.kind, isNot('sealed-wg-example'));
      expect(controller.killSwitchBlocking.value, isFalse);
    }, skip: !PlatformCapabilities.supportsOnDemand);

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

    test('under required, egress failures leave an unread tunnel up', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = true;
      controller.kindRecheckDelay = const Duration(seconds: 30);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      engine.lastProfile = 'Dead';
      await controller.syncWithNative();
      await _flush();
      await controller.syncWithNative();
      await _flush();
      expect(engine.current, VpnStage.connected);
      expect(controller.killSwitchBlocking.value, isFalse);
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

    // Each unreadable read retries for about 300 ms.
    const settle = Duration(milliseconds: 700);

    test('under required, a kind that stays unreadable is stopped on the recheck', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = false;
      controller.kindRecheckDelay = const Duration(milliseconds: 10);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      expect(engine.current, VpnStage.connected);
      await Future<void>.delayed(settle);
      await _flush();
      expect(engine.current, VpnStage.disconnected);
      expect(controller.pqLabel, VpnPqLabel.blocked);
      expect(controller.pqLabelReason, PqReason.pqUnavailable);
    });

    test('under required, a kind that reads as sealed on the recheck is kept and proven', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = false;
      controller.kindRecheckDelay = const Duration(milliseconds: 10);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      engine.kind = 'sealed-wg-example';
      await Future<void>.delayed(settle);
      await _flush();
      expect(engine.current, VpnStage.connected);
      expect(controller.pqLabel, VpnPqLabel.pqPsk);
    });

    test('under required, overlapping checks read an unreadable kind once', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = false;
      controller.kindRecheckDelay = const Duration(seconds: 30);
      engine.current = VpnStage.connected;
      engine.kind = null;
      var reads = 0;
      engine.onKindRead = () => reads++;
      // Two policy events while the first check is still reading. Each used
      // to count as a miss, so the second stopped the tunnel at once.
      await PqServices.policy.apply(_required);
      await PqServices.policy.apply(_requiredAgain);
      await Future<void>.delayed(settle);
      await _flush();
      expect(engine.current, VpnStage.connected);
      expect(controller.killSwitchBlocking.value, isFalse);
      expect(reads, greaterThan(0));
    });

    test('under required, a miss soon after a sync miss waits for the delay', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = false;
      controller.kindRecheckDelay = const Duration(seconds: 30);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      await _flush();
      // A policy event inside the delay reads the kind again and misses.
      await PqServices.policy.apply(_requiredAgain);
      await Future<void>.delayed(settle);
      await _flush();
      expect(engine.current, VpnStage.connected);
      expect(controller.killSwitchBlocking.value, isFalse);
    });

    test('a required policy that lands during a sync is checked when it ends', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = true;
      // The sync reads the classical kind under preferred, then the policy
      // changes while it verifies, and verification fails, so the sync
      // leaves the tunnel up with the UI showing an error. The follow-up
      // stop must still engage the kill switch: a cold start has not marked
      // the tunnel protected, and verifyBlocking never succeeds here, so a
      // plain disconnect would look the same without this watch.
      var engaged = false;
      engine.onVerify = () async {
        await PqServices.policy.apply(_required);
        await _flush();
        return false;
      };
      late final Worker watch;
      await adopt(
        sealedPsk: false,
        beforeSync: () {
          watch = ever<bool>(
            controller.killSwitchEngaging,
            (v) => engaged |= v,
          );
        },
      );
      await _flush();
      watch.dispose();
      expect(engaged, isTrue);
      expect(engine.current, VpnStage.disconnected);
      expect(controller.pqLabelReason, PqReason.pqUnavailable);
    });

    test('a downgrade drops a pending unread-kind recheck', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = true;
      controller.kindRecheckDelay = const Duration(seconds: 30);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      await _flush();
      await PqServices.policy.apply(QuantumPolicy.defaults);
      await _flush();
      var engaged = false;
      final watch = ever<bool>(controller.killSwitchEngaging, (v) => engaged |= v);
      engine.lastProfile = 'Dead';
      await controller.syncWithNative();
      await _flush();
      await controller.syncWithNative();
      await _flush();
      watch.dispose();
      expect(
        engaged,
        isTrue,
        reason: 'under preferred, lost egress engages the kill switch',
      );
    });

    test('a disconnect cancels a pending recheck', () async {
      Get.find<AppSettingsController>().killSwitchEnabled.value = false;
      controller.kindRecheckDelay = const Duration(milliseconds: 10);
      await PqServices.policy.apply(_required);
      engine.current = VpnStage.connected;
      engine.kind = null;
      await controller.syncWithNative();
      await controller.disconnect();
      var reads = 0;
      engine.onKindRead = () => reads++;
      await Future<void>.delayed(settle);
      await _flush();
      expect(reads, 0);
    });
  });
}
