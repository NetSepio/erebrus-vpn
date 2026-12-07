import 'package:flutter/services.dart';

import '../../platform/platform_capabilities.dart';
import 'psk_sealer.dart';
import 'psk_store.dart';
import 'quantum_policy_store.dart';

/// The app's single instances of the Erebrus Quantum pieces. Tests replace
/// them with fakes.
abstract final class PqServices {
  static QuantumPolicyStore policy = QuantumPolicyStore(publishNative: (required) async {
    if (!PlatformCapabilities.isIOS && !PlatformCapabilities.isMacOS) return;
    const channel = MethodChannel('dev.erebrus/singbox');
    final saved = await channel.invokeMethod<bool>('setQuantumRequired', {'required': required});
    if (saved != true) throw StateError('Could not save the Network Extension policy');
  });
  static PskStore psks = PskStore();
  static PskSealer sealer = const PskSealer();
}
