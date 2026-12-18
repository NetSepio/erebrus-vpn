import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:erebrus_vpn/vpn/wireguard_peer_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const key = 'cGVlci1wdWJsaWMta2V5LWJhc2U2NA==';

  test('mesh off does not change peers or restart a tunnel', () async {
    final runtime = RecordingInnerMeshRuntime();
    final manager = WireGuardPeerManager(runtime: runtime);
    final change = await manager.add(publicKey: key);
    expect(change.applied, isFalse);
    expect(change.message, DynamicPeerError.meshOff);
    expect(change.publicKey, key);
    expect(manager.peers, isEmpty);
    expect(runtime.generation, 0);
    expect(runtime.systemTunnelRestarts, 0);
  });

  test('an admitted peer restarts only the inner runtime', () async {
    final now = DateTime.utc(2026, 12, 18);
    final runtime = RecordingInnerMeshRuntime();
    final manager = WireGuardPeerManager(
      enabled: true,
      runtime: runtime,
      now: () => now,
    );
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final pinned = Uint8List.fromList(publicKey.bytes);
    expect(
      manager.pinAdmissionKey(networkId: 'net-a', publicKey: pinned).applied,
      isTrue,
    );
    final swapped = Uint8List(32)..[0] = 9;
    expect(
      manager.pinAdmissionKey(networkId: 'net-a', publicKey: swapped).applied,
      isFalse,
    );
    final grant = PeerGrant(
      networkId: 'net-a',
      memberId: 'member-1',
      peerPublicKey: key,
      scope: 'udp/47000',
      expiryUnix: now.millisecondsSinceEpoch ~/ 1000 + 60,
      signature: Uint8List(0),
    );
    final signature = await algorithm.sign(
      utf8.encode(grant.canonical),
      keyPair: keyPair,
    );
    final signed = PeerGrant(
      networkId: grant.networkId,
      memberId: grant.memberId,
      peerPublicKey: grant.peerPublicKey,
      scope: grant.scope,
      expiryUnix: grant.expiryUnix,
      signature: Uint8List.fromList(signature.bytes),
    );
    final added = await manager.add(
      publicKey: key,
      grant: signed,
      innerPrivateKey: 'aW5uZXItcHJpdmF0ZQ==',
    );
    expect(added.applied, isTrue);
    expect(runtime.generation, 1);
    expect(runtime.systemTunnelRestarts, 0);
    expect(runtime.lastConfig!['endpoints'][0]['private_key'], isNotEmpty);
    final relay = relayView(runtime.lastConfig!);
    expect(relay['endpoints'][0].containsKey('private_key'), isFalse);
    final removed = await manager.remove(publicKey: key);
    expect(removed.applied, isTrue);
    expect(runtime.generation, 2);
    expect(runtime.systemTunnelRestarts, 0);
  });

  test('a bad grant and an expired grant are refused', () async {
    final now = DateTime.utc(2026, 12, 18);
    final manager = WireGuardPeerManager(
      enabled: true,
      now: () => now,
    );
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    manager.pinAdmissionKey(
      networkId: 'net-a',
      publicKey: Uint8List.fromList(publicKey.bytes),
    );
    final expired = PeerGrant(
      networkId: 'net-a',
      memberId: 'member-1',
      peerPublicKey: key,
      scope: 'udp/47000',
      expiryUnix: now.millisecondsSinceEpoch ~/ 1000,
      signature: Uint8List(64),
    );
    expect(
      (await manager.add(
        publicKey: key,
        grant: expired,
        innerPrivateKey: 'aW5uZXItcHJpdmF0ZQ==',
      )).applied,
      isFalse,
    );
    expect(manager.peers, isEmpty);
  });

  test('direct failure selects the relay and a bad admission selects neither', () {
    expect(
      selectMeshPath(
        meshEnabled: true,
        admissionValid: true,
        directCandidateAvailable: true,
        directAttemptFailed: false,
      ),
      MeshPath.direct,
    );
    expect(
      selectMeshPath(
        meshEnabled: true,
        admissionValid: true,
        directCandidateAvailable: true,
        directAttemptFailed: true,
      ),
      MeshPath.relay,
    );
    expect(
      selectMeshPath(
        meshEnabled: true,
        admissionValid: false,
        directCandidateAvailable: true,
        directAttemptFailed: true,
      ),
      MeshPath.blocked,
    );
  });

  test('the relay datagram keeps the payload opaque', () {
    final dest = Uint8List(32)..fillRange(0, 32, 0x11);
    final packet = MeshDatagram.encode(
      destinationPublicKey: dest,
      payload: Uint8List.fromList([1, 2, 3]),
    );
    expect(packet.first, 1);
    final decoded = MeshDatagram.decode(packet);
    expect(decoded.destination, dest);
    expect(decoded.payload, [1, 2, 3]);
    expect(() => MeshDatagram.decode(Uint8List.fromList([2])), throwsFormatException);
  });
}
