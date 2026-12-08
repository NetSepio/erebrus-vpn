import 'package:flutter/services.dart';

import 'pq_models.dart';

/// Calls erebruspq.SealPSK (V1) through the existing `dev.erebrus/singbox`
/// channel. All cryptography is native; Dart only carries strings.
class PskSealer {
  const PskSealer({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('dev.erebrus/singbox');

  final MethodChannel _channel;

  /// Verifies the node's signed recipient and seals a fresh PSK to it. Fails
  /// closed with [PqBlockedException] (PQ_UNAVAILABLE): never returns a key
  /// for a node whose signature does not verify.
  Future<SealedPsk> seal({
    required String nodeId,
    required String nodeWgPublicKey,
    required String clientWgPublicKey,
    required String pskRecipient,
    required String pskRecipientSig,
  }) async {
    Map<String, dynamic>? out;
    try {
      out = await _channel.invokeMapMethod<String, dynamic>('sealPsk', {
        'nodeId': nodeId,
        'nodeWgPublicKey': nodeWgPublicKey,
        'clientWgPublicKey': clientWgPublicKey,
        'pskRecipient': pskRecipient,
        'pskRecipientSig': pskRecipientSig,
      });
    } on PlatformException catch (e) {
      // The native message is a fixed string from erebruspq; no key material.
      throw PqBlockedException(
        PqReason.pqUnavailable,
        'Post-quantum key could not be sealed for this node (${e.code}: ${e.message})',
      );
    } on MissingPluginException {
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'This build has no post-quantum bridge',
      );
    }
    final psk = out?['psk'] as String? ?? '';
    final sealed = out?['sealed'] as String? ?? '';
    if (psk.isEmpty || sealed.isEmpty) {
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'Post-quantum bridge returned no key',
      );
    }
    return SealedPsk(psk: psk, sealed: sealed);
  }
}
