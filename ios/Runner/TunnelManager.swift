import Foundation
import NetworkExtension

/// Controls the iOS Packet Tunnel Provider via NETunnelProviderManager.
final class TunnelManager {
    static let shared = TunnelManager()

    private(set) var stage: String = "disconnected"
    @MainActor private(set) var lastError: String?
    var onStageChange: ((String) -> Void)?

    private var statusObserver: NSObjectProtocol?
    private var currentManager: NETunnelProviderManager?
    private weak var observedConnection: NEVPNConnection?

    private let migrationLock = NSLock()
    private var legacyMigration: Task<Void, Never>?

    private init() {}

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    func prepare() async -> Bool {
        await MainActor.run { lastError = nil }
        do {
            _ = try await loadOrCreateManager()
            await migrateLegacyProfile().value
            return true
        } catch {
            await MainActor.run { lastError = error.localizedDescription }
            NSLog("[TunnelManager] prepare failed: \(error)")
            return false
        }
    }

    func start(config: String, profileName: String, routing: TunnelRouting) async throws {
        await MainActor.run { lastError = nil }
        do {
            try await startTunnel(config: config, profileName: profileName, routing: routing)
        } catch {
            await MainActor.run { lastError = error.localizedDescription }
            throw error
        }
    }

    private func startTunnel(config: String, profileName: String, routing: TunnelRouting) async throws {
        setStage("connecting")
        try await queueStart(config: config, profileName: profileName, routing: routing).value
    }

    /// Queues the start with the moves: after any move already queued, and
    /// before any move queued while it runs. A move saves the copy of the
    /// preference it loaded. One running during the start could judge the
    /// old profile against the keychain item the start just wrote, and save
    /// that stale copy over the new profile.
    private func queueStart(
        config: String, profileName: String, routing: TunnelRouting
    ) -> Task<Void, Error> {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        let previous = legacyMigration
        let start = Task {
            await previous?.value
            try await self.replaceProfileAndStart(
                config: config, profileName: profileName, routing: routing
            )
        }
        legacyMigration = Task { _ = await start.result }
        return start
    }

    private func replaceProfileAndStart(
        config: String, profileName: String, routing: TunnelRouting
    ) async throws {
        let manager = try await loadOrCreateManager()

        // An existing On Demand rule can start this profile as soon as its
        // preferences change. Suspend it while replacing the provider config,
        // otherwise startVPNTunnel() can race neagent and report
        // NEVPNError.configurationInvalid/configurationStale.
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            observeStatus(of: manager)
        }

        if manager.connection.status != .disconnected &&
            manager.connection.status != .invalid {
            manager.connection.stopVPNTunnel()
            await waitUntilDisconnected(manager)
        }

        let proto = manager.protocolConfiguration as! NETunnelProviderProtocol
        proto.providerBundleIdentifier = TunnelConstants.tunnelBundleId
        proto.serverAddress = TunnelConstants.providerDescription
        // Written on every connect, so the saved profile follows the kill
        // switch and "Allow LAN access" settings. The system applies them to
        // every start of this profile, On Demand restarts included.
        proto.includeAllNetworks = routing.includeAllNetworks
        proto.excludeLocalNetworks = routing.excludeLocalNetworks
        let kind = try TunnelConfiguration.kind(config)
        let hadReference = proto.providerConfiguration?[TunnelConfiguration.referenceKey] != nil
        let saved = try storeProfile(config, kind: kind, profileName: profileName)
        proto.providerConfiguration = saved
        manager.localizedDescription = TunnelConstants.providerDescription
        manager.isEnabled = true
        try await manager.saveToPreferences()
        if hadReference && saved[TunnelConfiguration.referenceKey] == nil {
            try TunnelConfiguration.clear()
        }

        // Network Extension preferences are owned by a system process. Reload
        // the just-saved configuration before starting so the connection uses
        // the current generation rather than a stale in-memory manager.
        try await manager.loadFromPreferences()
        observeStatus(of: manager)
        try manager.connection.startVPNTunnel()
        refreshStageFromSystem()
    }

    func stop() async {
        setStage("disconnecting")
        await settleLegacyMigration()
        guard let manager = try? await loadManager() else {
            setStage("disconnected")
            return
        }
        // Disable On Demand first so stopping a user-requested connection does
        // not immediately cause the system to launch it again.
        manager.isOnDemandEnabled = false
        manager.isEnabled = false
        try? await manager.saveToPreferences()
        manager.connection.stopVPNTunnel()
        await waitUntilDisconnected(manager)
        setStage("disconnected")
    }

    /// Erase the saved profile. The preference is wiped even when the keychain
    /// delete fails, and the keychain delete is retried after the preference
    /// no longer points at it. A missing profile is still a failure: sign-out
    /// must not report success while an inline key remains.
    func clearConfiguration() async throws {
        await settleLegacyMigration()
        var keychainError: Error?
        do {
            try TunnelConfiguration.clear()
        } catch {
            keychainError = error
        }
        let manager: NETunnelProviderManager
        do {
            manager = try await loadManager()
        } catch {
            let missing = (error as NSError).domain == "ErebrusTunnel" && (error as NSError).code == 1
            if missing {
                if let keychainError { throw keychainError }
                return
            }
            if let keychainError { throw keychainError }
            throw error
        }
        manager.isOnDemandEnabled = false
        manager.onDemandRules = []
        manager.isEnabled = false
        if manager.connection.status != .disconnected &&
            manager.connection.status != .invalid {
            manager.connection.stopVPNTunnel()
            await waitUntilDisconnected(manager)
        }
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration = [:]
        try await manager.saveToPreferences()
        if keychainError != nil {
            try TunnelConfiguration.clear()
        }
    }

    /// A block profile has no keys and stays in the preference. Every other
    /// profile, including a classical one, goes to the device-only keychain.
    /// Under a required policy a non-sealed profile is refused.
    private func storeProfile(
        _ config: String, kind: String, profileName: String
    ) throws -> [String: Any] {
        var saved: [String: Any] = [TunnelConstants.profileNameKey: profileName]
        if kind == "block" {
            saved[TunnelConstants.configKey] = config
            return saved
        }
        if TunnelConfiguration.requiresSealed && !kind.hasPrefix("sealed-wg-") {
            throw TunnelConfiguration.failure()
        }
        try TunnelConfiguration.save(config)
        saved[TunnelConfiguration.referenceKey] = kind
        return saved
    }

    /// Moves an inline profile after a policy write that landed. A failed
    /// write leaves the profile where it is.
    func policyWritten(saved: Bool) {
        guard saved else { return }
        migrateLegacyProfile()
    }

    /// Runs the move after any move already running, and records it so the
    /// methods that save the preference can wait for it.
    @discardableResult
    private func migrateLegacyProfile() -> Task<Void, Never> {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        let previous = legacyMigration
        let task = Task {
            await previous?.value
            await self.migrateLegacyInlineSecrets()
            await self.disableUnstartableOnDemand()
        }
        legacyMigration = task
        return task
    }

    /// A move saves the copy of the preference it loaded, so a save made while
    /// it runs (a new profile, On Demand turned off, sign-out) could be
    /// overwritten by the older copy. Every other save waits for it first.
    private func settleLegacyMigration() async {
        await pendingLegacyMigration()?.value
    }

    private func pendingLegacyMigration() -> Task<Void, Never>? {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        return legacyMigration
    }

    /// Moves a preference that still embeds a private key or a PSK into the
    /// keychain. A classical profile is stripped, not started, while the
    /// workspace requires a sealed key.
    private func migrateLegacyInlineSecrets() async {
        // A missing flag must keep the older inline profile startable.
        guard TunnelConfiguration.sealedRequirement != nil else { return }
        guard let manager = try? await loadManager(),
              let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
              var saved = proto.providerConfiguration,
              saved[TunnelConfiguration.referenceKey] == nil,
              let inline = saved[TunnelConstants.configKey] as? String,
              TunnelConfiguration.containsKeyMaterial(inline) else { return }
        guard let kind = try? TunnelConfiguration.kind(inline), kind != "block" else { return }
        if TunnelConfiguration.requiresSealedExplicitly && !kind.hasPrefix("sealed-wg-") {
            saved.removeValue(forKey: TunnelConstants.configKey)
            proto.providerConfiguration = saved
            try? await manager.saveToPreferences()
            return
        }
        do {
            try TunnelConfiguration.save(inline)
            saved.removeValue(forKey: TunnelConstants.configKey)
            saved[TunnelConfiguration.referenceKey] = kind
            proto.providerConfiguration = saved
            try await manager.saveToPreferences()
        } catch {
            NSLog("[TunnelManager] could not move inline keys out of the VPN preference: \(error)")
        }
    }

    /// Enables system-managed reconnects on any primary network. The last
    /// successfully saved provider configuration is reused, so no gateway call
    /// is required when iOS starts the extension in the background.
    ///
    /// The saved profile is the kill-switch block profile after the kill
    /// switch engaged, and a disconnect leaves it saved. On Demand is armed for
    /// it only with [allowBlockProfile], which the app passes only while a
    /// kill-switch session is active.
    func setOnDemandEnabled(_ enabled: Bool, allowBlockProfile: Bool = false) async -> Bool {
        await settleLegacyMigration()
        guard let manager = try? await loadManager() else { return false }
        if enabled && !Self.profileStartable(manager, allowBlock: allowBlockProfile) {
            NSLog("[TunnelManager] On Demand left off: the saved profile cannot start or only blocks")
            await turnOffOnDemand(manager)
            return false
        }
        if enabled {
            let connect = NEOnDemandRuleConnect()
            connect.interfaceTypeMatch = .any
            manager.onDemandRules = [connect]
            manager.isEnabled = true
        } else {
            manager.onDemandRules = []
        }
        manager.isOnDemandEnabled = enabled
        do {
            try await manager.saveToPreferences()
            return true
        } catch {
            NSLog("[TunnelManager] on-demand update failed: \(error)")
            return false
        }
    }

    /// True when the extension would start the saved profile. An empty
    /// profile (after sign-out) and a classical one under a required policy
    /// are refused there, and On Demand would relaunch them on every network
    /// change.
    /// With [allowBlock] false the block profile counts as not startable.
    private static func profileStartable(
        _ manager: NETunnelProviderManager, allowBlock: Bool = true
    ) -> Bool {
        guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
              let saved = proto.providerConfiguration,
              let started = try? TunnelConfiguration.startable(
                  saved,
                  sealedRequired: TunnelConfiguration.sealedRequirement,
                  load: { try TunnelConfiguration.load(id: $0) }
              ) else { return false }
        return allowBlock || started.kind != "block"
    }

    /// Runs after a policy write and at launch: a profile the new policy
    /// refuses must not stay under On Demand.
    private func disableUnstartableOnDemand() async {
        guard let manager = try? await loadManager(),
              manager.isOnDemandEnabled,
              !Self.profileStartable(manager) else { return }
        NSLog("[TunnelManager] On Demand turned off: the saved profile cannot start")
        await turnOffOnDemand(manager)
    }

    private func turnOffOnDemand(_ manager: NETunnelProviderManager) async {
        guard manager.isOnDemandEnabled || !(manager.onDemandRules ?? []).isEmpty else { return }
        manager.isOnDemandEnabled = false
        manager.onDemandRules = []
        do {
            try await manager.saveToPreferences()
        } catch {
            NSLog("[TunnelManager] could not turn On Demand off: \(error)")
        }
    }

    func activeTunnelKind() async -> String? {
        guard let manager = try? await loadManager(),
              let session = manager.connection as? NETunnelProviderSession,
              session.status == .connected else { return nil }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(TunnelConfiguration.queryKind) { data in
                    continuation.resume(returning: data.flatMap { String(data: $0, encoding: .utf8) })
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    func refreshStageFromSystem() {
        if let manager = currentManager {
            setStage(mapStatus(manager.connection.status))
            return
        }
        Task {
            guard let manager = try? await loadManager() else {
                setStage("disconnected")
                return
            }
            setStage(mapStatus(manager.connection.status))
        }
    }

    private func mapStatus(_ status: NEVPNStatus) -> String {
        switch status {
        case .connected: return "connected"
        case .connecting, .reasserting: return "connecting"
        case .disconnecting: return "disconnecting"
        case .disconnected, .invalid: return "disconnected"
        @unknown default: return "disconnected"
        }
    }

    private func waitUntilDisconnected(_ manager: NETunnelProviderManager) async {
        for _ in 0..<40 {
            if manager.connection.status == .disconnected ||
                manager.connection.status == .invalid {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        NSLog("[TunnelManager] timed out waiting for the previous VPN session to stop")
    }

    private func setStage(_ value: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.setStage(value)
            }
            return
        }
        guard stage != value else { return }
        stage = value
        onStageChange?(value)
    }

    /// Observe only the connection we manage. Never load VPN preferences from
    /// inside NEVPNStatusDidChange: loading creates connection objects and can
    /// recursively generate more status notifications/XPC work.
    private func observeStatus(of manager: NETunnelProviderManager) {
        let install = { [weak self] in
            guard let self else { return }
            let connection = manager.connection
            self.currentManager = manager
            if self.observedConnection === connection { return }
            if let statusObserver = self.statusObserver {
                NotificationCenter.default.removeObserver(statusObserver)
            }
            self.observedConnection = connection
            self.statusObserver = NotificationCenter.default.addObserver(
                forName: .NEVPNStatusDidChange,
                object: connection,
                queue: .main
            ) { [weak self, weak connection] _ in
                guard let self, let connection else { return }
                self.setStage(self.mapStatus(connection.status))
            }
        }
        if Thread.isMainThread {
            install()
        } else {
            DispatchQueue.main.async(execute: install)
        }
    }

    private func loadManager() async throws -> NETunnelProviderManager {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let existing = managers.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerBundleIdentifier == TunnelConstants.tunnelBundleId
        }) {
            observeStatus(of: existing)
            return existing
        }
        throw NSError(domain: "ErebrusTunnel", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "VPN profile not found",
        ])
    }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        do {
            return try await loadManager()
        } catch {
            let failure = error as NSError
            guard failure.domain == "ErebrusTunnel", failure.code == 1 else { throw error }
        }
        let manager = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = TunnelConstants.tunnelBundleId
        proto.serverAddress = TunnelConstants.providerDescription
        manager.protocolConfiguration = proto
        manager.localizedDescription = TunnelConstants.providerDescription
        observeStatus(of: manager)
        return manager
    }
}

/// How the saved profile routes traffic, from the kill switch and "Allow LAN
/// access" settings at connect time.
struct TunnelRouting {
    /// Kill switch: the system drops traffic outside the tunnel, even while
    /// the extension is down, until it reconnects or the user disconnects.
    var includeAllNetworks = false
    /// "Allow LAN access": local networks stay reachable outside the tunnel.
    /// Only takes effect with includeAllNetworks; without it the config's
    /// excluded routes keep LAN traffic outside.
    var excludeLocalNetworks = true
}
