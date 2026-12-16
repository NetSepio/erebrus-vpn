import 'package:flutter/foundation.dart';

import '../gateway_client.dart';
import '../vpn_models.dart';
import 'pq_models.dart';
import 'psk_store.dart';

/// The gateway calls the sealed flow needs. [GatewayClient] implements it.
abstract interface class PqGateway {
  /// Today's provisioning: reuse this node + key's client, else create one.
  Future<CredentialBundle> provisionClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
  });

  Future<VpnClientRow?> findClient({
    required String nodeId,
    required String wgPublicKey,
  });

  Future<CredentialBundle> fetchClientConfig(String clientId);

  /// `POST /api/v2/vpn/clients` only, with no PSK.
  Future<CredentialBundle> createClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
  });

  /// `POST /api/v2/vpn/clients` only, with `wg_psk_sealed` and never
  /// `wg_preshared_key`.
  Future<CredentialBundle> createSealedClient({
    required String nodeId,
    required String wgPublicKey,
    required String name,
    required String wgPskSealed,
  });
}

typedef SealPskFn =
    Future<SealedPsk> Function({
      required String nodeId,
      required String nodeWgPublicKey,
      required String clientWgPublicKey,
      required String pskRecipient,
      required String pskRecipientSig,
    });

/// Registers a VPN peer with a sealed PSK when the node and platform allow it
/// (V2), and enforces `quantum_mode: required` (V3).
///
/// The bundle it returns carries the PSK in [CredentialBundle.localPsk] only
/// when the node confirmed `psk_mode: sealed`. Otherwise the local PSK is
/// discarded and the tunnel is classical. Under `required` every path that
/// would end classical throws [PqBlockedException] instead.
class SealedPskProvisioner {
  SealedPskProvisioner({
    required this.gateway,
    required this.seal,
    required this.pskStore,
    required this.sealingEnabled,
    required this.policy,
    this.refreshNode,
  });

  final PqGateway gateway;
  final SealPskFn seal;
  final PskStore pskStore;

  /// Fetches the node again from the gateway, or null when it is not listed.
  /// Used once when the node refused a sealed PSK, e.g. after it rotated its
  /// recipient. Without it that refusal is final for this connect.
  final Future<VpnNode?> Function(VpnNode node)? refreshNode;

  /// Whether this device can seal (`PqPlatformSupport.canSeal`).
  final bool Function() sealingEnabled;

  /// The policy in force (cached when stale).
  final QuantumPolicy Function() policy;

  Future<CredentialBundle> provision({
    required VpnNode node,
    required String wgPublicKey,
    required String name,
  }) async {
    final required = policy().isRequired;
    final pq = node.pq;
    final canSeal =
        sealingEnabled() && node.pqCapable && pq != null && pq.isComplete;

    if (!canSeal) {
      if (required) {
        throw PqBlockedException(
          PqReason.pqUnavailable,
          sealingEnabled()
              ? '${node.name} does not offer a post-quantum key, which your workspace requires'
              : 'This device cannot set up the post-quantum tunnel your workspace requires',
        );
      }
      return _classical(node, wgPublicKey, name);
    }

    try {
      return await _sealedOrResealed(node, pq, wgPublicKey, name);
    } on PqBlockedException {
      if (required) rethrow;
      debugPrint('[PQ] sealing unavailable for ${node.name}; classical');
      return _classical(node, wgPublicKey, name);
    } on GatewayException catch (e) {
      // SEALED_REQUIRED: the gateway's policy is stricter than the cached
      // one; a classical retry would be refused too.
      if (e.code == PqReason.sealedRequired ||
          (required && e.code == PqReason.pqUnavailable)) {
        throw PqBlockedException(e.code!, e.message);
      }
      // PQ_UNAVAILABLE under `preferred`: the gateway or node would not take
      // the sealed PSK, so connect without one.
      if (e.code != PqReason.pqUnavailable) rethrow;
      debugPrint('[PQ] gateway: ${e.code} for ${node.name}; classical');
      return _classical(node, wgPublicKey, name);
    }
  }

  /// The gateway answers 502 PQ_UNAVAILABLE when the node refused the sealed
  /// PSK, and asks the client to fetch the node again and reseal. That is
  /// tried once, and only when the node now advertises a different recipient
  /// or WireGuard key: with the same ones it would be refused again.
  Future<CredentialBundle> _sealedOrResealed(
    VpnNode node,
    NodePqCapability pq,
    String wgPublicKey,
    String name,
  ) async {
    try {
      return await _sealed(node, pq, wgPublicKey, name);
    } on GatewayException catch (e) {
      final refresh = refreshNode;
      if (refresh == null ||
          e.statusCode != 502 ||
          e.code != PqReason.pqUnavailable) {
        rethrow;
      }
      VpnNode? fresh;
      try {
        fresh = await refresh(node);
      } catch (_) {
        fresh = null;
      }
      final freshPq = fresh?.pq;
      if (fresh == null ||
          !fresh.pqCapable ||
          freshPq == null ||
          !freshPq.isComplete ||
          (freshPq.pskRecipient == pq.pskRecipient &&
              freshPq.nodeWgPublicKey == pq.nodeWgPublicKey)) {
        rethrow;
      }
      debugPrint('[PQ] ${node.name} refused the sealed key; resealing once');
      return _sealed(fresh, freshPq, wgPublicKey, name);
    }
  }

  Future<CredentialBundle> _sealed(
    VpnNode node,
    NodePqCapability pq,
    String wgPublicKey,
    String name,
  ) async {
    final existing = await gateway.findClient(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
    );
    if (existing != null) {
      final stored = await pskStore.read(
        nodeId: node.id,
        wgPublicKey: wgPublicKey,
      );
      if (stored != null) {
        final bundle = await _reusableConfig(existing.id);
        if (bundle != null && bundle.isSealed) {
          return bundle.withLocalPsk(stored);
        }
      }
    }

    // One fresh PSK per registration (V2). Sealing also verifies the node's
    // signature, so it runs before anything on the gateway changes.
    final sealed = await seal(
      nodeId: node.id,
      nodeWgPublicKey: pq.nodeWgPublicKey,
      clientWgPublicKey: wgPublicKey,
      pskRecipient: pq.pskRecipient,
      pskRecipientSig: pq.pskRecipientSig,
    );
    // A classical peer, or a sealed one whose PSK this device no longer has,
    // is replaced in place: the gateway reuses the row for this node and key
    // and the node updates the peer. Nothing is deleted first, so a failure
    // here leaves the old peer as it was. Any PSK held for it is dropped now,
    // because the node may install the new one even if this call fails.
    if (existing != null) {
      debugPrint('[PQ] replacing peer on ${node.name} with a sealed one');
    }
    await pskStore.delete(nodeId: node.id, wgPublicKey: wgPublicKey);
    final bundle = await gateway.createSealedClient(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
      name: name,
      wgPskSealed: sealed.sealed,
    );
    if (!bundle.isSealed) {
      // The gateway removes an unconfirmed sealed peer and answers 502, so
      // this is a defensive check: without psk_mode=sealed the PSK is not in
      // use on the node, and installing it would break the handshake.
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'The node did not confirm the post-quantum key',
      );
    }
    final kept = await pskStore.write(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
      psk: sealed.psk,
    );
    if (!kept) {
      // The tunnel still uses it now. Without a stored copy the next connect
      // cannot reuse this peer, so it seals and registers a new PSK.
      debugPrint('[PQ] PSK kept for this session only; next connect reseals');
    }
    return bundle.withLocalPsk(sealed.psk);
  }

  /// The config of a peer this device may reuse, or null when it must be
  /// sealed again: the row is gone (404), or the gateway refuses its config
  /// because the peer is not sealed (SEALED_REQUIRED under `required`).
  Future<CredentialBundle?> _reusableConfig(String clientId) async {
    try {
      return await gateway.fetchClientConfig(clientId);
    } on GatewayException catch (e) {
      if (e.statusCode == 404 || e.code == PqReason.sealedRequired) {
        return null;
      }
      rethrow;
    }
  }

  Future<CredentialBundle> _classical(
    VpnNode node,
    String wgPublicKey,
    String name,
  ) async {
    final bundle = await gateway.provisionClient(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
      name: name,
    );
    if (!bundle.isSealed) {
      await pskStore.delete(nodeId: node.id, wgPublicKey: wgPublicKey);
      return bundle;
    }
    // An earlier sealed registration on this peer was reused.
    final stored = await pskStore.read(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
    );
    if (stored != null) return bundle.withLocalPsk(stored);
    // Its PSK is gone from this device, so the node would reject every
    // handshake. Register the same peer again without a PSK: the node
    // replaces it in place with a classical one.
    final fresh = await gateway.createClient(
      nodeId: node.id,
      wgPublicKey: wgPublicKey,
      name: name,
    );
    if (fresh.isSealed) {
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'The node kept a post-quantum peer this device holds no key for',
      );
    }
    return fresh;
  }
}
