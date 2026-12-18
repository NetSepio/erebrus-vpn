import 'dart:io';

import 'package:erebrus_vpn/vpn/headless_workload.dart';

/// Headless Linux entry. Writes one loopback proxy config and exits.
/// Does not start sing-box.
void main(List<String> args) {
  final result = runHeadlessWorkloadEntry(
    args: args,
    environment: Platform.environment,
  );
  stdout.write(result.stdoutText);
  stderr.write(result.stderrText);
  exitCode = result.exitCode;
}
