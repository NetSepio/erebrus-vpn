import '../vpn/pq/pq_models.dart';

/// Gateway account profile (`GET /api/v2/account/profile`).
class UserProfile {
  const UserProfile({
    required this.id,
    this.walletAddress,
    this.chain,
    this.role = 'user',
    this.email,
    this.emailVerified = false,
    this.name,
    this.createdAt,
    this.quantumPolicy,
  });

  final String id;
  final String? walletAddress;
  final String? chain;
  final String role;
  final String? email;
  final bool emailVerified;
  final String? name;
  final DateTime? createdAt;

  /// The caller's effective workspace quantum policy (C3), or null from a
  /// gateway that predates it.
  final QuantumPolicy? quantumPolicy;

  factory UserProfile.fromJson(Map<String, dynamic> j) => UserProfile(
        id: (j['id'] ?? '').toString(),
        walletAddress: j['wallet_address']?.toString(),
        chain: j['chain']?.toString(),
        role: (j['role'] ?? 'user').toString(),
        email: j['email']?.toString(),
        emailVerified: j['email_verified'] == true,
        name: j['name']?.toString(),
        createdAt: _parseDateTime(j['created_at']),
        quantumPolicy: QuantumPolicy.fromProfileJson(j),
      );

  static DateTime? _parseDateTime(dynamic v) {
    if (v == null) return null;
    try {
      return DateTime.parse(v.toString()).toUtc();
    } catch (_) {
      return null;
    }
  }
}