import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Last engine fact: sing-box 1.14.9 writes WireGuard peers inside Start and
/// does not call IpcSet again. This manager does not restart the system VPN.
/// It restarts an inner userspace runtime when mesh is enabled.
class WireGuardPeerManager {
  WireGuardPeerManager({
    this.enabled = false,
    InnerMeshRuntime? runtime,
    DateTime Function()? now,
  }) : _runtime = runtime ?? RecordingInnerMeshRuntime(),
       _now = now ?? DateTime.now;

  final bool enabled;
  final InnerMeshRuntime _runtime;
  final DateTime Function() _now;
  final List<AdmittedPeer> _peers = [];
  String? _innerPrivateKey;
  String? _networkId;
  Uint8List? _admissionPublicKey;

  InnerMeshRuntime get runtime => _runtime;

  List<AdmittedPeer> get peers => List.unmodifiable(_peers);

  /// Installs the customer admission public key. A later different key is
  /// refused so a relay cannot swap it.
  PeerChange pinAdmissionKey({
    required String networkId,
    required Uint8List publicKey,
  }) {
    if (!enabled) return _off(publicKey: '');
    if (networkId.trim().isEmpty || publicKey.length != 32) {
      return const PeerChange.refused('Admission public key is invalid');
    }
    final current = _admissionPublicKey;
    if (current != null && !_bytesEqual(current, publicKey)) {
      return const PeerChange.refused('Admission public key is already pinned');
    }
    _networkId = networkId.trim();
    _admissionPublicKey = Uint8List.fromList(publicKey);
    return PeerChange.applied(_runtime.generation);
  }

  Future<PeerChange> add({
    required String publicKey,
    PeerGrant? grant,
    String? innerPrivateKey,
  }) async {
    if (!enabled) return _off(publicKey: publicKey);
    final checked = await _check(publicKey, grant);
    if (checked != null) return checked;
    final key = innerPrivateKey ?? _innerPrivateKey;
    if (key == null || key.isEmpty) {
      return const PeerChange.refused('Inner private key is missing');
    }
    _innerPrivateKey = key;
    _peers.removeWhere((peer) => peer.publicKey == publicKey);
    _peers.add(AdmittedPeer(publicKey: publicKey, grant: grant!));
    return _apply();
  }

  Future<PeerChange> remove({required String publicKey}) async {
    if (!enabled) return _off(publicKey: publicKey);
    final before = _peers.length;
    _peers.removeWhere((peer) => peer.publicKey == publicKey);
    if (_peers.length == before) {
      return PeerChange.refused('Peer is not installed', publicKey: publicKey);
    }
    return _apply();
  }

  Future<PeerChange> update({
    required String publicKey,
    required PeerGrant grant,
  }) async {
    if (!enabled) return _off(publicKey: publicKey);
    if (!_peers.any((peer) => peer.publicKey == publicKey)) {
      return PeerChange.refused('Peer is not installed', publicKey: publicKey);
    }
    final checked = await _check(publicKey, grant);
    if (checked != null) return checked;
    _peers.removeWhere((peer) => peer.publicKey == publicKey);
    _peers.add(AdmittedPeer(publicKey: publicKey, grant: grant));
    return _apply();
  }

  Future<PeerChange?> _check(String publicKey, PeerGrant? grant) async {
    if (publicKey.trim().isEmpty) {
      return const PeerChange.refused('Peer public key is empty');
    }
    final pinned = _admissionPublicKey;
    final networkId = _networkId;
    if (pinned == null || networkId == null) {
      return const PeerChange.refused('Admission public key is not pinned');
    }
    if (grant == null) {
      return PeerChange.refused('Peer grant is missing', publicKey: publicKey);
    }
    if (grant.networkId != networkId || grant.peerPublicKey != publicKey) {
      return PeerChange.refused(
        'Peer grant does not match this network',
        publicKey: publicKey,
      );
    }
    final ok = await grant.verifies(pinned, now: _now());
    if (!ok) {
      return PeerChange.refused('Peer grant is not valid', publicKey: publicKey);
    }
    return null;
  }

  PeerChange _apply() {
    final key = _innerPrivateKey;
    if (key == null) {
      return const PeerChange.refused('Inner private key is missing');
    }
    final config = innerMeshConfig(
      privateKey: key,
      peers: _peers,
      relayAddress: _runtime.relayAddress,
    );
    final generation = _runtime.apply(config);
    return PeerChange.applied(generation);
  }

  PeerChange _off({required String publicKey}) => PeerChange.refused(
    DynamicPeerError.meshOff,
    publicKey: publicKey,
  );
}

class AdmittedPeer {
  const AdmittedPeer({required this.publicKey, required this.grant});

  final String publicKey;
  final PeerGrant grant;
}

class PeerChange {
  const PeerChange.applied(this.generation)
    : message = null,
      publicKey = null;
  const PeerChange.refused(this.message, {this.publicKey}) : generation = null;

  final int? generation;
  final String? message;
  final String? publicKey;

  bool get applied => generation != null;
}

class DynamicPeerError implements Exception {
  const DynamicPeerError(this.message, {required this.publicKey});

  static const String meshOff = 'Mesh peers are off';

  final String message;
  final String publicKey;

  @override
  String toString() => message;
}

/// Customer-signed grant. The canonical text matches the node verifier.
class PeerGrant {
  const PeerGrant({
    required this.networkId,
    required this.memberId,
    required this.peerPublicKey,
    required this.scope,
    required this.expiryUnix,
    required this.signature,
  });

  final String networkId;
  final String memberId;

  /// Standard base64 of the 32-byte inner public key.
  final String peerPublicKey;
  final String scope;
  final int expiryUnix;
  final Uint8List signature;

  String get canonical =>
      'v1\n$networkId\n$memberId\n$peerPublicKey\n$scope\n$expiryUnix\n';

  Future<bool> verifies(Uint8List admissionPublicKey, {required DateTime now}) async {
    if (admissionPublicKey.length != 32 || signature.isEmpty) return false;
    if (networkId.trim().isEmpty || memberId.trim().isEmpty) return false;
    if (scope.trim().isEmpty || scope == '*' || scope.contains('0.0.0.0/0')) {
      return false;
    }
    if (expiryUnix <= now.millisecondsSinceEpoch ~/ 1000) return false;
    try {
      base64Decode(peerPublicKey);
    } on FormatException {
      return false;
    }
    final algorithm = Ed25519();
    return algorithm.verify(
      utf8.encode(canonical),
      signature: Signature(signature, publicKey: SimplePublicKey(
        admissionPublicKey,
        type: KeyPairType.ed25519,
      )),
    );
  }
}

/// Inner sing-box config. [relayView] has no private key.
Map<String, dynamic> innerMeshConfig({
  required String privateKey,
  required List<AdmittedPeer> peers,
  required String relayAddress,
}) {
  return {
    'log': {'level': 'warn'},
    'inbounds': <Map<String, dynamic>>[],
    'endpoints': [
      {
        'type': 'wireguard',
        'tag': 'erebrus-inner',
        'private_key': privateKey,
        'mtu': 1280,
        'peers': [
          for (var i = 0; i < peers.length; i++)
            {
              'public_key': peers[i].publicKey,
              'allowed_ips': ['10.200.0.${i + 1}/32'],
              'address': '127.0.0.1',
              'port': 41000 + i,
              'persistent_keepalive_interval': 25,
            },
        ],
      },
    ],
    'route': {
      'final': 'erebrus-inner',
      'auto_detect_interface': false,
    },
    'relay': relayAddress,
  };
}

Map<String, dynamic> relayView(Map<String, dynamic> config) {
  final copy = jsonDecode(jsonEncode(config)) as Map<String, dynamic>;
  final endpoints = copy['endpoints'];
  if (endpoints is List) {
    for (final endpoint in endpoints) {
      if (endpoint is Map) endpoint.remove('private_key');
    }
  }
  return copy;
}

abstract interface class InnerMeshRuntime {
  int get generation;
  int get systemTunnelRestarts;
  String get relayAddress;
  int apply(Map<String, dynamic> config);
}

class RecordingInnerMeshRuntime implements InnerMeshRuntime {
  RecordingInnerMeshRuntime({this.relayAddress = '100.96.0.1:47000'});

  @override
  final String relayAddress;
  @override
  int generation = 0;
  @override
  int systemTunnelRestarts = 0;
  Map<String, dynamic>? lastConfig;

  @override
  int apply(Map<String, dynamic> config) {
    lastConfig = config;
    return ++generation;
  }
}

/// Direct path, then the S4A relay. There is no cleartext path.
enum MeshPath { direct, relay, blocked }

MeshPath selectMeshPath({
  required bool meshEnabled,
  required bool admissionValid,
  required bool directCandidateAvailable,
  required bool directAttemptFailed,
}) {
  if (!meshEnabled || !admissionValid) return MeshPath.blocked;
  if (directCandidateAvailable && !directAttemptFailed) return MeshPath.direct;
  return MeshPath.relay;
}

/// Version 1, 32-byte destination public key, then the opaque payload.
class MeshDatagram {
  static const int version = 1;

  static Uint8List encode({
    required Uint8List destinationPublicKey,
    required Uint8List payload,
  }) {
    if (destinationPublicKey.length != 32) {
      throw const FormatException('destination public key must be 32 bytes');
    }
    if (payload.isEmpty) {
      throw const FormatException('payload is empty');
    }
    final out = Uint8List(1 + 32 + payload.length);
    out[0] = version;
    out.setRange(1, 33, destinationPublicKey);
    out.setRange(33, out.length, payload);
    return out;
  }

  static ({Uint8List destination, Uint8List payload}) decode(Uint8List packet) {
    if (packet.length < 34 || packet[0] != version) {
      throw const FormatException('mesh datagram is not version 1');
    }
    final payload = Uint8List.sublistView(packet, 33);
    if (payload.isEmpty) {
      throw const FormatException('payload is empty');
    }
    return (
      destination: Uint8List.sublistView(packet, 1, 33),
      payload: Uint8List.fromList(payload),
    );
  }
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
