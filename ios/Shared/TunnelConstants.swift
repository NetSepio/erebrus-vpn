import Foundation
import Security

/// Shared identifiers for the app ↔ Network Extension tunnel.
enum TunnelConstants {
    static let appGroup = "group.com.erebrus.vpn"
    static let tunnelBundleId = "com.erebrus.vpn.ErebrusTunnel"
    static let providerDescription = "Erebrus VPN"
    static let configKey = "singbox_config"
    static let profileNameKey = "profile_name"

    /// App group UserDefaults keys written by the extension.
    enum StatsKeys {
        static let rxBytes = "tunnel_rx_bytes"
        static let txBytes = "tunnel_tx_bytes"
        static let uplinkBps = "tunnel_uplink_bps"
        static let downlinkBps = "tunnel_downlink_bps"
    }
}

/// The Runner and its extension use a device-only Keychain item for the sealed
/// sing-box profile. A saved VPN preference contains only its installation tag.
enum TunnelConfiguration {
    static let referenceKey = "sealed_config_id"
    static let queryKind = Data("activeTunnelKind".utf8)
    static let policyKey = "sealedWireGuardRequired"

    // Match only the pre-upgrade open probe belonging to the live sealed
    // installation. Never send the saved profile or its secrets to Flutter.
    static func usesLegacyProbe(_ config: String, tag: String) -> Bool {
        guard tag.hasPrefix("sealed-wg-"),
              let object = try? JSONSerialization.jsonObject(with: Data(config.utf8)),
              let dict = object as? [String: Any],
              let inbounds = dict["inbounds"] as? [[String: Any]] else { return false }
        return inbounds.contains {
            $0["tag"] as? String == tag && $0["type"] as? String == "mixed" &&
            $0["listen"] as? String == "127.0.0.1" &&
            $0["listen_port"] as? Int == 10808 && $0["users"] == nil
        }
    }

    static func kind(_ config: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(config.utf8))
        guard let dict = object as? [String: Any],
              let route = dict["route"] as? [String: Any] else { throw failure() }
        if route["final"] as? String == "block" { return "block" }
        guard let inbounds = dict["inbounds"] as? [[String: Any]] else { throw failure() }
        for inbound in inbounds {
            if let tag = inbound["tag"] as? String, tag.hasPrefix("sealed-wg-") { return tag }
        }
        return "mixed-in"
    }

    /// Nil when the flag was never written. An unreadable app group reads as required.
    static var sealedRequirement: Bool? {
        guard let defaults = UserDefaults(suiteName: TunnelConstants.appGroup) else {
            return true
        }
        guard defaults.object(forKey: policyKey) != nil else { return nil }
        return defaults.bool(forKey: policyKey)
    }

    /// `storeProfile` refuses a classical save when this is true. A missing
    /// flag is true here. On Demand uses ``startable`` instead.
    static var requiresSealed: Bool { sealedRequirement ?? true }

    /// True only after the app has stored `true`. A missing key must not be
    /// treated as an order to delete a classical profile the app has not
    /// judged yet.
    static var requiresSealedExplicitly: Bool {
        guard let defaults = UserDefaults(suiteName: TunnelConstants.appGroup),
              defaults.object(forKey: policyKey) != nil else { return false }
        return defaults.bool(forKey: policyKey)
    }

    /// Starts [providerConfig]. A missing [sealedRequired] allows only an
    /// inline profile. A keychain reference with a missing flag stays closed.
    /// A sealed profile must be the keychain item named by its tag.
    static func startable(
        _ providerConfig: [String: Any],
        sealedRequired: Bool?,
        load: (String) throws -> String
    ) throws -> (config: String, kind: String) {
        let reference = providerConfig[referenceKey] as? String
        let config: String
        if let reference {
            config = try load(reference)
        } else if let inline = providerConfig[TunnelConstants.configKey] as? String {
            config = inline
        } else {
            throw failure()
        }
        let kind = try TunnelConfiguration.kind(config)
        let sealed = kind.hasPrefix("sealed-wg-")
        let required = sealedRequired ?? (reference != nil)
        if required && kind != "block" && !sealed { throw failure() }
        // A sealed profile only ever comes from the keychain, under its tag.
        if sealed && reference != kind { throw failure() }
        return (config, kind)
    }

    /// True when the JSON carries a WireGuard private key or a PSK. An
    /// unreadable config is treated as sensitive so it is not started inline.
    static func containsKeyMaterial(_ config: String) -> Bool {
        guard let data = config.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return true
        }
        return hasSecret(object)
    }

    private static func hasSecret(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                if key == "private_key" || key == "pre_shared_key" { return true }
                if hasSecret(child) { return true }
            }
            return false
        }
        if let list = value as? [Any] {
            for child in list where hasSecret(child) { return true }
        }
        return false
    }

    static func failure() -> NSError {
        NSError(domain: "ErebrusTunnel", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "VPN configuration unavailable"])
    }

    private static func query() throws -> [String: Any] {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "TunnelKeychainGroup") as? String,
              !group.isEmpty else { throw failure() }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: "com.erebrus.vpn.sealed-profile",
            kSecAttrAccount as String: "current",
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func save(_ config: String) throws {
        let key = try query()
        let value: [String: Any] = [
            kSecValueData as String: Data(config.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(key as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure() }
    }

    static func load(id: String) throws -> String {
        var key = try query()
        key[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(key as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let config = String(data: data, encoding: .utf8),
              try kind(config) == id else { throw failure() }
        return config
    }

    static func clear() throws {
        let status = SecItemDelete(try query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure() }
    }
}
