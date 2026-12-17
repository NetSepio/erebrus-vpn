import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'pq_models.dart';

/// Output of one helper run.
typedef SealHelperResult = ({int exitCode, String stdout});

/// Runs [executable] with [input] on stdin.
typedef SealHelperRunner =
    Future<SealHelperResult> Function(String executable, String input);

/// Seals PSKs on Windows and Linux through the bundled `erebrus-seal` helper
/// (`native/erebruspq/cmd/erebrus-seal`). Those apps run the sing-box CLI and
/// link no Go library, so the helper is their erebruspq bridge, as libbox.aar
/// is on Android and Erebruspq.xcframework on iOS and macOS.
///
/// Only public values go to the helper. The PSK comes back once over its
/// stdout pipe and is never logged.
class DesktopPskSealer {
  const DesktopPskSealer({this.findHelper, this.runHelper});

  /// Locates the helper; defaults to [locateHelper].
  final Future<String?> Function()? findHelper;

  /// Runs the helper; defaults to [_run].
  final SealHelperRunner? runHelper;

  static String get helperName =>
      Platform.isWindows ? 'erebrus-seal.exe' : 'erebrus-seal';

  static const _timeout = Duration(seconds: 20);

  Future<SealedPsk> seal({
    required String nodeId,
    required String nodeWgPublicKey,
    required String clientWgPublicKey,
    required String pskRecipient,
    required String pskRecipientSig,
  }) async {
    final helper = await (findHelper ?? locateHelper)();
    if (helper == null) {
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'This build has no post-quantum bridge',
      );
    }
    final input = jsonEncode({
      'nodeId': nodeId,
      'nodeWgPublicKey': nodeWgPublicKey,
      'clientWgPublicKey': clientWgPublicKey,
      'pskRecipient': pskRecipient,
      'pskRecipientSig': pskRecipientSig,
    });

    SealHelperResult result;
    try {
      result = await (runHelper ?? _run)(helper, input);
    } catch (e) {
      throw PqBlockedException(
        PqReason.pqUnavailable,
        'Post-quantum key could not be sealed for this node (SEAL_FAILED: ${e.runtimeType})',
      );
    }

    Map<String, dynamic>? out;
    try {
      final decoded = jsonDecode(result.stdout.trim());
      if (decoded is Map<String, dynamic>) out = decoded;
    } on FormatException {
      out = null;
    }
    final error = out?['error'] as String? ?? '';
    final psk = out?['psk'] as String? ?? '';
    final sealed = out?['sealed'] as String? ?? '';
    if (result.exitCode != 0 || error.isNotEmpty) {
      // The helper's message is a fixed string from erebruspq; no key material.
      throw PqBlockedException(
        PqReason.pqUnavailable,
        'Post-quantum key could not be sealed for this node (SEAL_FAILED: ${error.isEmpty ? 'exit ${result.exitCode}' : error})',
      );
    }
    if (psk.isEmpty || sealed.isEmpty) {
      throw const PqBlockedException(
        PqReason.pqUnavailable,
        'Post-quantum bridge returned no key',
      );
    }
    return SealedPsk(psk: psk, sealed: sealed);
  }

  /// The helper beside the app's executable, where the Windows and Linux
  /// bundles install it next to sing-box; in a development run, the copy
  /// `scripts/build-erebrus-seal.sh` leaves under `bin/erebrus-seal/`.
  static Future<String?> locateHelper() async {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final platform = Platform.isWindows ? 'windows-amd64' : 'linux-amd64';
    final candidates = [
      p.join(exeDir, helperName),
      if (kDebugMode)
        p.join(Directory.current.path, 'bin', 'erebrus-seal', platform, helperName),
    ];
    for (final path in candidates) {
      if (await File(path).exists()) return path;
    }
    debugPrint('[PQ] erebrus-seal not found next to the app');
    return null;
  }

  static Future<SealHelperResult> _run(String executable, String input) async {
    final process = await Process.start(executable, const []);
    final stdout = process.stdout.transform(utf8.decoder).join();
    // Drain stderr so a chatty helper can never block on a full pipe.
    unawaited(process.stderr.drain<void>());
    process.stdin.write(input);
    await process.stdin.close();
    final exitCode = await process.exitCode.timeout(
      _timeout,
      onTimeout: () {
        process.kill();
        throw TimeoutException('erebrus-seal did not finish', _timeout);
      },
    );
    return (exitCode: exitCode, stdout: await stdout);
  }
}
