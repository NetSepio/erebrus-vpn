// Erebrus Quantum: the shared contract as the VPN client sees it.
// See docs/PQ_PLAN.md (C1–C6). Labels and reason codes are the only strings
// shown in the UI, logs and exports.

/// VPN label (C4).
enum VpnPqLabel {
  /// The bundle is sealed, the PSK is installed, and the tunnel has carried
  /// traffic since install (a WireGuard handshake with that PSK completed).
  pqPsk('pq_psk'),

  /// Any other tunnel, or no tunnel.
  classical('classical'),

  /// Workspace policy requires a PQ tunnel and none could be set up.
  blocked('blocked');

  const VpnPqLabel(this.wire);

  /// The contract string.
  final String wire;
}

/// The VPN label (V3). `pq_psk` only while the tunnel is up and healthy on a
/// configuration that installed a sealed PSK and has carried traffic since
/// (traffic through WireGuard needs a handshake, and a handshake needs the
/// same PSK at both ends). Read from live tunnel state, never from a flag
/// that outlives the tunnel.
///
/// A proven tunnel is `pq_psk` even when a later attempt was refused
/// ([blockedReason]) and left it running. Under `required` ([required]), a
/// tunnel that is up but not proven does not meet the policy, so it is
/// `blocked`, never `classical`.
VpnPqLabel computeVpnPqLabel({
  required bool connected,
  required bool healthy,
  required bool sealedPskProven,
  required String? blockedReason,
  bool required = false,
}) {
  if (connected && healthy && sealedPskProven) return VpnPqLabel.pqPsk;
  if (blockedReason != null) return VpnPqLabel.blocked;
  if (required && connected) return VpnPqLabel.blocked;
  return VpnPqLabel.classical;
}

/// Reason codes (C5) the VPN client can produce.
abstract final class PqReason {
  static const pqUnavailable = 'PQ_UNAVAILABLE';
  static const sealedRequired = 'SEALED_REQUIRED';
  static const policyStale = 'POLICY_STALE';
}

/// `capabilities.pq` (C1) from a node record, with the node WireGuard key the
/// signature covers (`endpoints.wireguard.public_key`). The client checks the
/// signature again natively before sealing (erebruspq.SealPSK).
class NodePqCapability {
  const NodePqCapability({
    required this.version,
    required this.pskRecipient,
    required this.pskRecipientSig,
    required this.nodeWgPublicKey,
  });

  static const supportedVersion = 1;
  static const recipientPrefix = 'age1pq1';

  final int version;
  final String pskRecipient;
  final String pskRecipientSig;
  final String nodeWgPublicKey;

  /// Every field SealPSK needs is present and this client understands the
  /// version. It says nothing about the signature: SealPSK verifies that.
  bool get isComplete =>
      version == supportedVersion &&
      pskRecipient.startsWith(recipientPrefix) &&
      pskRecipientSig.isNotEmpty &&
      nodeWgPublicKey.isNotEmpty;

  /// Reads `capabilities.pq` and `endpoints.wireguard.public_key`. Returns
  /// null when the node advertises no recipient.
  static NodePqCapability? fromNodeJson(
    Map<String, dynamic>? capabilities,
    Map<String, dynamic>? endpoints,
  ) {
    final pq = (capabilities?['pq'] as Map?)?.cast<String, dynamic>();
    if (pq == null) return null;
    final recipient = (pq['psk_recipient'] ?? '').toString();
    if (recipient.isEmpty) return null;
    final wg = (endpoints?['wireguard'] as Map?)?.cast<String, dynamic>();
    return NodePqCapability(
      version: (pq['v'] as num?)?.toInt() ?? 0,
      pskRecipient: recipient,
      pskRecipientSig: (pq['psk_recipient_sig'] ?? '').toString(),
      // Verbatim: the node signed this exact string.
      nodeWgPublicKey: (wg?['public_key'] ?? '').toString(),
    );
  }
}

/// Workspace quantum policy (C3), as the gateway returns it in the profile
/// (`quantum_policy`: the strictest across the caller's workspaces).
class QuantumPolicy {
  const QuantumPolicy({
    required this.policyVersion,
    required this.quantumMode,
    required this.requireSealedDrop,
    required this.allowLocalPlaintext,
  });

  /// What applies when the gateway has never sent a policy.
  static const defaults = QuantumPolicy(
    policyVersion: 0,
    quantumMode: 'preferred',
    requireSealedDrop: false,
    allowLocalPlaintext: true,
  );

  final int policyVersion;

  /// `preferred` or `required`.
  final String quantumMode;
  final bool requireSealedDrop;
  final bool allowLocalPlaintext;

  bool get isRequired => quantumMode != 'preferred';

  /// Parses the contract object. An unknown mode is read as `required`, and
  /// a missing flag as its stricter value: a client that cannot understand a
  /// policy must not enforce a weaker one.
  factory QuantumPolicy.fromJson(Map<String, dynamic> j) {
    final mode = (j['quantum_mode'] ?? '').toString();
    return QuantumPolicy(
      policyVersion: (j['policy_version'] as num?)?.toInt() ?? 0,
      quantumMode: mode == 'preferred' ? 'preferred' : 'required',
      requireSealedDrop: j['require_sealed_drop'] != false,
      allowLocalPlaintext: j['allow_local_plaintext'] == true,
    );
  }

  /// The policy in a profile response, or null when the gateway predates it.
  static QuantumPolicy? fromProfileJson(Map<String, dynamic> profile) {
    final p = profile['quantum_policy'];
    if (p is! Map) return null;
    return QuantumPolicy.fromJson(p.cast<String, dynamic>());
  }

  Map<String, dynamic> toJson() => {
    'policy_version': policyVersion,
    'quantum_mode': quantumMode,
    'require_sealed_drop': requireSealedDrop,
    'allow_local_plaintext': allowLocalPlaintext,
  };

  @override
  bool operator ==(Object other) =>
      other is QuantumPolicy &&
      other.policyVersion == policyVersion &&
      other.quantumMode == quantumMode &&
      other.requireSealedDrop == requireSealedDrop &&
      other.allowLocalPlaintext == allowLocalPlaintext;

  @override
  int get hashCode => Object.hash(
    policyVersion,
    quantumMode,
    requireSealedDrop,
    allowLocalPlaintext,
  );
}

/// The two values SealPSK returns. [psk] goes only into the tunnel config and
/// OS-protected storage; [sealed] is the `wg_psk_sealed` request field.
class SealedPsk {
  const SealedPsk({required this.psk, required this.sealed});

  final String psk;
  final String sealed;

  @override
  String toString() => 'SealedPsk(<redacted>)';
}

/// Connecting is refused by policy or because a PQ path cannot be built.
/// The message is safe to show and log.
class PqBlockedException implements Exception {
  const PqBlockedException(this.reason, this.message);

  /// A C5 reason code.
  final String reason;
  final String message;

  @override
  String toString() => '$reason: $message';
}
