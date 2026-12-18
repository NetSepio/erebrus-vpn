import 'package:erebrus_vpn/vpn/carrier_preference.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const permitted = [
    Transport.wireguard,
    Transport.vlessReality,
    Transport.hysteria2,
  ];
  final now = DateTime.utc(2026, 12, 18, 12);

  CarrierMemory memory(Transport transport) => CarrierMemory(
    nodeId: 'node-a',
    configFingerprint: 'ep|key|auto',
    transport: transport,
    at: now.subtract(const Duration(minutes: 5)),
  );

  test('the flag default leaves the legacy order unchanged', () {
    expect(adaptiveAutoEnabled(), isFalse);
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: false,
        lastGood: memory(Transport.hysteria2),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|auto',
      ),
      permitted,
    );
  });

  test('auto moves a fresh last-good carrier to the front', () {
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: true,
        lastGood: memory(Transport.hysteria2),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|auto',
      ),
      [
        Transport.hysteria2,
        Transport.wireguard,
        Transport.vlessReality,
      ],
    );
  });

  test('a different node, config, or expiry drops the memory', () {
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: true,
        lastGood: memory(Transport.hysteria2),
        now: now,
        nodeId: 'node-b',
        configFingerprint: 'ep|key|auto',
      ),
      permitted,
    );
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: true,
        lastGood: memory(Transport.hysteria2),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'other',
      ),
      permitted,
    );
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: true,
        lastGood: CarrierMemory(
          nodeId: 'node-a',
          configFingerprint: 'ep|key|auto',
          transport: Transport.hysteria2,
          at: now.subtract(kCarrierMemoryTtl + const Duration(seconds: 1)),
        ),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|auto',
      ),
      permitted,
    );
  });

  test('wireguard mode is not reordered and stealth never gains it', () {
    expect(
      orderCarriers(
        mode: ConnectMode.wireguard,
        permitted: const [Transport.wireguard],
        enabled: true,
        lastGood: memory(Transport.hysteria2),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|wireguard',
      ),
      const [Transport.wireguard],
    );
    expect(
      orderCarriers(
        mode: ConnectMode.stealth,
        permitted: const [Transport.vlessReality, Transport.hysteria2],
        enabled: true,
        lastGood: memory(Transport.wireguard),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|auto',
      ),
      const [Transport.vlessReality, Transport.hysteria2],
    );
  });

  test('udp unavailable keeps only the tcp carrier', () {
    expect(
      orderCarriers(
        mode: ConnectMode.auto,
        permitted: permitted,
        enabled: true,
        lastGood: memory(Transport.wireguard),
        now: now,
        nodeId: 'node-a',
        configFingerprint: 'ep|key|auto',
        udpAvailable: false,
      ),
      const [Transport.vlessReality],
    );
  });
}
