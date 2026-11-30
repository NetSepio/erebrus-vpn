import 'package:erebrus_vpn/auth/gateway_auth_client.dart';
import 'package:flutter_test/flutter_test.dart';

// /api/v2/auth/email/verify answers in one of two shapes. It used to be read as
// a profile either way, which left the app holding a bearer for an account the
// gateway had just removed.
void main() {
  test('a profile means the address was attached to this account', () {
    final result = GatewayAuthClient.emailLinkResult({
      'id': 'this-account',
      'wallet_address': '0xabc',
      'chain': 'evm',
      'email': 'someone@example.com',
      'email_verified': true,
    });

    expect(result.joinedExistingAccount, isFalse);
    expect(result.session, isNull);
    expect(result.profile!.id, 'this-account');
    expect(result.profile!.email, 'someone@example.com');
    expect(result.profile!.emailVerified, isTrue);
  });

  test('a session means this account was absorbed into the one holding it', () {
    final result = GatewayAuthClient.emailLinkResult({
      'token': 'survivor-access',
      'refresh_token': 'survivor-refresh',
      'user_id': 'survivor',
      'role': 'user',
      'expires_in': 3600,
    });

    expect(result.joinedExistingAccount, isTrue);
    expect(result.profile, isNull);
    expect(result.session!.token, 'survivor-access');
    expect(result.session!.userId, 'survivor');
    expect(result.session!.refreshToken, 'survivor-refresh');
  });

  test('a session naming only access_token still replaces the bearer', () {
    final result = GatewayAuthClient.emailLinkResult({
      'access_token': 'survivor-access',
      'user_id': 'survivor',
    });

    expect(result.joinedExistingAccount, isTrue);
    expect(result.session!.token, 'survivor-access');
  });
}
