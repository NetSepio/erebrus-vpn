import 'dart:convert';
import 'dart:io';

import 'package:erebrus_vpn/vpn/headless_workload.dart';
import 'package:erebrus_vpn/vpn/vpn_models.dart';
import 'package:flutter_test/flutter_test.dart';

const _secret = 'workload-secret-not-for-stdout';

const _bundleJson = '''
{
  "wireguard": {
    "server_public_key": "6RfVDGZnJs4BJSzRk+iR8Ta1ftSMSnEC5fGwSbw7RkM=",
    "endpoint": "203.0.113.10:51820",
    "address": "10.0.0.7/32",
    "dns": "1.1.1.1"
  }
}
''';

void main() {
  setUp(HeadlessWorkload.resetForTest);

  test(
    'generated config listens on 127.0.0.1 and a second identity is rejected',
    () {
      final dir = Directory.systemTemp.createTempSync('erebrus-headless');
      try {
        final bundle = File('${dir.path}/bundle.json')
          ..writeAsStringSync(_bundleJson);
        final keyFile = File('${dir.path}/private.key')
          ..writeAsStringSync('$_secret\n');
        final out = '${dir.path}/config.json';
        final first = runHeadlessWorkloadEntry(
          args: [
            '--identity',
            'workload-a',
            '--bundle',
            bundle.path,
            '--private-key-file',
            keyFile.path,
            '--out',
            out,
          ],
          environment: const {},
        );
        expect(first.exitCode, 0);
        expect(
          first.stdoutText,
          'listen=127.0.0.1:${SingboxConfigBuilder.localProxyPort}\n',
        );
        expect(first.stderrText, isEmpty);
        expect(first.stdoutText.contains(_secret), isFalse);
        expect(first.stderrText.contains(_secret), isFalse);

        final config = jsonDecode(File(out).readAsStringSync()) as Map;
        final inbounds = (config['inbounds'] as List).cast<Map>();
        expect(inbounds, isNotEmpty);
        for (final inbound in inbounds) {
          expect(inbound['type'], isNot('tun'));
          expect(inbound['listen'], '127.0.0.1');
        }
        expect(
          inbounds.singleWhere(
            (inbound) => inbound['type'] == 'mixed',
          )['listen'],
          '127.0.0.1',
        );
        expect((config['endpoints'] as List).first['private_key'], _secret);
        expect(jsonEncode(config['route']), isNot(contains('source_ip_cidr')));

        final secondOut = '${dir.path}/second.json';
        final second = runHeadlessWorkloadEntry(
          args: [
            '--identity',
            'workload-b',
            '--bundle',
            bundle.path,
            '--private-key-file',
            keyFile.path,
            '--out',
            secondOut,
          ],
          environment: const {},
        );
        expect(second.exitCode, 1);
        expect(second.stdoutText, isEmpty);
        expect(
          second.stderrText,
          'this process already holds one workload identity\n',
        );
        expect(second.stderrText.contains(_secret), isFalse);
        expect(File(secondOut).existsSync(), isFalse);
      } finally {
        dir.deleteSync(recursive: true);
      }
    },
  );

  test('the private key can come from the environment and is not printed', () {
    final dir = Directory.systemTemp.createTempSync('erebrus-headless');
    try {
      final bundle = File('${dir.path}/bundle.json')
        ..writeAsStringSync(_bundleJson);
      final out = '${dir.path}/config.json';
      final missing = runHeadlessWorkloadEntry(
        args: [
          '--identity',
          'workload-a',
          '--bundle',
          bundle.path,
          '--private-key-file',
          '${dir.path}/missing.key',
          '--out',
          out,
        ],
        environment: const {_secretEnv: _secret},
      );
      expect(missing.exitCode, 1);
      expect(missing.stdoutText.contains(_secret), isFalse);
      expect(missing.stderrText.contains(_secret), isFalse);
      expect(File(out).existsSync(), isFalse);

      HeadlessWorkload.resetForTest();
      final fromEnv = runHeadlessWorkloadEntry(
        args: [
          '--identity',
          'workload-a',
          '--bundle',
          bundle.path,
          '--out',
          out,
        ],
        environment: const {_secretEnv: _secret},
      );
      expect(fromEnv.exitCode, 0);
      expect(fromEnv.stdoutText.contains(_secret), isFalse);
      expect(fromEnv.stderrText.contains(_secret), isFalse);
      final config = jsonDecode(File(out).readAsStringSync()) as Map;
      expect((config['inbounds'] as List).single['listen'], '127.0.0.1');
      expect((config['endpoints'] as List).first['private_key'], _secret);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('default share is off and one TunnelShare is passed through', () {
    final plain = HeadlessWorkload.build(
      identity: 'workload-a',
      bundle: CredentialBundle.fromJson(jsonDecode(_bundleJson)),
      transport: Transport.wireguard,
      clientPrivateKey: 'PRIV',
    );
    expect(jsonEncode(plain['route']), isNot(contains('source_ip_cidr')));
    expect(
      (plain['inbounds'] as List).singleWhere(
        (i) => i['type'] == 'mixed',
      )['listen'],
      '127.0.0.1',
    );

    const peer = '100.64.0.9/32';
    const port = 8080;
    final shared = HeadlessWorkload.build(
      identity: 'workload-a',
      bundle: CredentialBundle.fromJson(jsonDecode(_bundleJson)),
      transport: Transport.wireguard,
      clientPrivateKey: 'PRIV',
      share: const TunnelShare(peerCidr: peer, port: port),
    );
    final rules = ((shared['route'] as Map)['rules'] as List).cast<Map>();
    expect(rules.where((rule) => rule.containsKey('source_ip_cidr')), [
      {
        'inbound': [SingboxConfigBuilder.wgEndpointTag],
        'source_ip_cidr': [peer],
        'port': [port],
        'outbound': 'direct',
      },
    ]);
  });
}

const _secretEnv = 'EREBRUS_CLIENT_PRIVATE_KEY';
