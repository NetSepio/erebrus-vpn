import 'dart:convert';

import '../auth/auth_repository.dart';
import '../auth/session_exception.dart';
import 'gateway_client.dart';
import 'gateway_http.dart';
import 'private_network_models.dart';

/// Gateway reads for private networks. Not used by Internet VPN connect.
abstract interface class PrivateNetworkApi {
  Future<List<PrivateNetwork>> listNetworks(String orgId);
  Future<PrivateNetwork> getNetwork(String orgId, String networkId);
}

/// Paths for the private-network gateway that is added beside this client.
abstract final class PrivateNetworkPaths {
  static String list(String orgId) =>
      '/api/v2/orgs/${Uri.encodeComponent(orgId)}/networks';

  static String detail(String orgId, String networkId) =>
      '${list(orgId)}/${Uri.encodeComponent(networkId)}';
}

/// Same session auth as [GatewayClient]. Callers must skip it while the
/// private-network flag is off.
class PrivateNetworkClient implements PrivateNetworkApi {
  PrivateNetworkClient({String? baseUrl, AuthRepository? sessions})
    : _base = GatewayHttp.normalizeBase(baseUrl ?? resolveGatewayUrl()),
      sessions = sessions ?? AuthRepository(gatewayUrl: baseUrl);

  final Uri _base;
  AuthRepository sessions;

  @override
  Future<List<PrivateNetwork>> listNetworks(String orgId) async {
    final decoded = await _getJson(PrivateNetworkPaths.list(orgId));
    return PrivateNetwork.parseList(decoded, orgId: orgId);
  }

  @override
  Future<PrivateNetwork> getNetwork(String orgId, String networkId) async {
    final decoded = await _getJson(
      PrivateNetworkPaths.detail(orgId, networkId),
    );
    try {
      return PrivateNetwork.parseOne(decoded, orgId: orgId);
    } on FormatException {
      throw GatewayException('Unexpected private network response');
    }
  }

  Future<dynamic> _getJson(String path) async {
    final uri = GatewayHttp.apiUri(_base, path: path);
    try {
      final response = await sessions.request('GET', uri);
      if (!response.ok) {
        throw GatewayException(
          response.error.message,
          statusCode: response.status,
          code: response.code,
          details: GatewayHttp.errorDetails(response.body),
          retryAt: response.retryAt,
        );
      }
      if (response.body.isEmpty) return <String, dynamic>{};
      return jsonDecode(response.body);
    } on AuthException catch (e) {
      throw GatewayException(
        e.message,
        statusCode: e.statusCode,
        code: e.code,
        retryAt: e.retryAt,
      );
    } on GatewayException {
      rethrow;
    } on FormatException {
      throw GatewayException('Gateway returned invalid JSON');
    }
  }
}
