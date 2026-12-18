import 'package:erebrus_vpn/vpn/wireguard_peer_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('add, remove, and update refuse live peer changes', () {
    const manager = WireGuardPeerManager();
    const key = 'peer-public-key';
    final errors = [
      manager.add(publicKey: key),
      manager.remove(publicKey: key),
      manager.update(publicKey: key),
    ];

    expect(errors, hasLength(3));
    for (final error in errors) {
      expect(error, isA<DynamicPeerError>());
      expect(error.message, DynamicPeerError.onSingBox1115);
      expect(
        error.message,
        'Dynamic peers are unsupported on sing-box 1.11.15',
      );
      expect(error.publicKey, key);
      expect(error.toString(), contains('sing-box 1.11.15'));
      expect(error.toString().toLowerCase(), isNot(contains('mesh')));
    }

    expect(manager.add(publicKey: key).message, errors.first.message);
    expect(manager.remove(publicKey: key).message, errors.first.message);
    expect(manager.update(publicKey: key).message, errors.first.message);
  });
}
