import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, Socket;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../platform/platform_capabilities.dart';
import '../platform/secure_storage.dart';
import '../settings/app_settings_controller.dart';
import '../settings/split_tunnel_config.dart';
import 'carrier_preference.dart';
import 'concurrent_route_plan.dart';
import 'concurrent_session.dart';
import 'network_route_ownership.dart';
import 'gateway_client.dart';
import 'gateway_controller.dart';
import 'gateway_errors.dart';
import 'gateway_http.dart';
import 'private_network_controller.dart';
import 'private_network_flag.dart';
import 'pq/pq_models.dart';
import 'pq/pq_services.dart';
import 'egress_ip_probe.dart';
import 'singbox_engine.dart';
import 'vpn_models.dart';
import 'vpn_session_store.dart';

/// Provisions a VPN client on a node through the gateway and returns the
/// credential bundle. Injected so the controller stays independent of the HTTP
/// layer (api.dart provides the real implementation:
/// POST /api/v2/vpn/clients { name, node_id, wg_public_key }).
typedef Provisioner =
    Future<CredentialBundle> Function({
      required VpnNode node,
      required String wgPublicKey,
      required String name,
    });

/// Drives the single sing-box engine for every protocol. The UI binds to its
/// observables; the connect flow provisions a client, builds the per-transport
/// sing-box config (WireGuard as the endpoint), and — for Auto/Stealth — falls
/// back across transports until one establishes.
class VpnController extends GetxController with WidgetsBindingObserver {
  VpnController({
    Provisioner? provisioner,
    SingboxEngine? engine,
    this.egressProbe,
    this.beforeSessionSave,
    this.gatewayProbe,
    this.adaptiveAutoOverride,
    this.udpAvailable,
    this.carrierClock,
  }) : _provision = provisioner,
       _engine = engine ?? SingboxEngine.instance;

  /// Test hook. Null uses [adaptiveAutoEnabled], which is off by default.
  final bool Function()? adaptiveAutoOverride;

  /// Null means UDP availability is unknown and no carrier is removed for it.
  final bool? udpAvailable;

  final DateTime Function()? carrierClock;

  final SingboxEngine _engine;
  final Future<String?> Function()? egressProbe;

  /// Whether the gateway answers; replaces [_gatewayReachable] in tests.
  final Future<bool> Function()? gatewayProbe;
  Provisioner? _provision;
  int _generation = 0;
  Future<void> _engineQueue = Future<void>.value();
  bool _blockRecoveryUsed = false;
  bool _preserveProxy = false;
  final Future<void> Function()? beforeSessionSave;
  int _terminalRevision = 0;
  int? _pendingDropGeneration;

  /// Why the last [_connectTo] failed, kept before the kill switch replaces
  /// [error] with its own message.
  String? _connectFailure;
  CarrierMemory? _carrierMemory;

  bool get _adaptiveAuto =>
      adaptiveAutoOverride?.call() ?? adaptiveAutoEnabled();

  Future<void> _drainUnexpectedDrop() async {
    if (_pendingDropGeneration != _generation ||
        _connectInProgress ||
        _syncingNative ||
        killSwitchEngaging.value ||
        _userDisconnecting ||
        _cancelRequested) {
      return;
    }
    _pendingDropGeneration = null;
    await _engageKillSwitch();
  }

  Future<T?> _engineOperation<T>(int generation, Future<T> Function() action) {
    final result = _engineQueue.then<T?>((_) async {
      if (generation != _generation) return null;
      return await action();
    });
    _engineQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  String? _sealedProbeTag;
  Object _probeInstallation = Object();
  String? _upgradeAttemptedTag;
  bool _startingClassical = false;
  Worker? _policyWorker;

  /// Under `required`, a running tunnel whose kind could not be read is read
  /// again after this delay. A second miss stops it: a sealed tunnel answers.
  @visibleForTesting
  Duration kindRecheckDelay = const Duration(seconds: 10);
  Timer? _kindRecheck;

  /// When the kind first could not be read, or null. A later miss counts as
  /// the second one only after [kindRecheckDelay] has passed since then, so
  /// checks that overlap cannot use up both reads at once.
  DateTime? _firstUnreadableKindAt;

  /// The required-policy check in flight. Triggers that arrive while it runs
  /// share it and ask for one more pass.
  Future<void>? _enforcing;
  bool _enforceAgain = false;

  /// Set when a required policy arrives while [syncWithNative] runs. That
  /// sync may have judged the tunnel under the old policy, so the check runs
  /// again when it ends.
  bool _policyCheckAfterSync = false;

  Future<String?> _fetchEgress() async {
    final tag = _sealedProbeTag;
    final installation = _probeInstallation;
    try {
      if (!await _engine.verifyConnection()) return null;
      if (tag != null && await _engine.activeTunnelKind() != tag) return null;
      final ip =
          await (egressProbe?.call() ??
              EgressIpProbe.fetch(
                timeout: const Duration(seconds: 6),
                installation: installation,
                proxy: tag != null || PlatformCapabilities.usesDesktopVpnRunner
                    ? SingboxConfigBuilder.localProxyAuthority(
                        systemTunnel: !PlatformCapabilities.usesDesktopVpnRunner,
                      )
                    : null,
              ));
      if (installation != _probeInstallation || !await _engine.verifyConnection()) return null;
      if (tag != null && await _engine.activeTunnelKind() != tag) return null;
      return installation == _probeInstallation ? ip : null;
    } catch (_) {
      return null;
    }
  }

  // observables
  final stage = VpnStage.disconnected.obs;
  final mode = ConnectMode.auto.obs;
  final activeTransport = Rxn<Transport>();
  final selectedNode = Rxn<VpnNode>();
  final stats = const VpnStats().obs;
  final error = RxnString();
  final killSwitchBlocking = false.obs;
  final killSwitchEngaging = false.obs;
  final egressIp = RxnString();
  final egressIpLoading = false.obs;

  /// False when the tunnel is up but repeated egress probes fail (TUN captures
  /// traffic while the inner WireGuard/carrier is dead — "connected, no internet").
  final tunnelHealthy = true.obs;

  /// True while a tunnel adopted from native (cold start / resume) awaits its
  /// first egress probe. Not protected yet, but not "stalled" either — the UI
  /// shows a neutral verifying state instead of flashing a failure.
  final tunnelVerifying = false.obs;

  /// When the tunnel entered the connected state (null while not connected).
  /// Tracked here so the connect screen's elapsed timer stays accurate across
  /// view rebuilds instead of restarting from zero each time the view mounts.
  final connectedSince = Rxn<DateTime>();

  /// The running config installed a sealed PSK and has carried traffic since
  /// (V3). Cleared whenever a new config starts or the tunnel is torn down.
  final pqSealedPskProven = false.obs;

  /// Set when policy refused the connection (C5 code); the label is then
  /// `blocked` until the next connect attempt or a disconnect.
  final pqBlockedReason = RxnString();

  /// The C4 VPN label for the live tunnel.
  VpnPqLabel get pqLabel => computeVpnPqLabel(
    connected: isConnected,
    healthy: tunnelHealthy.value,
    sealedPskProven: pqSealedPskProven.value,
    blockedReason: pqBlockedReason.value,
    required: PqServices.policy.policy.value.isRequired,
  );

  /// The C5 reason behind a `blocked` label; null for any other label.
  String? get pqLabelReason => pqLabel == VpnPqLabel.blocked
      ? (pqBlockedReason.value ?? PqReason.pqUnavailable)
      : null;

  /// An adopted session's tunnel installed a sealed PSK; the label becomes
  /// `pq_psk` only once an egress probe through it succeeds (V3: live state,
  /// never the saved flag).
  bool _sealedPskAwaitingProbe = false;

  StreamSubscription<VpnStage>? _stageSub;
  StreamSubscription<VpnStats>? _statsSub;
  Worker? _healthWorker;
  Timer? _healthTimer;
  Worker? _blockingWorker;
  Timer? _blockingTimer;
  int _blockingCheckRevision = 0;
  bool _blockingCheckInProgress = false;
  int _egressFailures = 0;
  bool _wasConnected = false;
  bool _userDisconnecting = false;
  bool _syncingNative = false;
  bool _connectInProgress = false;
  bool _cancelRequested = false;
  Transport? _confirmedTransport;

  static const _kWgPrivate = 'erebrus_wg_private';
  static const _kWgPublic = 'erebrus_wg_public';

  bool get isConnected => stage.value == VpnStage.connected;
  bool get isProtected =>
      isConnected &&
      (!PqServices.policy.policy.value.isRequired || pqSealedPskProven.value) &&
      tunnelHealthy.value &&
      !killSwitchEngaging.value &&
      !killSwitchBlocking.value;
  String get protectionLabel {
    if (killSwitchEngaging.value) return 'Securing connection';
    if (killSwitchBlocking.value) {
      return PlatformCapabilities.usesDesktopVpnRunner
          ? 'Proxy traffic blocked'
          : 'Kill switch active';
    }
    if (isProtected) {
      return PlatformCapabilities.usesDesktopVpnRunner
          ? 'Proxy protected'
          : 'Protected';
    }
    if (isConnected) return 'Connection unhealthy';
    if (stage.value == VpnStage.error) return 'Connection failed';
    return isBusy ? 'Connecting' : 'Disconnected';
  }

  String get blockingMessage {
    if (killSwitchEngaging.value) return 'Verifying kill switch enforcement…';
    if (!killSwitchBlocking.value) {
      return 'Kill switch protection is not verified';
    }
    return PlatformCapabilities.usesDesktopVpnRunner
        ? 'System-proxy traffic is blocked until you reconnect. Apps that bypass the proxy are not blocked.'
        : 'Kill switch active — tunnel traffic blocked until you reconnect';
  }

  bool get isBusy =>
      killSwitchEngaging.value ||
      stage.value == VpnStage.connecting ||
      stage.value == VpnStage.disconnecting;

  /// True while a device-wide tunnel may be carrying this app's own sockets
  /// (desktop runs a local proxy that plain sockets bypass).
  bool get tunnelCapturesTraffic =>
      !PlatformCapabilities.usesDesktopVpnRunner &&
      (stage.value != VpnStage.disconnected || killSwitchBlocking.value);

  /// Allows late injection of the gateway provisioner (e.g. after login).
  set provisioner(Provisioner p) => _provision = p;

  @override
  void onInit() {
    super.onInit();
    _policyWorker = ever<QuantumPolicy>(PqServices.policy.policy, (policy) {
      if (!policy.isRequired) {
        // A pending unread-kind recheck no longer applies. Left set, it
        // would keep lost egress from engaging the kill switch.
        _kindRecheck?.cancel();
        _firstUnreadableKindAt = null;
        _policyCheckAfterSync = false;
        return;
      }
      if (_startingClassical) {
        unawaited(_stopForRequiredPolicy());
      } else {
        // The UI stage is not enough: a tunnel can be up natively while the
        // stage shows an error, so ask the tunnel what it runs.
        _recheckNativeTunnel();
      }
    });
    // Health monitoring follows the UI stage regardless of which path set it
    // (engine event, connect() success, or syncWithNative()).
    _healthWorker = ever<VpnStage>(stage, (s) {
      if (s == VpnStage.connected) {
        // `??=` so re-entrant connected events (e.g. iOS delivering a delayed
        // disconnected/connected pair) don't reset the elapsed timer.
        connectedSince.value ??= DateTime.now();
        _startHealthMonitor();
      } else {
        connectedSince.value = null;
        _stopHealthMonitor();
      }
    });
    _blockingWorker = ever<bool>(killSwitchBlocking, (blocking) {
      _stopBlockingMonitor();
      if (blocking) _scheduleBlockingCheck();
      _onBlockingChanged(blocking);
    });
    if (killSwitchBlocking.value) {
      _scheduleBlockingCheck();
      _onBlockingChanged(true);
    }
    WidgetsBinding.instance.addObserver(this);
    _stageSub = _engine.onStage.listen((s) {
      if (s == VpnStage.error || s == VpnStage.disconnected) {
        ++_terminalRevision;
        if (isConnected || killSwitchBlocking.value) {
          final wasBlocking = killSwitchBlocking.value;
          _blockIfRequired();
          killSwitchBlocking.value = false;
          tunnelHealthy.value = false;
          stage.value = VpnStage.error;
          activeTransport.value = null;
          egressIp.value = null;
          egressIpLoading.value = false;
          _wasConnected = false;
          _preserveProxy = true;
          error.value = wasBlocking
              ? 'Kill switch stopped — protection could not be verified'
              : 'Connection lost — protection could not be verified';
          if (!_userDisconnecting &&
              !_cancelRequested &&
              _killSwitchEnabled &&
              (!wasBlocking || !_blockRecoveryUsed)) {
            if (wasBlocking) _blockRecoveryUsed = true;
            _pendingDropGeneration = _generation;
            unawaited(_drainUnexpectedDrop());
          }
          return;
        }
      }
      if (_userDisconnecting ||
          _cancelRequested ||
          _syncingNative ||
          _connectInProgress ||
          killSwitchEngaging.value) {
        return;
      }
      if (killSwitchBlocking.value || _engine.isBlocking) {
        if (s == VpnStage.connected) {
          stage.value = VpnStage.error;
          return;
        }
        killSwitchBlocking.value = false;
        tunnelHealthy.value = false;
        stage.value = VpnStage.error;
        error.value = 'Kill switch stopped — protection could not be verified';
        activeTransport.value = null;
        if (!_blockRecoveryUsed && _killSwitchEnabled) {
          _blockRecoveryUsed = true;
          unawaited(_engageKillSwitch());
        }
        return;
      }
      // During connect(), hold the UI on "connecting" until egress is verified.
      if (_connectInProgress && s == VpnStage.connected) return;
      // A TUN that comes up late — after connect() already failed and showed an
      // error — is a zombie from an abandoned attempt: tear it down instead of
      // flipping the UI to "connected" on a tunnel nobody verified.
      if (s == VpnStage.connected &&
          !_wasConnected &&
          !_syncingNative &&
          stage.value == VpnStage.error) {
        debugPrint(
          '[VPN] late connected event after failed connect — stopping zombie tunnel',
        );
        unawaited(
          _engineOperation<void>(
            _generation,
            () => _engine.stop(preserveProxy: true),
          ).catchError((_) {}),
        );
        return;
      }
      if (s == VpnStage.connected && !isProtected) {
        unawaited(syncWithNative());
        return;
      }
      stage.value = s;
      if (s == VpnStage.connected) {
        _wasConnected = true;
        killSwitchBlocking.value = false;
        // iOS may deliver a delayed disconnected/connected pair after a
        // fallback transport has already succeeded. Restore the transport that
        // passed egress verification so Diagnostics reflects the actual path.
        if (activeTransport.value == null && _confirmedTransport != null) {
          activeTransport.value = _confirmedTransport;
        }
        unawaited(_probeEgressIp());
      }
      if (s == VpnStage.disconnected || s == VpnStage.error) {
        egressIp.value = null;
        egressIpLoading.value = false;
        // A delayed "disconnected" event from the previous candidate can
        // arrive after the next candidate has already been selected. Keep the
        // in-flight transport so Diagnostics does not lose VLESS/Hy2 while a
        // fallback connection is succeeding.
        if (!_connectInProgress) {
          activeTransport.value = null;
        }
        if (!_connectInProgress) {
          _restorePreferredMode();
        }
        if (_wasConnected &&
            !_userDisconnecting &&
            !_syncingNative &&
            !_connectInProgress &&
            _killSwitchEnabled) {
          unawaited(_engageKillSwitch());
        } else if (_userDisconnecting) {
          _wasConnected = false;
          _userDisconnecting = false;
        }
      }
    });
    _statsSub = _engine.onStats.listen((s) => stats.value = s);
  }

  /// Reconciles Flutter observables with the native tunnel and persisted session.
  /// Call on cold start and whenever the app returns to the foreground.
  Future<void> syncWithNative() async {
    if (_connectInProgress ||
        killSwitchEngaging.value ||
        _userDisconnecting ||
        _cancelRequested ||
        _syncingNative) {
      return;
    }
    final generation = _generation;
    final terminalRevision = _terminalRevision;
    _syncingNative = true;
    try {
      final native = await _engine.stage().catchError(
        (_) => VpnStage.disconnected,
      );
      final session = await VpnSessionStore.load();
      if (generation != _generation) return;
      if (killSwitchBlocking.value ||
          session?.killSwitchActive == true ||
          _engine.isBlocking) {
        killSwitchBlocking.value = false;
        tunnelHealthy.value = false;
        stage.value = VpnStage.error;
        _preserveProxy = true;
        final verified = await _engine.verifyBlocking().catchError(
          (_) => false,
        );
        if (generation != _generation) return;
        if (verified &&
            terminalRevision == _terminalRevision &&
            _engine.isBlocking) {
          killSwitchBlocking.value = true;
          error.value = blockingMessage;
          _applySession(session);
        } else {
          await _engageKillSwitch(force: true);
        }
        return;
      }
      String? liveTag;
      String? liveKind;
      if (native == VpnStage.connected) {
        liveKind = await _readLiveKind();
        if (generation != _generation) return;
        if (liveKind != null &&
            liveKind.startsWith(SingboxConfigBuilder.sealedProbePrefix)) {
          liveTag = liveKind;
        }
        // An unreadable kind is left unverified. Stopping on a timeout would
        // tear down a sealed tunnel and engage the kill switch.
        if (PqServices.policy.policy.value.isRequired &&
            _explicitlyUnsealed(liveKind)) {
          await _stopForRequiredPolicy();
          return;
        }
        // Read it again shortly instead; a second miss stops the tunnel.
        if (liveKind == null && PqServices.policy.policy.value.isRequired) {
          _firstUnreadableKindAt = DateTime.now();
          _kindRecheck?.cancel();
          _kindRecheck = Timer(kindRecheckDelay, _recheckNativeTunnel);
        }
      }
      final verifiedConnection =
          native == VpnStage.connected &&
          await _engine.verifyConnection().catchError((_) => false);
      if (generation != _generation) return;
      if (terminalRevision != _terminalRevision) {
        stage.value = VpnStage.error;
        tunnelHealthy.value = false;
        activeTransport.value = null;
        error.value = 'Connection lost — protection could not be verified';
        if (native == VpnStage.connected && _killSwitchEnabled) {
          _preserveProxy = true;
          _pendingDropGeneration = generation;
        }
        return;
      }
      if (verifiedConnection) {
        if (PqServices.policy.policy.value.isRequired &&
            _explicitlyUnsealed(liveKind)) {
          await _stopForRequiredPolicy();
          return;
        }
        if (liveTag != _sealedProbeTag || !isConnected) {
          _probeInstallation = Object();
          pqSealedPskProven.value = false;
        }
        _sealedProbeTag = liveTag;
        _sealedPskAwaitingProbe = liveTag != null && !pqSealedPskProven.value;
        _wasConnected = true;
        _userDisconnecting = false;
        killSwitchBlocking.value = false;
        // Anchor the elapsed timer to the real connect time persisted in the
        // snapshot so a cold start / resume shows the true session duration
        // rather than counting from app launch. Set before flipping the stage
        // so the stage worker's `??=` keeps this value; falls back to now when
        // the snapshot predates this field.
        // Resuming onto the same live, already-verified tunnel keeps its health
        // (the periodic monitor keeps re-probing); only an unverified adoption
        // — cold start or recovery from another state — waits for a probe.
        final alreadyVerified = isConnected && tunnelHealthy.value;
        if (!alreadyVerified) {
          connectedSince.value = session?.savedAt;
          tunnelHealthy.value = false;
          tunnelVerifying.value = true;
        }
        stage.value = VpnStage.connected;
        error.value = null;
        if (session?.killSwitchActive == true) {
          await VpnSessionStore.clear();
          debugPrint(
            '[VPN] sync: cleared stale kill-switch session (tunnel is up)',
          );
        }
        _applySession(session);
        // A pre-upgrade sealed Apple tunnel still listens on the former
        // open port. Replace it while held, before the health monitor counts
        // misses on the new authenticated port. Never probe the open port.
        if (liveTag != null &&
            liveTag != _upgradeAttemptedTag &&
            session != null &&
            _provision != null &&
            await PqServices.usesLegacyProbe(liveTag)) {
          if (generation != _generation || !isConnected) return;
          _upgradeAttemptedTag = liveTag;
          await connect(node: selectedNode.value);
          if (generation != _generation) return;
        }
        if (generation != _generation) return;
        unawaited(_probeEgressIp());
        debugPrint(
          '[VPN] sync: native connected'
          '${session != null ? ' · ${session.nodeName} (${session.transport.label})' : ''}',
        );
        return;
      }

      if (native == VpnStage.connected) {
        stage.value = VpnStage.error;
        tunnelHealthy.value = false;
        activeTransport.value = null;
        error.value = 'Connection protection could not be verified — reconnect';
        return;
      }

      stage.value = native;
      if (native == VpnStage.disconnected || native == VpnStage.error) {
        _wasConnected = false;
        activeTransport.value = null;
        if (session != null) await VpnSessionStore.clear();
      }
      debugPrint('[VPN] sync: native ${native.name}');
    } finally {
      _syncingNative = false;
      await _drainUnexpectedDrop();
      if (_policyCheckAfterSync) {
        _policyCheckAfterSync = false;
        // An armed recheck already covers an unread kind; running it now
        // would count its second read too early. Otherwise wait for the
        // stop: a fire-and-forget check runs after this flag is cleared, and
        // a cold start has not marked the tunnel protected, so the kill
        // switch would not engage.
        if (_kindRecheck?.isActive != true) {
          try {
            await _enforceRequiredOnNativeTunnel();
          } catch (e) {
            debugPrint('[PQ] native tunnel check failed (${e.runtimeType})');
          }
        }
      }
    }
  }

  void _applySession(VpnSessionSnapshot? session) {
    if (session == null) return;
    if (!session.killSwitchActive) pqBlockedReason.value = null;
    mode.value = session.mode;
    _confirmedTransport = session.transport;
    activeTransport.value = session.transport;
    final matched = _matchNode(session);
    if (matched != null) {
      selectedNode.value = matched;
    } else if (isConnected || killSwitchBlocking.value) {
      selectedNode.value = session.toNode();
    }
  }

  VpnNode? _matchNode(VpnSessionSnapshot session) {
    if (!Get.isRegistered<GatewayController>()) return null;
    for (final n in Get.find<GatewayController>().nodes) {
      if (n.id == session.nodeId) return n;
    }
    return null;
  }

  void reconcileNodeFromGateway() {
    if (!isConnected && !killSwitchBlocking.value) return;
    final current = selectedNode.value;
    if (current == null) return;
    if (!Get.isRegistered<GatewayController>()) return;
    for (final n in Get.find<GatewayController>().nodes) {
      if (n.id == current.id) {
        selectedNode.value = n;
        return;
      }
    }
  }

  @override
  void onClose() {
    ++_generation;
    WidgetsBinding.instance.removeObserver(this);
    _recoveryTimer?.cancel();
    _stageSub?.cancel();
    _statsSub?.cancel();
    _policyWorker?.dispose();
    _kindRecheck?.cancel();
    _healthWorker?.dispose();
    _healthTimer?.cancel();
    _blockingWorker?.dispose();
    _stopBlockingMonitor();
    super.onClose();
  }

  void setMode(ConnectMode m) => mode.value = m;
  void selectNode(VpnNode n) => selectedNode.value = n;
  void clearSelectedNode() => selectedNode.value = null;

  /// Wipes locally stored WG keys and disconnects (used on sign-out / reset).
  Future<void> resetLocalVpnData() async {
    await disconnect().catchError((_) {});
    // The system copy of the tunnel config holds the private key and PSK too.
    // The extension is relaxed only after that copy is gone. A failed wipe
    // leaves the required flag in place so the leftover profile stays refused.
    var tunnelCleared = true;
    try {
      await _engine.clearTunnelConfiguration();
    } catch (e) {
      tunnelCleared = false;
      debugPrint('[VPN] clearing the saved tunnel config failed: $e');
    }
    selectedNode.value = null;
    _confirmedTransport = null;
    activeTransport.value = null;
    await _deleteStoredSecret(_kWgPrivate);
    await _deleteStoredSecret(_kWgPublic);
    await PqServices.psks.deleteAll();
    if (tunnelCleared) await PqServices.policy.clear();
    await VpnSessionStore.clear();
  }

  /// Connects to [node] (or the currently selected node) using the current mode,
  /// trying each candidate transport in order until one connects.
  Future<void> connect({
    VpnNode? node,
    CredentialBundle? providedBundle,
    String? clientPrivateKey,
  }) async {
    if (_connectInProgress && !_cancelRequested) {
      debugPrint(
        '[VPN] connect already in progress — ignoring duplicate request',
      );
      return;
    }
    final target = node ?? selectedNode.value;
    if (target == null) {
      error.value = 'Select a node first';
      return;
    }
    _lastRequest = (
      nodeId: target.id,
      bundle: providedBundle,
      privateKey: clientPrivateKey,
    );
    if (!_recoveringConnect) _resetBlockedRecovery();
    if (!target.canAcceptClients) {
      error.value = '${target.name} is full — pick another node';
      // Refusing a node must never tear down or mislabel a working tunnel.
      if (!isConnected && !killSwitchBlocking.value) {
        stage.value = VpnStage.error;
      }
      return;
    }
    if (providedBundle == null && _provision == null) {
      error.value = 'VPN provisioning is not configured';
      return;
    }
    if (Get.isRegistered<ConcurrentSession>()) {
      try {
        Get.find<ConcurrentSession>().noteInternetExit(target.id);
      } on RouteOwnershipException catch (e) {
        error.value = e.message;
        if (!isConnected && !killSwitchBlocking.value) {
          stage.value = VpnStage.error;
        }
        return;
      }
    }
    // An imported config never went through the gateway, so it carries no
    // sealed PSK. A workspace that requires one blocks it (V3).
    if (providedBundle != null &&
        PqServices.policy.policy.value.isRequired &&
        !providedBundle.installsSealedPsk) {
      pqBlockedReason.value = PqReason.pqUnavailable;
      error.value =
          'Your workspace requires a post-quantum tunnel; imported configs cannot provide one';
      if (!isConnected && !killSwitchBlocking.value) {
        stage.value = VpnStage.error;
      }
      return;
    }
    // Only a user who was already protected (switching nodes, or behind the
    // kill switch) may be locked down when this attempt fails. A first
    // connect that never came up must not leave the device blocked.
    final wasProtected = isConnected || killSwitchBlocking.value;
    // A healthy node the user is switching away from: reconnected to if the
    // new node fails, so a bad pick never leaves the device without a tunnel.
    final previous = selectedNode.value;
    final fallback =
        isProtected && providedBundle == null && previous?.id != target.id
        ? previous
        : null;
    await _connectTo(
      target,
      providedBundle: providedBundle,
      clientPrivateKey: clientPrivateKey,
      wasProtected: wasProtected,
    );
    if (fallback == null ||
        (_killSwitchEnabled && !killSwitchBlocking.value && !isConnected) ||
        stage.value != VpnStage.error ||
        _cancelRequested ||
        _userDisconnecting ||
        isClosed) {
      return;
    }
    final reason = _connectFailure;
    debugPrint(
      '[VPN] switch to ${target.name} failed — restoring ${fallback.name}',
    );
    await connect(node: fallback);
    if (isConnected && reason != null && reason.isNotEmpty) {
      error.value = '$reason. Reconnected to ${fallback.name}.';
    }
  }

  Future<void> _connectTo(
    VpnNode target, {
    required CredentialBundle? providedBundle,
    required String? clientPrivateKey,
    required bool wasProtected,
  }) async {
    // VPN-02: a running tunnel, or the kill switch's block profile, stays up
    // while the new node is provisioned and its config built, and is replaced
    // only at the first start. Nothing leaves outside a tunnel for the
    // gateway round trip, and a switch that fails before then keeps it.
    var holding = wasProtected;
    var holdingBlock = wasProtected && killSwitchBlocking.value;
    // A tunnel the health monitor found carrying nothing cannot reach the
    // gateway either; it is set aside before provisioning.
    final heldDead =
        wasProtected &&
        !holdingBlock &&
        isConnected &&
        !tunnelHealthy.value &&
        !tunnelVerifying.value;
    final heldNode = selectedNode.value;
    var degraded = false;
    final generation = ++_generation;
    _preserveProxy = true;
    _userDisconnecting = false;
    _connectInProgress = true;
    _startingClassical = false;
    _sealedProbeTag = null;
    _probeInstallation = Object();
    _kindRecheck?.cancel();
    _firstUnreadableKindAt = null;
    _cancelRequested = false;
    _wasConnected = false;
    _blockRecoveryUsed = false;
    killSwitchBlocking.value = false;
    killSwitchEngaging.value = false;
    selectedNode.value = target;
    error.value = null;
    pqSealedPskProven.value = false;
    _sealedPskAwaitingProbe = false;
    pqBlockedReason.value = null;
    stage.value = VpnStage.connecting;

    try {
      if (!holding) {
        await _engineOperation<void>(
          generation,
          () => _engine.stop(preserveProxy: _preserveProxy),
        );
      } else if (heldDead && !PlatformCapabilities.usesDesktopVpnRunner) {
        holding = holdingBlock = false;
        holdingBlock = holding = await _setAsideHeldTunnel(generation);
      }
      if (generation != _generation) return;
      for (var attempt = 0; attempt <= 1; attempt++) {
        try {
          if (generation != _generation) return;
          stage.value = VpnStage.connecting;
          final prepared = await _engine.prepare();
          if (generation != _generation) return;
          if (!prepared) {
            error.value =
                _engine.desktopPrepareError ??
                (PlatformCapabilities.usesDesktopVpnRunner
                    ? 'sing-box is missing — install the bundled desktop VPN engine'
                    : 'VPN permission denied');
            stage.value = VpnStage.error;
            return;
          }
          final String privateToUse;
          ({String private, String public})? wgKeys;
          CredentialBundle bundle;
          if (providedBundle != null) {
            bundle = providedBundle;
            if (clientPrivateKey != null && clientPrivateKey.isNotEmpty) {
              privateToUse = clientPrivateKey;
            } else {
              wgKeys = await _ensureWgKeys();
              privateToUse = wgKeys.private;
            }
          } else {
            wgKeys = await _ensureWgKeys();
            if (generation != _generation) return;
            privateToUse = wgKeys.private;
            bundle = await _provision!(
              node: target,
              wgPublicKey: wgKeys.public,
              name: _clientName(),
            );
          }
          if (generation != _generation) return;
          if (_cancelRequested) {
            await _finishCancelled();
            return;
          }

          // Stealth needs a full sing-box profile; stale WG-only caches break REALITY.
          if (providedBundle == null &&
              mode.value != ConnectMode.wireguard &&
              !bundle.hasStealth &&
              Get.isRegistered<GatewayController>()) {
            final gw = Get.find<GatewayController>();
            debugPrint(
              '[VPN] bundle missing stealth — refreshing from gateway',
            );
            try {
              final fresh = await gw.client.fetchExistingClientBundle(
                nodeId: target.id,
                wgPublicKey: wgKeys!.public,
              );
              // Keep the PSK this device holds only if the refreshed bundle
              // is for the same kind of peer.
              if (fresh != null &&
                  fresh.hasStealth &&
                  fresh.isSealed == bundle.isSealed) {
                bundle = fresh.withLocalPsk(bundle.localPsk);
              }
            } on GatewayException catch (e) {
              if (e.code == PqReason.sealedRequired) {
                throw PqBlockedException(PqReason.sealedRequired, e.message);
              }
              if (e.blocksProvisioningFallback) rethrow;
              debugPrint('[VPN] stealth bundle refresh failed: $e');
            } catch (e) {
              debugPrint('[VPN] stealth bundle refresh failed: $e');
            }
          }

          if (generation != _generation) return;
          // Filter candidate transports to what this node/bundle actually supports.
          final permitted = mode.value.transports.where((t) {
            if (t == Transport.wireguard) return true;
            return bundle.hasStealth && target.supportsStealth;
          }).toList();
          final candidates = orderCarriers(
            mode: mode.value,
            permitted: permitted,
            enabled: _adaptiveAuto,
            lastGood: _carrierMemory,
            now: carrierClock?.call() ?? DateTime.now(),
            nodeId: target.id,
            configFingerprint: carrierFingerprint(
              endpoint: bundle.endpoint,
              serverPublicKey: bundle.serverPublicKey,
              mode: mode.value,
            ),
            udpAvailable: udpAvailable,
          );
          if (candidates.isEmpty) {
            error.value = 'No usable transport for this node';
            stage.value = VpnStage.error;
            return;
          }

          debugPrint(
            '[VPN] mode=${mode.value.label} · try order: '
            '${candidates.map((t) => t.label).join(' → ')}',
          );

          final resolvedHosts = PlatformCapabilities.usesDesktopVpnRunner
              ? const <String, String>{}
              : await SingboxConfigBuilder.resolveDialHosts(bundle);

          // Transports whose tunnel came up but carried no traffic. When every
          // candidate ends this way the node itself is not forwarding.
          var noEgress = 0;
          for (var i = 0; i < candidates.length; i++) {
            if (generation != _generation) return;
            if (_cancelRequested) break;
            final t = candidates[i];
            try {
              if (!bundle.installsSealedPsk && PqServices.policy.policy.value.isRequired) {
                throw const PqBlockedException(PqReason.pqUnavailable, 'Your workspace requires a sealed WireGuard key');
              }
              stage.value = VpnStage.connecting;
              final config = SingboxConfigBuilder.build(
                bundle: bundle,
                transport: t,
                clientPrivateKey: privateToUse,
                // Windows/Linux use a local mixed proxy. Apple and Android
                // builds use their OS-managed full-device tunnel.
                useSystemTunnel: !PlatformCapabilities.usesDesktopVpnRunner,
                resolvedHosts: resolvedHosts,
                allowLan: _allowLan,
                verboseLogs: _verboseLogs,
                // Null unless the user explicitly shared one peer and one port.
                // The private-network client is not called on this path.
                share: _explicitShare,
                concurrent: _concurrentPlan,
              );
              if (i > 0 || holding) {
                // The swap: the held tunnel goes only now.
                holding = holdingBlock = false;
                await _ensureTunnelStopped();
              }
              if (generation != _generation) return;
              if (_cancelRequested) break;
              _startingClassical = !bundle.installsSealedPsk;
              _probeInstallation = Object();
              _sealedProbeTag = bundle.installsSealedPsk ?
                  (config['inbounds'] as List).last['tag'] as String : null;
              activeTransport.value = t;
              pqSealedPskProven.value = false;
              _sealedPskAwaitingProbe = false;
              final srv = bundle.serverPublicKey;
              final srvShort = srv.length > 8 ? '${srv.substring(0, 8)}…' : srv;
              debugPrint(
                '[VPN] trying ${t.label} → ${bundle.dialTarget(t)} '
                '(wg ${bundle.address}, srv $srvShort)',
              );
              var ok = await _armAndStart(
                _engineOperation<void>(
                  generation,
                  () => _engine.start(
                    jsonEncode(config),
                    profileName: 'Erebrus · ${target.name}',
                    splitTunnel: _splitTunnelConfig(),
                    preserveProxy: _preserveProxy,
                    killSwitch: _killSwitchEnabled,
                    allowLan: _allowLan,
                  ),
                ),
              );
              if (generation != _generation) return;
              if (!ok) {
                // Native tunnel may be up while EventChannel/method-channel was blocked (e.g. main-thread ANR).
                final native = await _engine.stage().catchError(
                  (_) => VpnStage.disconnected,
                );
                if (native == VpnStage.connected) {
                  ok = true;
                  debugPrint(
                    '[VPN] ${t.label} native connected (stage event missed)',
                  );
                }
              }
              debugPrint(
                '[VPN] ${t.label} finished stage=${stage.value.name} ok=$ok',
              );
              if (ok) {
                final ready = t == Transport.wireguard
                    ? await _waitWireGuardReady()
                    : await _waitStealthReady();
                if (generation != _generation) return;
                if (_cancelRequested) break;
                if (!ready) {
                  debugPrint(
                    '[VPN] ${t.label} tunnel up but no egress — trying next transport',
                  );
                  noEgress++;
                  await _ensureTunnelStopped();
                  continue;
                }
              }
              if (generation != _generation) return;
              if (ok) {
                final terminalRevision = _terminalRevision;
                tunnelHealthy.value = false;
                await _engineOperation<void>(generation, () async {
                  await beforeSessionSave?.call();
                  if (generation != _generation) return;
                  await VpnSessionStore.save(
                    node: target,
                    transport: t,
                    mode: mode.value,
                    profileName: 'Erebrus · ${target.name}',
                  );
                });
                if (generation != _generation) return;
                if (terminalRevision == _terminalRevision &&
                    PlatformCapabilities.supportsOnDemand &&
                    Get.isRegistered<AppSettingsController>() &&
                    Get.find<AppSettingsController>()
                        .autoConnectOnLaunch
                        .value) {
                  await _engine.setOnDemandEnabled(true);
                }
                if (generation != _generation) return;
                final verified = await _engine.verifyConnection().catchError(
                  (_) => false,
                );
                if (generation != _generation) return;
                if (!verified || terminalRevision != _terminalRevision) {
                  tunnelHealthy.value = false;
                  stage.value = VpnStage.error;
                  activeTransport.value = null;
                  _blockIfRequired();
                  error.value =
                      'Connection lost — protection could not be verified';
                  if (_killSwitchEnabled) _pendingDropGeneration = generation;
                  return;
                }
                _wasConnected = true;
                tunnelHealthy.value = true;
                // Egress went through the WireGuard endpoint (route final),
                // which needs a completed handshake with this config's PSK.
                pqSealedPskProven.value = bundle.installsSealedPsk;
                if (bundle.installsSealedPsk) {
                  debugPrint('[PQ] ${VpnPqLabel.pqPsk.wire} on ${target.name}');
                }
                _confirmedTransport = t;
                if (_adaptiveAuto) {
                  _carrierMemory = CarrierMemory(
                    nodeId: target.id,
                    configFingerprint: carrierFingerprint(
                      endpoint: bundle.endpoint,
                      serverPublicKey: bundle.serverPublicKey,
                      mode: mode.value,
                    ),
                    transport: t,
                    at: carrierClock?.call() ?? DateTime.now(),
                  );
                }
                activeTransport.value = t;
                stage.value = VpnStage.connected;
                error.value = null;
                _preserveProxy = false;
                unawaited(_probeEgressIp());
                debugPrint(
                  '[VPN] connected · mode=${mode.value.label} · transport=${t.label} · '
                  'config=${t == Transport.wireguard ? "direct-wg" : "stealth-singbox"}',
                );
                return;
              }
            } on PqBlockedException {
              rethrow;
            } catch (e) {
              if (holding) rethrow;
              debugPrint('[VPN] transport ${t.label} failed: $e');
            }
            if (generation != _generation) return;
            _wasConnected = false;
            if (_cancelRequested) break;
            await _ensureTunnelStopped();
          }
          if (generation != _generation) return;
          _wasConnected = false;
          if (_cancelRequested) {
            await _finishCancelled();
            return;
          }
          await _engineOperation<void>(
            generation,
            () => _engine.stop(preserveProxy: _preserveProxy),
          );
          if (generation != _generation) return;
          _confirmedTransport = null;
          activeTransport.value = null;
          final failure = noEgress == candidates.length
              ? '${target.name} is not passing traffic — pick another node'
              : await _connectFailureMessage();
          if (generation != _generation) return;
          error.value = failure;
          _blockIfRequired();
          stage.value = VpnStage.error;
          // One full pass is the verdict: re-running every transport only
          // keeps the device behind a tunnel that carries nothing.
          break;
        } on PqBlockedException catch (e) {
          if (generation != _generation) return;
          // Policy or capability refused a PQ tunnel: no fallback to a tunnel
          // without the PSK (V3).
          debugPrint('[PQ] ${VpnPqLabel.blocked.wire} · ${e.reason}');
          _wasConnected = false;
          if (_cancelRequested) {
            await _finishCancelled();
            return;
          }
          _confirmedTransport = null;
          activeTransport.value = null;
          pqBlockedReason.value = e.reason;
          error.value = e.message;
          stage.value = VpnStage.error;
          break;
        } on GatewayException catch (e) {
          if (generation != _generation) return;
          debugPrint('[VPN] connect gateway error (attempt $attempt): $e');
          _wasConnected = false;
          if (_cancelRequested) {
            await _finishCancelled();
            return;
          }
          if (holding &&
              _gatewayUnreachable(e) &&
              !PlatformCapabilities.usesDesktopVpnRunner &&
              !(holdingBlock && _blockPassesGateway)) {
            // The gateway could not be reached through the tunnel that is
            // up. Set it aside and provision once more.
            debugPrint('[VPN] gateway unreachable through the running tunnel');
            holding = holdingBlock = false;
            holdingBlock = holding = await _setAsideHeldTunnel(generation);
            if (generation != _generation) return;
            attempt--;
            continue;
          }
          if (attempt == 0 && providedBundle == null && e.isClientNotFound) {
            debugPrint(
              '[VPN] gateway has no client for the current WG key — rotating and retrying once',
            );
            await _rotateWgKeys();
            continue;
          }
          _confirmedTransport = null;
          activeTransport.value = null;
          error.value = friendlyGatewayError(e, nodeName: target.name);
          stage.value = VpnStage.error;
          degraded = e.isNodeDegraded;
          break;
        } catch (e) {
          if (generation != _generation) return;
          debugPrint('[VPN] connect error: $e');
          _wasConnected = false;
          if (_cancelRequested) {
            await _finishCancelled();
            return;
          }
          _confirmedTransport = null;
          activeTransport.value = null;
          error.value = friendlyGatewayError(e, nodeName: target.name);
          stage.value = VpnStage.error;
          break;
        }
      }
    } catch (e) {
      debugPrint('[VPN] connect transition error: $e');
      if (generation == _generation) {
        stage.value = VpnStage.error;
        tunnelHealthy.value = false;
        activeTransport.value = null;
        error.value = 'Connection transition could not be verified';
      }
    } finally {
      _connectFailure =
          generation == _generation && stage.value == VpnStage.error
          ? error.value
          : null;
      if (generation == _generation || _cancelRequested) {
        _connectInProgress = false;
        _startingClassical = false;
      }
      if (generation == _generation && stage.value == VpnStage.error) {
        debugPrint('[VPN] connect failed: ${error.value}');
      }
      if (generation == _generation &&
          stage.value == VpnStage.error &&
          holding &&
          !_cancelRequested) {
        // Failed before the swap: what was running still is.
        await _keepHeldTunnel(
          generation,
          blocking: holdingBlock,
          node: heldNode,
        );
      } else if (generation == _generation &&
          stage.value == VpnStage.error &&
          !wasProtected) {
        // Nothing was protected before this attempt: release the tunnel and
        // any system proxy instead of falling back to the kill switch.
        _pendingDropGeneration = null;
        _preserveProxy = false;
        await _engineOperation<void>(
          generation,
          () => _engine.stop(),
        ).catchError((_) {});
      } else if (generation == _generation &&
          _pendingDropGeneration == generation) {
        await _drainUnexpectedDrop();
      } else if (generation == _generation &&
          stage.value == VpnStage.error &&
          _preserveProxy &&
          _killSwitchEnabled) {
        await _engageKillSwitch();
      }
      if (degraded) _offerAnotherNode(target);
    }
  }

  /// User-initiated abort of an in-flight [connect] — stops the engine and
  /// returns the UI to disconnected without surfacing an error.
  Future<void> cancelConnect() async {
    if (!_connectInProgress && !killSwitchEngaging.value) return;
    debugPrint('[VPN] connect cancelled by user');
    await disconnect();
  }

  /// Cleanup shared by every cancelled-connect exit path.
  Future<void> _finishCancelled() async {
    await disconnect();
    debugPrint('[VPN] connect aborted — back to disconnected');
  }

  Future<void> disconnect() async {
    final generation = ++_generation;
    _resetBlockedRecovery();
    _userDisconnecting = true;
    _startingClassical = false;
    _sealedProbeTag = null;
    _probeInstallation = Object();
    _kindRecheck?.cancel();
    _firstUnreadableKindAt = null;
    // Also aborts any connect() still running its transport loop.
    _cancelRequested = true;
    _preserveProxy = false;
    killSwitchBlocking.value = false;
    killSwitchEngaging.value = false;
    _wasConnected = false;
    _confirmedTransport = null;
    activeTransport.value = null;
    error.value = null;
    pqSealedPskProven.value = false;
    _sealedPskAwaitingProbe = false;
    pqBlockedReason.value = null;
    egressIp.value = null;
    egressIpLoading.value = false;
    stage.value = VpnStage.disconnecting;
    try {
      await _engineOperation<void>(generation, () => _engine.stop());
      if (generation != _generation) return;
      final current = await _engine.stage();
      if (generation != _generation) return;
      if (current != VpnStage.disconnected) {
        throw StateError('Stop not verified');
      }
      stage.value = VpnStage.disconnected;
    } catch (_) {
      if (generation != _generation) return;
      stage.value = VpnStage.error;
      error.value = 'Disconnect could not be verified — retry disconnect';
    }
    if (generation != _generation) return;
    tunnelHealthy.value = false;
    _userDisconnecting = false;
    _restorePreferredMode();
    await _engineOperation<void>(generation, VpnSessionStore.clear);
  }

  Future<void> releaseKillSwitchIfActive() async {
    if (!killSwitchBlocking.value &&
        !killSwitchEngaging.value &&
        !_preserveProxy) {
      return;
    }
    await disconnect();
  }

  void _restorePreferredMode() {
    if (!Get.isRegistered<AppSettingsController>()) return;
    mode.value = Get.find<AppSettingsController>().defaultProtocol.value;
  }

  Future<void> _probeEgressIp() async {
    if (!isConnected || killSwitchBlocking.value || killSwitchEngaging.value) {
      return;
    }
    if (egressIpLoading.value) return;
    final generation = _generation;
    egressIpLoading.value = true;
    try {
      final ip = await _fetchEgress();
      if (generation == _generation && isConnected) _recordEgressResult(ip);
      debugPrint('[VPN] egress IP probe → ${ip ?? "failed"}');
    } finally {
      if (generation == _generation) egressIpLoading.value = false;
    }
  }

  // ── Tunnel health monitor ─────────────────────────────────────────────
  // Native reports "connected" when the OS TUN opens, not when the inner
  // WireGuard handshake completes (see ErebrusVpnService.openTun). connect()
  // verifies egress before celebrating, but syncWithNative() and long-lived
  // sessions have no such gate — so re-probe periodically and flag the
  // "TUN up, nothing flows" state instead of showing PROTECTED forever.

  void _startHealthMonitor() {
    _egressFailures = 0;
    _healthRxMark = null;
    _scheduleHealthCheck(_healthInterval);
  }

  /// VPN-04: the probe calls third-party IP-echo services, so it runs less
  /// often in the background, where on Android the app keeps running.
  Duration get _healthInterval => _inBackground
      ? const Duration(minutes: 5)
      : const Duration(seconds: 45);

  bool _inBackground = false;

  /// Received bytes at the last health check, or null before the first.
  int? _healthRxMark;

  /// Received traffic since the last check that proves the tunnel carries
  /// data, so the probe is skipped. Well above what a probe itself receives.
  static const healthRxProof = 32 * 1024;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final background =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (background == _inBackground) return;
    _inBackground = background;
    if (background) return;
    // Back in front: checks return to the foreground pace.
    if (_healthTimer != null && _egressFailures == 0) {
      _scheduleHealthCheck(_healthInterval);
    }
    if (_recoveryTimer?.isActive == true) {
      _recoveryDelay = blockedRetryFirst;
      _scheduleBlockedRecovery();
    }
  }

  void _stopHealthMonitor() {
    _healthTimer?.cancel();
    _healthTimer = null;
    _healthRxMark = null;
    _egressFailures = 0;
    tunnelHealthy.value = false;
    tunnelVerifying.value = false;
  }

  void _scheduleHealthCheck(Duration delay) {
    _healthTimer?.cancel();
    _healthTimer = Timer(delay, () async {
      if (!isConnected ||
          killSwitchBlocking.value ||
          killSwitchEngaging.value) {
        return;
      }
      // Traffic received since the last check shows the tunnel works, so
      // no probe is needed. A tunnel not yet proven, or already failing a
      // probe, is always probed.
      final rx = stats.value.rxBytes;
      final mark = _healthRxMark;
      _healthRxMark = rx;
      if (mark != null &&
          rx - mark >= healthRxProof &&
          tunnelHealthy.value &&
          _egressFailures == 0 &&
          !_sealedPskAwaitingProbe) {
        _scheduleHealthCheck(_healthInterval);
        return;
      }
      final generation = _generation;
      final ip = await _fetchEgress();
      if (!isConnected || generation != _generation) return;
      _recordEgressResult(ip);
      // Re-check quickly while degraded so recovery/confirmation is prompt.
      _scheduleHealthCheck(
        _egressFailures > 0 ? const Duration(seconds: 10) : _healthInterval,
      );
    });
  }

  void _recordEgressResult(String? ip) {
    tunnelVerifying.value = false;
    if (ip != null) {
      if (!tunnelHealthy.value) debugPrint('[VPN] tunnel egress recovered');
      _egressFailures = 0;
      tunnelHealthy.value = true;
      egressIp.value = ip;
      if (_sealedPskAwaitingProbe) {
        _sealedPskAwaitingProbe = false;
        pqSealedPskProven.value = true;
        debugPrint('[PQ] ${VpnPqLabel.pqPsk.wire} (adopted tunnel proven)');
      }
      return;
    }
    _egressFailures += 1;
    tunnelHealthy.value = false;
    egressIp.value = null;
    if (_egressFailures == 1) _scheduleHealthCheck(const Duration(seconds: 10));
    if (_egressFailures >= 2) {
      debugPrint('[VPN] tunnel up but egress failing — flagging unhealthy');
      stage.value = VpnStage.error;
      activeTransport.value = null;
      _blockIfRequired();
      error.value = 'Connection health could not be verified';
      // A sealed tunnel that lost egress has a network problem, not a policy
      // breach. It stays up as it would under `preferred`, behind the kill
      // switch when that is on. Stopping it would also turn On Demand off.
      // An unread kind is the same case until the recheck: two egress misses
      // must not disconnect it before that read comes back.
      if (_firstUnreadableKindAt != null) return;
      if (PqServices.policy.policy.value.isRequired &&
          _sealedProbeTag == null) {
        unawaited(_stopForRequiredPolicy());
      } else if (_killSwitchEnabled) {
        unawaited(_engageKillSwitch());
      }
    }
  }

  /// Reads the running tunnel's kind. A null reply is retried: one timeout
  /// must not be treated as a classical tunnel.
  Future<String?> _readLiveKind() async {
    for (var attempt = 0; attempt < 3; attempt++) {
      final kind = await _engine.activeTunnelKind();
      if (kind != null && kind.isNotEmpty) return kind;
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    return null;
  }

  bool _explicitlyUnsealed(String? kind) =>
      kind == SingboxConfigBuilder.localMixedInboundTag || kind == 'block';

  /// Runs [_enforceRequiredOnNativeTunnel] from a worker or a timer, where
  /// nothing awaits it: an error is logged, not left unhandled.
  void _recheckNativeTunnel() {
    unawaited(_enforceRequiredOnNativeTunnel().catchError((Object e) {
      debugPrint('[PQ] native tunnel check failed (${e.runtimeType})');
    }));
  }

  /// Under `required`, stops a native tunnel that is not sealed, whatever
  /// the UI stage says: one left up after a failed health check, or adopted
  /// with a kind that could not be read. A sealed tunnel is kept, and adopted
  /// for its egress probe when the UI shows it connected. A kind that cannot
  /// be read is read again after [kindRecheckDelay], and a second miss stops
  /// the tunnel.
  ///
  /// The policy worker, the recheck timer and the end of a sync can all
  /// trigger it. A trigger while a check runs shares that run and asks for
  /// one more pass, so two checks never read the tunnel at the same time.
  Future<void> _enforceRequiredOnNativeTunnel() {
    final running = _enforcing;
    if (running != null) {
      _enforceAgain = true;
      return running;
    }
    return _enforcing = _enforceRequiredPasses();
  }

  Future<void> _enforceRequiredPasses() async {
    try {
      do {
        _enforceAgain = false;
        await _enforceRequiredOnce();
      } while (_enforceAgain);
    } finally {
      _enforcing = null;
    }
  }

  Future<void> _enforceRequiredOnce() async {
    _kindRecheck?.cancel();
    if (_syncingNative) {
      // Dropping the check here would leave the tunnel unchecked: the sync
      // that scheduled this recheck may still be running, or the sync read
      // the tunnel before the policy changed.
      if (_firstUnreadableKindAt != null) {
        _kindRecheck = Timer(kindRecheckDelay, _recheckNativeTunnel);
      } else {
        _policyCheckAfterSync = true;
      }
      return;
    }
    if (!PqServices.policy.policy.value.isRequired ||
        _sealedProbeTag != null ||
        _connectInProgress ||
        _syncingNative ||
        _userDisconnecting ||
        killSwitchEngaging.value ||
        killSwitchBlocking.value) {
      return;
    }
    final generation = _generation;
    final native = await _engine.stage().catchError(
      (_) => VpnStage.disconnected,
    );
    if (generation != _generation) return;
    if (native != VpnStage.connected) {
      _firstUnreadableKindAt = null;
      return;
    }
    final kind = await _readLiveKind();
    if (generation != _generation ||
        !PqServices.policy.policy.value.isRequired ||
        _sealedProbeTag != null) {
      return;
    }
    if (kind != null &&
        kind.startsWith(SingboxConfigBuilder.sealedProbePrefix)) {
      _firstUnreadableKindAt = null;
      if (isConnected) {
        _sealedProbeTag = kind;
        _probeInstallation = Object();
        pqSealedPskProven.value = false;
        _sealedPskAwaitingProbe = true;
        unawaited(_probeEgressIp());
      }
      return;
    }
    if (kind == null) {
      // A miss counts as the second only once the delay has passed since
      // the first. Before that, wait out the rest of the delay.
      final first = _firstUnreadableKindAt;
      final waited = first == null
          ? Duration.zero
          : DateTime.now().difference(first);
      if (first == null || waited < kindRecheckDelay) {
        _firstUnreadableKindAt = first ?? DateTime.now();
        _kindRecheck = Timer(kindRecheckDelay - waited, _recheckNativeTunnel);
        return;
      }
    }
    _firstUnreadableKindAt = null;
    // native was read as connected above. On a cold start the UI flags are
    // still false, and this can run after sync has cleared _syncingNative.
    await _stopForRequiredPolicy(nativeWasConnected: true);
  }

  /// [nativeWasConnected] records an OS tunnel the caller already observed.
  /// The UI flags can all be false once sync has finished a cold start.
  Future<void> _stopForRequiredPolicy({bool nativeWasConnected = false}) async {
    final wasProtected =
        nativeWasConnected || isConnected || _wasConnected || _syncingNative;
    final generation = _generation + 1;
    final stopping = disconnect();
    pqBlockedReason.value = PqReason.pqUnavailable;
    await stopping;
    if (generation != _generation) return;
    // A policy change can interrupt an in-flight connect. Its generation has
    // been invalidated and must never re-enable its profile.
    _connectInProgress = false;
    stage.value = VpnStage.error;
    if (error.value == null) error.value = 'Your workspace requires a sealed WireGuard key';
    if (wasProtected && _killSwitchEnabled) await _engageKillSwitch();
  }

  /// Under `required`, a tunnel that came up but carried no traffic is a
  /// failed handshake (V3): `blocked` with PQ_UNAVAILABLE, not a generic
  /// error on a `classical` label.
  void _blockIfRequired() {
    if (PqServices.policy.policy.value.isRequired) {
      pqBlockedReason.value = PqReason.pqUnavailable;
    }
  }

  bool get _killSwitchEnabled =>
      Get.isRegistered<AppSettingsController>() &&
      Get.find<AppSettingsController>().killSwitchEnabled.value;

  /// "Allow LAN access" (on by default); read at each connect.
  bool get _allowLan =>
      !Get.isRegistered<AppSettingsController>() ||
      Get.find<AppSettingsController>().allowLan.value;

  /// "Detailed tunnel logs" (off by default); read at each connect.
  bool get _verboseLogs =>
      Get.isRegistered<AppSettingsController>() &&
      Get.find<AppSettingsController>().verboseTunnelLogs.value;

  /// One explicit inbound share, or null. Connect does not call the
  /// private-network client. A share is used only after that control builds
  /// one [TunnelShare] while the flag is on.
  ConcurrentRoutePlan? get _concurrentPlan {
    if (!Get.isRegistered<ConcurrentSession>()) return null;
    return Get.find<ConcurrentSession>().planOrNull();
  }

  TunnelShare? get _explicitShare {
    if (!Get.isRegistered<PrivateNetworkController>()) return null;
    final setting =
        Get.isRegistered<AppSettingsController>() &&
        Get.find<AppSettingsController>().privateNetworks.value;
    if (!privateNetworksEnabled(setting: setting)) return null;
    return Get.find<PrivateNetworkController>().share.value;
  }

  SplitTunnelConfig _splitTunnelConfig() {
    if (!Get.isRegistered<AppSettingsController>()) {
      return const SplitTunnelConfig();
    }
    return Get.find<AppSettingsController>().activeSplitTunnelConfig();
  }

  void _stopBlockingMonitor() {
    ++_blockingCheckRevision;
    _blockingTimer?.cancel();
    _blockingTimer = null;
  }

  void _scheduleBlockingCheck() {
    final generation = _generation;
    final revision = _blockingCheckRevision;
    bool isCurrent() =>
        generation == _generation &&
        revision == _blockingCheckRevision &&
        killSwitchBlocking.value;
    _blockingTimer?.cancel();
    _blockingTimer = Timer(const Duration(seconds: 5), () async {
      if (!isCurrent()) return;
      if (_blockingCheckInProgress) {
        _scheduleBlockingCheck();
        return;
      }
      _blockingCheckInProgress = true;
      bool verified;
      try {
        verified = await _engine.verifyBlocking();
      } catch (_) {
        verified = false;
      } finally {
        _blockingCheckInProgress = false;
      }
      if (!isCurrent()) return;
      if (verified) {
        _scheduleBlockingCheck();
        return;
      }
      ++_terminalRevision;
      killSwitchBlocking.value = false;
      tunnelHealthy.value = false;
      stage.value = VpnStage.error;
      activeTransport.value = null;
      egressIp.value = null;
      egressIpLoading.value = false;
      _wasConnected = false;
      _preserveProxy = true;
      error.value =
          'Kill switch protection could not be verified — reconnect or disconnect to retry';
      if (!_blockRecoveryUsed && _killSwitchEnabled) {
        _blockRecoveryUsed = true;
        _pendingDropGeneration = generation;
        await _drainUnexpectedDrop();
      }
    });
  }

  Future<void> _engageKillSwitch({bool force = false}) async {
    if (killSwitchBlocking.value ||
        killSwitchEngaging.value ||
        _userDisconnecting ||
        _connectInProgress ||
        (!force && !_killSwitchEnabled)) {
      return;
    }
    final generation = ++_generation;
    _preserveProxy = true;
    _wasConnected = false;
    killSwitchBlocking.value = false;
    killSwitchEngaging.value = true;
    stage.value = VpnStage.error;
    tunnelHealthy.value = false;
    activeTransport.value = null;
    egressIp.value = null;
    egressIpLoading.value = false;
    error.value = blockingMessage;
    try {
      final verified = await _startBlockProfile(generation);
      if (generation != _generation) return;
      if (!verified) throw StateError('Blocking not verified');
      await _markBlocking(generation);
      if (generation != _generation || !killSwitchBlocking.value) return;
      debugPrint(
        '[VPN] kill switch engaged — replaced tunnel with block config',
      );
    } catch (_) {
      if (generation != _generation) return;
      debugPrint('[VPN] kill switch engage failed — tearing down block tunnel');
      // An unverified block tunnel still captures all traffic (including the
      // app's own gateway/login calls) while the UI reports it as not
      // blocking. Never leave it half-up.
      _preserveProxy = false;
      await _engineOperation<void>(
        generation,
        () => _engine.stop(),
      ).catchError((_) {});
      await VpnSessionStore.clear().catchError((_) {});
      killSwitchBlocking.value = false;
      error.value =
          'Kill switch protection could not be verified — reconnect or disconnect to retry';
      stage.value = VpnStage.error;
    } finally {
      if (generation == _generation) killSwitchEngaging.value = false;
      await _drainUnexpectedDrop();
    }
  }

  // ── Recovery while blocked (VPN-04) ───────────────────────────────────
  // The kill switch engages after two missed egress probes. Without a retry,
  // a short outage (a lift, a tunnel) left the device blocked until the user
  // came back. While blocked, the gateway is checked with backoff, and the
  // connect is retried once it answers.

  /// First wait before checking the gateway; it doubles up to
  /// [blockedRetryMax].
  @visibleForTesting
  Duration blockedRetryFirst = const Duration(seconds: 15);
  static const blockedRetryMax = Duration(minutes: 5);

  /// Connect attempts per blocked spell. A node that keeps failing must not
  /// swap tunnels forever; the user's next connect starts a new count.
  static const blockedRetryConnects = 3;

  Timer? _recoveryTimer;
  late Duration _recoveryDelay = blockedRetryFirst;
  int _recoveryConnects = 0;
  bool _recoveringConnect = false;
  ({String nodeId, CredentialBundle? bundle, String? privateKey})?
  _lastRequest;

  void _resetBlockedRecovery() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryDelay = blockedRetryFirst;
    _recoveryConnects = 0;
  }

  void _onBlockingChanged(bool blocking) {
    // A retry's own connect clears and sets the flag; the retry loop
    // continues itself.
    if (_recoveringConnect) return;
    if (blocking) {
      // A new blocked spell.
      _resetBlockedRecovery();
      _scheduleBlockedRecovery();
    } else {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
    }
  }

  bool get _mayRecover =>
      killSwitchBlocking.value &&
      !killSwitchEngaging.value &&
      !_connectInProgress &&
      !_userDisconnecting &&
      _killSwitchEnabled &&
      selectedNode.value != null;

  void _scheduleBlockedRecovery() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    if (_recoveryConnects >= blockedRetryConnects) return;
    final delay = _recoveryDelay;
    _recoveryTimer = Timer(delay, () async {
      _recoveryTimer = null;
      if (!_mayRecover) return;
      _recoveryDelay = delay * 2 > blockedRetryMax
          ? blockedRetryMax
          : delay * 2;
      // A block profile adopted from an earlier launch may not let the
      // gateway through; the connect itself replaces it with one that does.
      final checkable =
          PlatformCapabilities.usesDesktopVpnRunner || _blockPassesGateway;
      final reachable =
          !checkable ||
          await (gatewayProbe?.call() ?? _gatewayReachable()).catchError(
            (Object _) => false,
          );
      if (!_mayRecover) return;
      if (!reachable) {
        _scheduleBlockedRecovery();
        return;
      }
      _recoveryConnects++;
      debugPrint(
        '[VPN] gateway reachable while blocked — reconnecting '
        '($_recoveryConnects/$blockedRetryConnects)',
      );
      final node = selectedNode.value!;
      final last = _lastRequest;
      final reuse = last != null && last.nodeId == node.id;
      _recoveringConnect = true;
      try {
        await connect(
          node: node,
          providedBundle: reuse ? last.bundle : null,
          clientPrivateKey: reuse ? last.privateKey : null,
        );
      } finally {
        _recoveringConnect = false;
      }
      if (killSwitchBlocking.value) _scheduleBlockedRecovery();
    });
  }

  /// Whether the gateway answers HTTP at all. Through the block profile
  /// this goes out by its gateway exception.
  Future<bool> _gatewayReachable() async {
    final gateway = _gatewayUri;
    if (gateway == null) return false;
    final client = GatewayHttp.createClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client
          .headUrl(gateway.replace(path: '/'))
          .timeout(const Duration(seconds: 8));
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      await response.drain<void>();
      return true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// No answer from the gateway at all: a transport failure, not a refusal.
  static bool _gatewayUnreachable(GatewayException e) =>
      e.statusCode == null && e.code == null && !e.blocksProvisioningFallback;

  /// Takes down the held tunnel before provisioning, because the gateway
  /// could not be reached through it. With the kill switch on, the block
  /// profile replaces it and lets only the gateway through, so nothing else
  /// leaves outside a tunnel meanwhile. Returns whether the block profile is
  /// up; otherwise nothing is.
  Future<bool> _setAsideHeldTunnel(int generation) async {
    if (_killSwitchEnabled) {
      // A transient start or verification failure may recover. Only retry
      // the block itself until it is verified, never unprotected provisioning.
      for (var attempt = 0; attempt < 2; attempt++) {
        if (generation != _generation || _cancelRequested) return false;
        try {
          if (await _startBlockProfile(generation)) return true;
        } catch (_) {
          if (attempt == 1) rethrow;
        }
      }
      if (generation != _generation) return false;
      throw StateError('Kill switch could not be verified');
    }
    await _engineOperation<void>(
      generation,
      () => _engine.stop(preserveProxy: _preserveProxy),
    );
    return false;
  }

  /// A switch failed before the swap, so the tunnel or block profile that ran
  /// before it still does. Adopts it again, keeping the failure's reason.
  Future<void> _keepHeldTunnel(
    int generation, {
    required bool blocking,
    required VpnNode? node,
  }) async {
    final reason = error.value;
    _pendingDropGeneration = null;
    if (blocking) {
      await _markBlocking(generation);
      if (generation != _generation) return;
      if (reason != null && reason.isNotEmpty) {
        error.value = '$reason. ${error.value}';
      }
      return;
    }
    // The saved session names the node; this covers a tunnel without one.
    if (node != null) selectedNode.value = node;
    await syncWithNative();
    if (generation != _generation) return;
    if (!isConnected && !killSwitchBlocking.value) {
      // It went down while the new node was provisioned: the drop the stage
      // listener left alone during the connect.
      stage.value = VpnStage.error;
      error.value = reason;
      if (_killSwitchEnabled) await _engageKillSwitch();
      return;
    }
    final kept = selectedNode.value;
    if (isConnected && kept != null && reason != null && reason.isNotEmpty) {
      error.value = '$reason. Still connected to ${kept.name}.';
    }
  }

  /// The gateway's address. The mobile block profile lets it through, so
  /// the app can provision a node while everything else is blocked.
  Uri? get _gatewayUri {
    if (!Get.isRegistered<GatewayController>()) return null;
    final uri = Uri.tryParse(Get.find<GatewayController>().client.baseUrl);
    return uri == null || uri.host.isEmpty ? null : uri;
  }

  /// Set once this process started the block profile, so it lets the
  /// gateway through. One adopted from an earlier launch may predate that.
  bool _blockPassesGateway = false;

  /// Replaces whatever runs with the kill-switch block profile and waits
  /// until blocking is verified. False when it is not, or when [generation]
  /// moved on.
  Future<bool> _startBlockProfile(int generation) async {
    await _engineOperation<void>(
      generation,
      () => _engine.stop(preserveProxy: true),
    );
    if (generation != _generation) return false;
    final gateway = _gatewayUri;
    final config = SingboxConfigBuilder.killSwitchBlockConfig(
      allowLan: _allowLan,
      gatewayHost: gateway?.host,
      gatewayPort: gateway?.port ?? 443,
    );
    await _engineOperation<void>(
      generation,
      () => _engine.start(
        jsonEncode(config),
        profileName: 'Erebrus · Kill switch',
        splitTunnel: _splitTunnelConfig(),
        preserveProxy: true,
        killSwitch: true,
        allowLan: _allowLan,
      ),
    );
    if (generation != _generation) return false;
    final terminalRevision = _terminalRevision;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    var verified = false;
    do {
      verified = await _engine.verifyBlocking();
      if (generation != _generation) return false;
      if (verified) break;
      final current = await _engine.stage();
      if (generation != _generation) return false;
      if (current == VpnStage.error ||
          current == VpnStage.connected ||
          (PlatformCapabilities.usesDesktopVpnRunner &&
              current != VpnStage.connecting)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } while (DateTime.now().isBefore(deadline));
    final blocking =
        verified &&
        _engine.isBlocking &&
        terminalRevision == _terminalRevision;
    if (blocking) _blockPassesGateway = true;
    return blocking;
  }

  /// Reports the verified block profile as the active kill switch and saves
  /// the session, so a relaunch adopts it as blocking.
  Future<void> _markBlocking(int generation) async {
    killSwitchBlocking.value = true;
    killSwitchEngaging.value = false;
    error.value = blockingMessage;
    final node = selectedNode.value;
    if (node == null) return;
    await _engineOperation<void>(generation, () async {
      await beforeSessionSave?.call();
      if (generation != _generation) return;
      await VpnSessionStore.save(
        node: node,
        transport: _confirmedTransport ?? Transport.wireguard,
        mode: mode.value,
        profileName: 'Erebrus · Kill switch',
        killSwitchActive: true,
      );
    });
  }

  Future<void> toggle() => isConnected ? disconnect() : connect();

  /// Waits until the local sing-box mixed inbound accepts TCP (egress probe target).
  Future<bool> _waitLocalMixedProxy({
    int attempts = 40,
    Duration interval = const Duration(milliseconds: 250),
  }) async {
    if (egressProbe != null) return true;
    final host = SingboxConfigBuilder.localProxyHost;
    final port = SingboxConfigBuilder.localProxyListenPort(
      systemTunnel: !PlatformCapabilities.usesDesktopVpnRunner,
    );
    for (var i = 0; i < attempts; i++) {
      if (_cancelRequested) return false;
      try {
        final socket = await Socket.connect(
          host,
          port,
          timeout: const Duration(milliseconds: 200),
        );
        await socket.close();
        debugPrint('[VPN] mixed proxy ready at $host:$port');
        return true;
      } catch (_) {
        if (i + 1 < attempts) await Future<void>.delayed(interval);
      }
    }
    debugPrint('[VPN] mixed proxy not ready at $host:$port');
    return false;
  }

  Future<bool> _waitTunnelEgress({
    required String label,
    int attempts = 4,
    Duration interval = const Duration(milliseconds: 400),
  }) async {
    for (var i = 0; i < attempts; i++) {
      if (_cancelRequested) return false;
      final ip = await _fetchEgress();
      if (ip != null) {
        debugPrint('[VPN] $label egress ready → $ip');
        return true;
      }
      if (i + 1 < attempts) await Future<void>.delayed(interval);
    }
    return false;
  }

  /// Direct WireGuard: TUN may be up before UDP handshake completes — verify egress.
  Future<bool> _waitWireGuardReady() async {
    if (Platform.isAndroid && !await _waitLocalMixedProxy(attempts: 24)) {
      return false;
    }
    return _waitTunnelEgress(label: 'WireGuard');
  }

  /// Stealth: wait for mixed-in, then carrier + inner WG, before showing connected.
  /// Probes run in parallel with a hard 3s cap each, so a dead carrier falls
  /// through to the next transport in about 13s instead of appearing hung.
  Future<bool> _waitStealthReady() async {
    if (!await _waitLocalMixedProxy()) return false;
    // Carrier (VLESS/Hy2) and loopback WG peer need a beat after mixed-in is up.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    return _waitTunnelEgress(label: 'Stealth');
  }

  /// Fully tears down the native tunnel before the next transport attempt.
  Future<void> _ensureTunnelStopped() async {
    final generation = _generation;
    if (_cancelRequested) return;
    final now = await _engine.stage();
    if (generation != _generation || now == VpnStage.disconnected) return;
    await _engineOperation<void>(
      generation,
      () => _engine.stop(preserveProxy: _preserveProxy),
    );
    for (var i = 0; i < 50; i++) {
      if (generation != _generation) return;
      final s = await _engine.stage();
      if (s == VpnStage.disconnected) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint(
      '[VPN] stop: timed out waiting for disconnected before transport retry',
    );
  }

  /// Subscribes before [startFuture] completes so fast native errors are not missed.
  /// Also polls native [stage] because Android starts the tunnel asynchronously
  /// after the method channel returns and the EventChannel "connected" event can
  /// be missed, leaving the UI stuck on "connecting" while the OS VPN is up.
  Future<String> _connectFailureMessage() async {
    final native = await _engine.lastTunnelError();
    if (native != null && native.isNotEmpty) {
      if (native.contains('ParsePrefix') || native.contains('ipcidr')) {
        return 'VPN config error — update the Erebrus app to the latest build';
      }
      final short = native.length > 160
          ? '${native.substring(0, 160)}…'
          : native;
      return 'Could not connect — $short';
    }
    final desktop = _engine.desktopPrepareError;
    if (desktop != null && desktop.isNotEmpty) {
      return 'Could not connect — $desktop';
    }
    if (PlatformCapabilities.usesDesktopVpnRunner) {
      return 'Could not connect — verify the desktop VPN engine, then try Stealth or another server';
    }
    return 'Could not connect — try WireGuard or Stealth mode, or pick another server';
  }

  Future<bool> _armAndStart(
    Future<void> startFuture, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final completer = Completer<bool>();
    late StreamSubscription<VpnStage> sub;
    sub = _engine.onStage.listen((s) {
      if (s == VpnStage.connected && !completer.isCompleted) {
        completer.complete(true);
      }
      if (s == VpnStage.error && !completer.isCompleted) {
        completer.complete(false);
      }
    });
    try {
      await startFuture;
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        if (_cancelRequested) return false;
        if (completer.isCompleted) return await completer.future;
        final now = await _engine.stage();
        if (now == VpnStage.connected) return true;
        if (now == VpnStage.error) return false;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      final finalStage = await _engine.stage().catchError(
        (_) => VpnStage.disconnected,
      );
      if (finalStage == VpnStage.connected) return true;
      debugPrint(
        '[VPN] _armAndStart timed out after ${timeout.inSeconds}s (native=${finalStage.name})',
      );
      return false;
    } finally {
      await sub.cancel();
    }
  }

  Future<({String private, String public})> _ensureWgKeys() async {
    final priv = await _readStoredSecret(_kWgPrivate);
    final pub = await _readStoredSecret(_kWgPublic);
    if (priv != null && priv.isNotEmpty && pub != null && pub.isNotEmpty) {
      return (private: priv, public: pub);
    }
    final keys = await _engine.generateWireGuardKeyPair();
    await _writeStoredSecret(_kWgPrivate, keys.private);
    await _writeStoredSecret(_kWgPublic, keys.public);
    return keys;
  }

  Future<String?> _readStoredSecret(String key) =>
      ErebrusSecureStorage.read(key);

  Future<void> _writeStoredSecret(String key, String value) =>
      ErebrusSecureStorage.write(key, value);

  Future<void> _deleteStoredSecret(String key) async {
    try {
      await ErebrusSecureStorage.delete(key);
    } catch (_) {}
  }

  /// The gateway refused [node] as degraded (I2): it stops being offered for
  /// a while, and another node is selected unless a tunnel is still up.
  void _offerAnotherNode(VpnNode node) {
    if (!Get.isRegistered<GatewayController>()) return;
    Get.find<GatewayController>().markNodeUnavailable(node.id);
  }

  Future<void> _rotateWgKeys() async {
    // PSKs belong to the old key's peers, which are being replaced.
    final oldPublic = await _readStoredSecret(_kWgPublic);
    if (oldPublic != null && oldPublic.isNotEmpty) {
      await PqServices.psks.deleteForClientKey(oldPublic);
    }
    await _deleteStoredSecret(_kWgPrivate);
    await _deleteStoredSecret(_kWgPublic);
    final keys = await _engine.generateWireGuardKeyPair();
    await _writeStoredSecret(_kWgPrivate, keys.private);
    await _writeStoredSecret(_kWgPublic, keys.public);
  }

  String _clientName() {
    final platform = defaultTargetPlatform.name;
    return 'erebrus-$platform-${DateTime.now().millisecondsSinceEpoch % 100000}';
  }
}
