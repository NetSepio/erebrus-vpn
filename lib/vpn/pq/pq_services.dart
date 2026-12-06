import 'psk_sealer.dart';
import 'psk_store.dart';
import 'quantum_policy_store.dart';

/// The app's single instances of the Erebrus Quantum pieces. Tests replace
/// them with fakes.
abstract final class PqServices {
  static QuantumPolicyStore policy = QuantumPolicyStore();
  static PskStore psks = PskStore();
  static PskSealer sealer = const PskSealer();
}
