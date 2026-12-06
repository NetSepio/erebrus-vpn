// Package erebruspq is the one native library for Erebrus Quantum on the
// client. Every function is a thin wrapper over filippo.io/age v1.3.2 hybrid
// (ML-KEM-768 + X25519) recipients, so no app carries cryptography of its
// own.
//
//   - SealPSK (VPN, contract C2) seals a fresh WireGuard preshared key to a
//     node's signed recipient (contract C1).
//   - GenerateIdentity, EncryptFile, DecryptFile and Fingerprint (Drop) seal
//     files to paired devices.
//
// The API is restricted to types gomobile can bind (string, []byte, bool,
// int64, exported structs and error), so the same package is bound into the
// VPN app's libbox and into Drop's own library.
//
// Secrets never appear in errors: every error below is a fixed string.
package erebruspq
