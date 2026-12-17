import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:erebrus_vpn/platform/platform_capabilities.dart';
import 'package:erebrus_vpn/settings/app_settings_controller.dart';
import 'package:erebrus_vpn/settings/split_tunnel_config.dart';
import 'package:erebrus_vpn/vpn/credential_cache.dart';
import 'package:erebrus_vpn/vpn/gateway_client.dart';
import 'package:erebrus_vpn/vpn/gateway_controller.dart';
import 'package:erebrus_vpn/vpn/gateway_errors.dart';
import 'package:erebrus_vpn/vpn/pq/pq_services.dart';
import 'package:erebrus_vpn/vpn/pq/quantum_policy_store.dart';
import 'package:erebrus_vpn/vpn/singbox_engine.dart';
import 'package:erebrus_vpn/vpn/vpn_controller.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:erebrus_vpn/vpn/vpn_session_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// VPN-02 (switch without a gap), VPN-03 (kill switch into the profile),
/// VPN-04 (health probes and recovery while blocked), VPN-06 (On Demand and
/// the block profile), VPN-07 / I1 (key rotation) and I2 (degraded nodes).

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

/// One start of the fake tunnel.
class _Start {
  _Start(this.profile, this.config, this.killSwitch);
  final String profile;
  final String config;
  final bool killSwitch;
}

class _Engine implements SingboxEngine {
  final events = StreamController<VpnStage>.broadcast(sync: true);
  VpnStage current = VpnStage.disconnected;
  bool blocking = false;
  int stops = 0;
  int keyPairs = 0;
  final starts = <_Start>[];

  /// Everything that happened, in order: `stop`, or `start:<profile>`.
  final log = <String>[];

  List<String> get profiles => [for (final s in starts) s.profile];

  @override
  Stream<VpnStage> get onStage => events.stream;
  @override
  Stream<VpnStats> get onStats => const Stream.empty();
  @override
  bool get isBlocking => blocking && current == VpnStage.connected;
  @override
  Future<VpnStage> stage() async => current;
  @override
  Future<bool> prepare() async => true;
  @override
  Future<String?> activeTunnelKind() async =>
      current != VpnStage.connected ? null : (blocking ? 'block' : 'mixed-in');
  @override
  Future<bool> verifyConnection() async =>
      !blocking && current == VpnStage.connected;
  bool blockVerified = true;
  int transientFailures = 0;
  @override
  Future<bool> verifyBlocking() async {
    if (transientFailures > 0) {
      transientFailures--;
      return false;
    }
    return blockVerified && isBlocking;
  }
  @override
  Future<String?> lastTunnelError() async => null;
  @override
  Future<bool> setOnDemandEnabled(
    bool enabled, {
    bool allowBlockProfile = false,
  }) async => true;

  @override
  Future<void> stop({bool preserveProxy = false}) async {
    stops++;
    log.add('stop');
    current = VpnStage.disconnected;
    blocking = false;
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
    starts.add(_Start(profileName, configJson, killSwitch));
    log.add('start:$profileName');
    blocking = profileName.contains('Kill switch');
    current = VpnStage.connected;
    events.add(current);
  }

  @override
  Future<({String private, String public})> generateWireGuardKeyPair() async {
    keyPairs++;
    return (private: _key, public: 'pub$keyPairs');
  }

  /// The tunnel dies under the app.
  void drop() {
    current = VpnStage.error;
    blocking = false;
    events.add(current);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

VpnNode _node(String id) => VpnNode(
  id: id,
  name: id,
  region: 'US',
  did: '',
  protocols: const ['wireguard'],
  loadPct: 10,
);

CredentialBundle _bundle() => CredentialBundle.fromJson({
  'wireguard': {
    'server_public_key': _key,
    'endpoint': '192.0.2.1:51820',
    'address': '10.0.0.2/32',
  },
});

GatewayException _unreachable() =>
    GatewayException('Cannot reach the gateway. Check your connection.');

Future<void> _until(bool Function() done, {int ms = 3000}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: ms));
  while (!done() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _Gateway extends GatewayClient {
  _Gateway(this.list, {this.unknownKeys = const {}})
    : super(baseUrl: 'https://gateway.test');
  final List<VpnNode> list;

  /// WireGuard keys the gateway has no client for.
  final Set<String> unknownKeys;

  @override
  Future<CredentialBundle> provisionClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
  }) async {
    if (unknownKeys.contains(wgPublicKey)) {
      throw GatewayException(
        'client not found',
        statusCode: 404,
        code: 'CLIENT_NOT_FOUND',
      );
    }
    return _bundle();
  }

  @override
  Future<CredentialBundle?> fetchExistingClientBundle({
    required String nodeId,
    required String wgPublicKey,
  }) async => null;

  @override
  Future<List<VpnNode>> fetchNodes() async => list;
  @override
  Future<List<VpnOrg>> fetchOrgs() async => const [];
  @override
  Future<List<VpnNode>> fetchOrgNodes() async => const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Engine engine;
  late VpnController vpn;
  late AppSettingsController settings;

  /// Provisioner answers, one per call; the last one repeats.
  late List<Object> answers;
  late List<String> provisionLog;

  Future<CredentialBundle> provision({
    required VpnNode node,
    required String wgPublicKey,
    required String name,
  }) async {
    provisionLog.add(
      '${node.id}:${engine.current.name}:${engine.blocking ? 'block' : 'tunnel'}',
    );
    final answer = answers.length > 1 ? answers.removeAt(0) : answers.first;
    if (answer is Exception) throw answer;
    return answer as CredentialBundle;
  }

  VpnController makeController({Future<bool> Function()? gatewayProbe}) {
    final c = VpnController(
      engine: engine,
      provisioner: provision,
      egressProbe: () async => '203.0.113.1',
      gatewayProbe: gatewayProbe,
    );
    Get.put(c);
    return c;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    Get.testMode = true;
    PqServices.policy = QuantumPolicyStore();
    settings = Get.put(AppSettingsController());
    engine = _Engine();
    answers = [_bundle()];
    provisionLog = [];
    vpn = makeController();
  });

  tearDown(() async {
    Get.reset();
    await engine.events.close();
  });

  group('switching nodes (VPN-02)', () {
    test(
      'the new node is provisioned while the old tunnel still runs',
      () async {
        await vpn.connect(node: _node('a'));
        expect(vpn.isConnected, isTrue);
        final stopsBefore = engine.stops;

        await vpn.connect(node: _node('b'));

        expect(provisionLog.last, 'b:connected:tunnel');
        expect(vpn.isConnected, isTrue);
        expect(vpn.selectedNode.value?.id, 'b');
        // Stopped once, for the swap, after provisioning.
        expect(engine.stops, stopsBefore + 1);
        expect(engine.log.sublist(engine.log.length - 2), [
          'stop',
          'start:Erebrus · b',
        ]);
      },
    );

    test('a gateway refusal keeps the running tunnel', () async {
      await vpn.connect(node: _node('a'));
      final stopsBefore = engine.stops;
      answers = [
        GatewayException(
          'Device limit reached',
          statusCode: 403,
          code: 'VPN_DEVICE_LIMIT',
        ),
      ];

      await vpn.connect(node: _node('b'));

      expect(engine.stops, stopsBefore);
      expect(engine.profiles, ['Erebrus · a']);
      expect(vpn.isConnected, isTrue);
      expect(vpn.selectedNode.value?.id, 'a');
      expect(vpn.error.value, contains('Still connected to a'));
      expect(vpn.killSwitchBlocking.value, isFalse);
    });

    test(
      'VPN-02 does not retry unprotected when blocking cannot be verified',
      () async {
        await vpn.connect(node: _node('a'));
        engine.blockVerified = false;
        answers = [_unreachable(), _bundle()];
        await vpn.connect(node: _node('b'));
        expect(provisionLog.sublist(1), ['b:connected:tunnel']);
      },
      skip: PlatformCapabilities.usesDesktopVpnRunner,
    );

    test(
      'retries a transient block failure before provisioning again',
      () async {
        await vpn.connect(node: _node('a'));
        engine.transientFailures = 1;
        answers = [_unreachable(), _bundle()];
        await vpn.connect(node: _node('b'));
        expect(engine.profiles.where((p) => p.endsWith('Kill switch')), hasLength(2));
        expect(provisionLog.sublist(1), ['b:connected:tunnel', 'b:connected:block']);
        expect(vpn.isConnected, isTrue);
      },
      skip: PlatformCapabilities.usesDesktopVpnRunner,
    );

    test(
      'an unreachable gateway puts up the block profile before retrying',
      () async {
        await vpn.connect(node: _node('a'));
        answers = [_unreachable(), _bundle()];

        await vpn.connect(node: _node('b'));

        expect(provisionLog.sublist(1), [
          'b:connected:tunnel',
          'b:connected:block',
        ]);
        expect(engine.profiles, [
          'Erebrus · a',
          'Erebrus · Kill switch',
          'Erebrus · b',
        ]);
        expect(vpn.isConnected, isTrue);
        expect(vpn.selectedNode.value?.id, 'b');
      },
      skip: PlatformCapabilities.usesDesktopVpnRunner,
    );

    test(
      'with the kill switch off an unreachable gateway is retried without a tunnel',
      () async {
        await settings.setKillSwitch(false);
        await vpn.connect(node: _node('a'));
        answers = [_unreachable(), _bundle()];

        await vpn.connect(node: _node('b'));

        expect(provisionLog.sublist(1), [
          'b:connected:tunnel',
          'b:disconnected:tunnel',
        ]);
        expect(engine.profiles, ['Erebrus · a', 'Erebrus · b']);
        expect(vpn.isConnected, isTrue);
      },
      skip: PlatformCapabilities.usesDesktopVpnRunner,
    );

    test(
      'when the gateway stays unreachable the block profile holds',
      () async {
        await vpn.connect(node: _node('a'));
        answers = [_unreachable()];

        await vpn.connect(node: _node('b'));

        expect(engine.profiles.last, 'Erebrus · Kill switch');
        expect(engine.isBlocking, isTrue);
        expect(vpn.killSwitchBlocking.value, isTrue);
        expect(vpn.error.value, contains('Cannot reach the gateway'));
        final session = await VpnSessionStore.load();
        expect(session?.killSwitchActive, isTrue);
      },
      skip: PlatformCapabilities.usesDesktopVpnRunner,
    );

    test(
      'connecting from the block profile swaps without lifting it',
      () async {
        await vpn.connect(node: _node('a'));
        engine.drop();
        await _until(() => vpn.killSwitchBlocking.value);
        expect(engine.isBlocking, isTrue);

        await vpn.connect(node: _node('a'));

        expect(provisionLog.last, 'a:connected:block');
        expect(vpn.isConnected, isTrue);
      },
    );
  });

  group('kill switch in the saved profile (VPN-03)', () {
    test(
      'tunnels carry the kill switch setting; the block profile always',
      () async {
        await vpn.connect(node: _node('a'));
        expect(engine.starts.last.killSwitch, isTrue);
        engine.drop();
        await _until(() => vpn.killSwitchBlocking.value);
        expect(engine.starts.last.profile, 'Erebrus · Kill switch');
        expect(engine.starts.last.killSwitch, isTrue);

        await vpn.disconnect();
        await settings.setKillSwitch(false);
        await vpn.connect(node: _node('a'));
        expect(engine.starts.last.killSwitch, isFalse);
      },
    );

    test('the engine writes both flags into the start call', () async {
      const channel = MethodChannel('dev.erebrus/singbox');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Map<Object?, Object?>? args;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'start') args = call.arguments as Map;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await SingboxEngine.instance.start(
        '{"route":{"final":"block"}}',
        killSwitch: true,
        allowLan: false,
      );

      expect(args?['includeAllNetworks'], isTrue);
      expect(args?['excludeLocalNetworks'], isFalse);
    }, skip: PlatformCapabilities.usesDesktopVpnRunner);
  });

  group('key rotation (VPN-07 / I1)', () {
    test('a "not found" message without the code keeps the key', () async {
      answers = [GatewayException('Wallet not found', statusCode: 404)];

      await vpn.connect(node: _node('a'));

      expect(engine.keyPairs, 1);
      expect(provisionLog, hasLength(1));
      expect(vpn.isConnected, isFalse);
    });

    test('CLIENT_NOT_FOUND rotates the key and retries once', () async {
      answers = [
        GatewayException(
          'client not found',
          statusCode: 404,
          code: 'CLIENT_NOT_FOUND',
        ),
        _bundle(),
      ];

      await vpn.connect(node: _node('a'));

      expect(engine.keyPairs, 2);
      expect(provisionLog, hasLength(2));
      expect(vpn.isConnected, isTrue);
    });

    test('a cached config does not hide CLIENT_NOT_FOUND', () async {
      // A full cached bundle for the first key: the gateway wrapper falls
      // back to such a bundle on other failures.
      await CredentialCache().write(
        nodeId: 'a',
        wgPublicKey: 'pub1',
        bundle: CredentialBundle.fromJson({
          'wireguard': {
            'server_public_key': _key,
            'endpoint': '192.0.2.1:51820',
            'address': '10.0.0.2/32',
          },
          'vless_uri': 'vless://uuid@192.0.2.1:8443?security=reality#a',
          'singbox_profile': {
            'outbounds': [
              {'type': 'vless', 'tag': 'carrier-vless'},
            ],
          },
        }),
      );
      Get.put(
        GatewayController(
          client: _Gateway([_node('a')], unknownKeys: {'pub1'}),
        ),
      );

      await vpn.connect(node: _node('a'));

      expect(engine.keyPairs, 2, reason: 'the key was replaced');
      expect(vpn.isConnected, isTrue);
    });
  });

  group('degraded nodes (I2)', () {
    test('NODE_DEGRADED reads as an unavailable node', () {
      final message = friendlyGatewayError(
        GatewayException('degraded', statusCode: 503, code: 'NODE_DEGRADED'),
        nodeName: 'Oslo',
      );
      expect(
        message,
        "Oslo isn't passing traffic right now — choose another server",
      );
    });

    test('a degraded node is left out and another is offered', () async {
      final gateway = Get.put(
        GatewayController(client: _Gateway([_node('a'), _node('b')])),
      );
      vpn.provisioner = provision;
      await gateway.refreshNodes();
      expect(vpn.selectedNode.value?.id, 'a');
      answers = [
        GatewayException('degraded', statusCode: 503, code: 'NODE_DEGRADED'),
      ];

      await vpn.connect(node: _node('a'));

      expect(vpn.error.value, contains("isn't passing traffic"));
      expect(gateway.nodes.map((n) => n.id), ['b']);
      expect(vpn.selectedNode.value?.id, 'b');
      expect(gateway.warning.value, contains('picked b'));
      // A later registry poll still leaves it out.
      await gateway.refreshNodes(silent: true);
      expect(gateway.nodes.map((n) => n.id), ['b']);
    });
  });

  group('recovery while blocked (VPN-04)', () {
    test('the connect is retried once the gateway answers again', () async {
      var probes = 0;
      final reachable = [false, true];
      Get.delete<VpnController>(force: true);
      vpn = makeController(
        gatewayProbe: () async {
          probes++;
          return reachable.length > 1 ? reachable.removeAt(0) : reachable.first;
        },
      );
      vpn.blockedRetryFirst = const Duration(milliseconds: 20);
      await vpn.connect(node: _node('a'));
      engine.drop();
      await _until(() => vpn.killSwitchBlocking.value);

      await _until(() => vpn.isConnected);

      expect(probes, 2);
      expect(vpn.isConnected, isTrue);
      expect(engine.profiles, [
        'Erebrus · a',
        'Erebrus · Kill switch',
        'Erebrus · a',
      ]);
    });

    test(
      'no retry while the gateway is unreachable, none after a disconnect',
      () async {
        var probes = 0;
        Get.delete<VpnController>(force: true);
        vpn = makeController(
          gatewayProbe: () async {
            probes++;
            return false;
          },
        );
        vpn.blockedRetryFirst = const Duration(milliseconds: 10);
        await vpn.connect(node: _node('a'));
        engine.drop();
        await _until(() => vpn.killSwitchBlocking.value);
        await _until(() => probes >= 2);
        expect(engine.profiles.last, 'Erebrus · Kill switch');

        await vpn.disconnect();
        final after = probes;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(probes, after);
        expect(provisionLog, hasLength(1));
      },
    );
  });

  group('health probes (VPN-04)', () {
    testWidgets(
      'received traffic stands in for a probe; background slows them',
      (tester) async {
        var probes = 0;
        final controller = VpnController(
          engine: engine,
          egressProbe: () async {
            probes++;
            return '203.0.113.1';
          },
        );
        controller.onInit();
        try {
          engine.current = VpnStage.connected;
          await controller.syncWithNative();
          await tester.pump();
          expect(controller.isConnected, isTrue);
          final adopted = probes;

          await tester.pump(const Duration(seconds: 45));
          expect(probes, adopted + 1, reason: 'first check always probes');

          controller.stats.value = const VpnStats(
            rxBytes: VpnController.healthRxProof + 1,
          );
          await tester.pump(const Duration(seconds: 45));
          expect(probes, adopted + 1, reason: 'traffic arrived: no probe');

          await tester.pump(const Duration(seconds: 45));
          expect(probes, adopted + 2, reason: 'idle again: probe');

          controller.didChangeAppLifecycleState(AppLifecycleState.paused);
          await tester.pump(const Duration(seconds: 45));
          expect(probes, adopted + 3, reason: 'the check already due runs');
          await tester.pump(const Duration(minutes: 4));
          expect(probes, adopted + 3, reason: 'background waits 5 minutes');
          await tester.pump(const Duration(minutes: 1));
          expect(probes, adopted + 4);

          controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
          await tester.pump(const Duration(seconds: 45));
          expect(probes, adopted + 5, reason: 'foreground pace again');
        } finally {
          controller.onClose();
          await tester.pump();
        }
      },
    );
  });

  group('On Demand and the block profile (VPN-06)', () {
    test('a block profile counts only while its session is active', () async {
      expect(await AppSettingsController.killSwitchSessionActive(), isFalse);
      await VpnSessionStore.save(
        node: _node('a'),
        transport: Transport.wireguard,
        mode: ConnectMode.auto,
        profileName: 'Erebrus · Kill switch',
        killSwitchActive: true,
      );
      expect(await AppSettingsController.killSwitchSessionActive(), isTrue);
      await VpnSessionStore.clear();
      expect(await AppSettingsController.killSwitchSessionActive(), isFalse);
    });

    test(
      'Auto-connect arms On Demand for a block profile only in a session',
      () async {
        const channel = MethodChannel('dev.erebrus/singbox');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final allowBlock = <Object?>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setOnDemandEnabled') {
            allowBlock.add((call.arguments as Map)['allowBlock']);
          }
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        await AppSettingsController().setAutoConnect(true);
        await VpnSessionStore.save(
          node: _node('a'),
          transport: Transport.wireguard,
          mode: ConnectMode.auto,
          profileName: 'Erebrus · Kill switch',
          killSwitchActive: true,
        );
        await AppSettingsController().load();

        expect(allowBlock, [false, true]);
      },
      skip: !(Platform.isIOS || Platform.isMacOS),
    );
  });

  test('a normal connect saves no kill-switch session', () async {
    await vpn.connect(node: _node('a'));
    final prefs = await SharedPreferences.getInstance();
    final snapshot =
        jsonDecode(prefs.getString('vpn.session.snapshot')!) as Map;
    expect(snapshot['kill_switch_active'], isFalse);
  });
}
