/// Compile-time opt-in: `--dart-define=EREBRUS_PRIVATE_NETWORKS=true`.
///
/// Private networks stay off unless this flag or the settings toggle is on.
/// Internet VPN connect does not call the private-network client.
const String kPrivateNetworksFlagName = 'EREBRUS_PRIVATE_NETWORKS';

const bool kPrivateNetworksCompileFlag = bool.fromEnvironment(
  kPrivateNetworksFlagName,
  defaultValue: false,
);

/// True only when the compile flag or [setting] was explicitly enabled.
bool privateNetworksEnabled({bool setting = false}) =>
    kPrivateNetworksCompileFlag || setting;
