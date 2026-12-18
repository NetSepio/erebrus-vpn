import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'private_network_share.dart';
import 'vpn_models.dart';

/// One userspace sing-box config for one workload identity in this process.
///
/// Proxy mode only: [SingboxConfigBuilder.build] with `useSystemTunnel: false`,
/// the same shape as the desktop CLI. No TUN inbound, so the default path
/// does not claim host traffic and does not need root. [share] is off unless
/// the caller passes one [TunnelShare].
class HeadlessWorkload {
  HeadlessWorkload._();

  /// Set for the life of this process once a non-empty identity is accepted.
  static String? _identity;

  @visibleForTesting
  static void resetForTest() {
    _identity = null;
  }

  static Map<String, dynamic> build({
    required String identity,
    required CredentialBundle bundle,
    required Transport transport,
    required String clientPrivateKey,
    TunnelShare? share,
    Map<String, String>? resolvedHosts,
    bool verboseLogs = false,
  }) {
    final id = identity.trim();
    if (id.isEmpty) {
      throw const HeadlessWorkloadException('workload identity is empty');
    }
    if (_identity != null && _identity != id) {
      throw const HeadlessWorkloadException(
        'this process already holds one workload identity',
      );
    }
    _identity = id;
    final config = SingboxConfigBuilder.build(
      bundle: bundle,
      transport: transport,
      clientPrivateKey: clientPrivateKey,
      // Desktop CLI path: mixed inbound, no host TUN.
      useSystemTunnel: false,
      resolvedHosts: resolvedHosts ?? const {},
      allowLan: false,
      share: share,
      verboseLogs: verboseLogs,
    );
    _assertLoopbackProxy(config);
    return config;
  }
}

class HeadlessWorkloadException implements Exception {
  const HeadlessWorkloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Reads secret material from [filePath] when that argument was passed,
/// otherwise from [environmentVariable]. The value is never put in the
/// thrown message.
String readHeadlessSecret({
  required Map<String, String> environment,
  required String environmentVariable,
  String? filePath,
  required String label,
}) {
  if (filePath != null) {
    final path = filePath.trim();
    if (path.isEmpty) {
      throw HeadlessWorkloadException('$label file could not be read');
    }
    return _readSecretFile(path, label);
  }
  final value = environment[environmentVariable];
  if (value == null || value.trim().isEmpty) {
    throw HeadlessWorkloadException(
      '$label is missing ($environmentVariable or a file path)',
    );
  }
  return value.trim();
}

String _readSecretFile(String path, String label) {
  try {
    final value = File(path).readAsStringSync().trim();
    if (value.isEmpty) {
      throw HeadlessWorkloadException('$label file is empty');
    }
    return value;
  } on HeadlessWorkloadException {
    rethrow;
  } on Object {
    throw HeadlessWorkloadException('$label file could not be read');
  }
}

class HeadlessEntryResult {
  const HeadlessEntryResult({
    required this.exitCode,
    required this.stdoutText,
    required this.stderrText,
  });

  final int exitCode;
  final String stdoutText;
  final String stderrText;
}

const headlessUsage = '''
erebrus-headless — one userspace sing-box config for one Linux workload

Writes a proxy-mode config (mixed inbound on 127.0.0.1, no TUN).
Does not start a VPN and does not need root.
One process holds one identity. Share is off unless one peer and one port are set.
A process that still has the host network can bypass this proxy.

usage: erebrus_headless --identity NAME --bundle FILE --out FILE
         [--transport wireguard|vless|hysteria2]
         [--private-key-file FILE]
         [--psk-file FILE]
         [--share-peer CIDR --share-port PORT]

The client private key is read from EREBRUS_CLIENT_PRIVATE_KEY or
--private-key-file. An optional local PSK is read from EREBRUS_LOCAL_PSK
or --psk-file. Those values are not command-line arguments and are not printed.
''';

/// Builds one config and writes it to `--out`. Stdout is a listen line only.
HeadlessEntryResult runHeadlessWorkloadEntry({
  required List<String> args,
  required Map<String, String> environment,
}) {
  try {
    if (args.contains('--help') || args.contains('-h')) {
      return const HeadlessEntryResult(
        exitCode: 0,
        stdoutText: headlessUsage,
        stderrText: '',
      );
    }
    final parsed = _parseArgs(args);
    final privateKey = readHeadlessSecret(
      environment: environment,
      environmentVariable: _privateKeyEnv,
      filePath: parsed.privateKeyFile,
      label: 'client private key',
    );
    final psk = _readOptionalPsk(environment, parsed.pskFile);
    final bundle = _readBundle(parsed.bundlePath, localPsk: psk);
    final config = HeadlessWorkload.build(
      identity: parsed.identity,
      bundle: bundle,
      transport: parsed.transport,
      clientPrivateKey: privateKey,
      share: _share(parsed.sharePeer, parsed.sharePort),
    );
    _writeConfigFile(parsed.outPath, config);
    final mixed = _mixedInbound(config);
    return HeadlessEntryResult(
      exitCode: 0,
      stdoutText: 'listen=${mixed['listen']}:${mixed['listen_port']}\n',
      stderrText: '',
    );
  } on HeadlessWorkloadException catch (e) {
    return HeadlessEntryResult(
      exitCode: 1,
      stdoutText: '',
      stderrText: '${e.message}\n',
    );
  } on PrivateNetworkShareException catch (e) {
    return HeadlessEntryResult(
      exitCode: 1,
      stdoutText: '',
      stderrText: '${e.message}\n',
    );
  } on StateError catch (e) {
    return HeadlessEntryResult(
      exitCode: 1,
      stdoutText: '',
      stderrText: '${e.message}\n',
    );
  } on Object {
    return const HeadlessEntryResult(
      exitCode: 1,
      stdoutText: '',
      stderrText: 'workload config failed\n',
    );
  }
}

const _privateKeyEnv = 'EREBRUS_CLIENT_PRIVATE_KEY';
const _pskEnv = 'EREBRUS_LOCAL_PSK';

String? _readOptionalPsk(Map<String, String> environment, String? filePath) {
  final fromEnv = environment[_pskEnv];
  final envSet = fromEnv != null && fromEnv.trim().isNotEmpty;
  if (filePath == null && !envSet) return null;
  return readHeadlessSecret(
    environment: environment,
    environmentVariable: _pskEnv,
    filePath: filePath,
    label: 'local PSK',
  );
}

CredentialBundle _readBundle(String path, {String? localPsk}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(File(path).readAsStringSync());
  } on Object {
    throw const HeadlessWorkloadException('bundle file could not be read');
  }
  if (decoded is! Map) {
    throw const HeadlessWorkloadException('bundle file is not a JSON object');
  }
  final bundle = CredentialBundle.fromJson(Map<String, dynamic>.from(decoded));
  if (localPsk == null || localPsk.isEmpty) return bundle;
  return bundle.withLocalPsk(localPsk);
}

TunnelShare? _share(String? peer, String? port) {
  if (peer == null && port == null) return null;
  if (peer == null || port == null) {
    throw const HeadlessWorkloadException(
      'share is one peer CIDR and one port',
    );
  }
  return buildExplicitTunnelShare(
    enabled: true,
    peerCidr: peer,
    portText: port,
  );
}

void _writeConfigFile(String path, Map<String, dynamic> config) {
  final file = File(path);
  try {
    file.writeAsStringSync('${jsonEncode(config)}\n', flush: true);
  } on Object {
    throw const HeadlessWorkloadException('config file could not be written');
  }
  if (Platform.isWindows) return;
  final result = Process.runSync('chmod', ['600', file.path]);
  if (result.exitCode != 0) {
    try {
      file.deleteSync();
    } on Object {
      // The config holds key material; a failed delete still must not be logged.
    }
    throw const HeadlessWorkloadException(
      'could not restrict the config file to the owner',
    );
  }
}

void _assertLoopbackProxy(Map<String, dynamic> config) {
  final inbounds = (config['inbounds'] as List?) ?? const [];
  if (inbounds.isEmpty) {
    throw const HeadlessWorkloadException('config has no inbound');
  }
  var mixed = false;
  for (final raw in inbounds) {
    final inbound = raw as Map;
    if (inbound['type'] == 'tun' || inbound.containsKey('auto_route')) {
      throw const HeadlessWorkloadException(
        'headless config must not claim a TUN',
      );
    }
    final listen = inbound['listen'];
    if (listen != SingboxConfigBuilder.localProxyHost) {
      throw const HeadlessWorkloadException(
        'headless config must listen on 127.0.0.1',
      );
    }
    if (inbound['type'] == 'mixed') mixed = true;
  }
  if (!mixed) {
    throw const HeadlessWorkloadException(
      'headless config has no mixed inbound',
    );
  }
  final clash = (config['experimental'] as Map?)?['clash_api'];
  if (clash is Map) {
    final controller = clash['external_controller']?.toString() ?? '';
    if (!controller.startsWith('${SingboxConfigBuilder.localProxyHost}:')) {
      throw const HeadlessWorkloadException(
        'headless config must not open a non-loopback API',
      );
    }
  }
}

Map<dynamic, dynamic> _mixedInbound(Map<String, dynamic> config) {
  final inbounds = (config['inbounds'] as List).cast<Map>();
  return inbounds.firstWhere((inbound) => inbound['type'] == 'mixed');
}

class _ParsedArgs {
  const _ParsedArgs({
    required this.identity,
    required this.bundlePath,
    required this.outPath,
    required this.transport,
    this.privateKeyFile,
    this.pskFile,
    this.sharePeer,
    this.sharePort,
  });

  final String identity;
  final String bundlePath;
  final String outPath;
  final Transport transport;
  final String? privateKeyFile;
  final String? pskFile;
  final String? sharePeer;
  final String? sharePort;
}

const _flags = <String>{
  '--identity',
  '--bundle',
  '--out',
  '--transport',
  '--private-key-file',
  '--psk-file',
  '--share-peer',
  '--share-port',
};

_ParsedArgs _parseArgs(List<String> args) {
  final values = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (!arg.startsWith('--') || arg == '--') {
      throw const HeadlessWorkloadException('unexpected argument');
    }
    final eq = arg.indexOf('=');
    final String name;
    String? value;
    if (eq > 2) {
      name = arg.substring(0, eq);
      value = arg.substring(eq + 1);
    } else {
      name = arg;
    }
    if (!_flags.contains(name)) {
      throw const HeadlessWorkloadException('unknown argument');
    }
    if (values.containsKey(name)) {
      throw const HeadlessWorkloadException('repeated argument');
    }
    if (value == null) {
      if (i + 1 >= args.length || args[i + 1].startsWith('--')) {
        throw const HeadlessWorkloadException('missing argument value');
      }
      i++;
      value = args[i];
    }
    values[name] = value;
  }
  final identity = values['--identity'];
  final bundle = values['--bundle'];
  final out = values['--out'];
  if (identity == null || bundle == null || out == null) {
    throw const HeadlessWorkloadException(
      'identity, bundle, and out are required',
    );
  }
  return _ParsedArgs(
    identity: identity,
    bundlePath: bundle,
    outPath: out,
    transport: _transport(values['--transport']),
    privateKeyFile: values['--private-key-file'],
    pskFile: values['--psk-file'],
    sharePeer: values['--share-peer'],
    sharePort: values['--share-port'],
  );
}

Transport _transport(String? raw) {
  switch (raw) {
    case null:
    case 'wireguard':
      return Transport.wireguard;
    case 'vless':
      return Transport.vlessReality;
    case 'hysteria2':
      return Transport.hysteria2;
    default:
      throw const HeadlessWorkloadException(
        'transport must be wireguard, vless, or hysteria2',
      );
  }
}
