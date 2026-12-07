import Foundation
import Libbox
import NetworkExtension
import os.log

/// Runs sing-box/libbox inside the sandboxed macOS Network Extension.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: TunnelConstants.tunnelBundleId, category: "tunnel")

    private var boxService: LibboxBoxService?
    private var commandServer: LibboxCommandServer?
    private lazy var platformInterface = ExtensionPlatformInterface(self)
    private let kindLock = NSLock()
    private var activeKind: String?

    private func setKind(_ value: String?) {
        kindLock.lock()
        activeKind = value
        kindLock.unlock()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        kindLock.lock()
        let kind = activeKind
        kindLock.unlock()
        completionHandler?(messageData == TunnelConfiguration.queryKind ? kind.map { Data($0.utf8) } : nil)
    }

    private let statsMonitor = TunnelStatsMonitor()

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        Task {
            do {
                try await startTunnelAsync(options: options)
                completionHandler(nil)
            } catch {
                log.error("startTunnel failed: \(error.localizedDescription, privacy: .public)")
                stopService()
                completionHandler(error)
            }
        }
    }

    private func startTunnelAsync(options: [String: NSObject]?) async throws {
        let proto = protocolConfiguration as? NETunnelProviderProtocol
        let providerConfig = proto?.providerConfiguration ?? [:]
        let config: String
        let fromKeychain: Bool
        if let id = providerConfig[TunnelConfiguration.referenceKey] as? String {
            config = try TunnelConfiguration.load(id: id)
            fromKeychain = true
        } else if let saved = providerConfig[TunnelConstants.configKey] as? String,
                  !TunnelConfiguration.containsKeyMaterial(saved) {
            config = saved
            fromKeychain = false
        } else {
            // An inline profile that still holds a private key or a PSK is
            // refused. The app moves those into the keychain on its next launch.
            throw TunnelConfiguration.failure()
        }
        let kind = try TunnelConfiguration.kind(config)
        if TunnelConfiguration.containsKeyMaterial(config) && !fromKeychain {
            throw TunnelConfiguration.failure()
        }
        let sealed = kind.hasPrefix("sealed-wg-")
        if TunnelConfiguration.requiresSealed && kind != "block" && !sealed {
            throw TunnelConfiguration.failure()
        }
        if sealed && (providerConfig[TunnelConfiguration.referenceKey] as? String != kind) {
            throw TunnelConfiguration.failure()
        }

        let profileName =
            (providerConfig[TunnelConstants.profileNameKey] as? String) ?? "Erebrus"
        log.info(
            "startTunnel profile=\(profileName, privacy: .public) bytes=\(config.utf8.count, privacy: .public)"
        )

        try FilePath.ensureDirectory(FilePath.workingDirectory)
        try FilePath.ensureDirectory(FilePath.cacheDirectory)

        let setup = LibboxSetupOptions()
        setup.basePath = FilePath.sharedDirectory.path
        setup.workingPath = FilePath.workingDirectory.path
        setup.tempPath = FilePath.cacheDirectory.path

        var setupError: NSError?
        LibboxSetup(setup, &setupError)
        if let setupError { throw setupError }

        let stderrPath = FilePath.cacheDirectory
            .appendingPathComponent("stderr.log").path
        var stderrError: NSError?
        LibboxRedirectStderr(stderrPath, &stderrError)
        if let stderrError { throw stderrError }

        LibboxSetMemoryLimit(true)

        var serviceError: NSError?
        let service = LibboxNewService(config, platformInterface, &serviceError)
        if let serviceError { throw serviceError }
        guard let service else {
            throw NSError(domain: "ErebrusTunnel", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create libbox service",
            ])
        }

        try service.start()
        boxService = service

        guard let server = LibboxNewCommandServer(statsMonitor, 300) else {
            throw NSError(domain: "ErebrusTunnel", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Command server creation failed",
            ])
        }
        server.setService(service)
        try server.start()
        commandServer = server
        statsMonitor.start()
        setKind(kind)

        log.info("libbox service started")
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        log.info("stopTunnel reason=\(reason.rawValue, privacy: .public)")
        stopService()
        completionHandler()
    }

    private func stopService() {
        setKind(nil)
        statsMonitor.stop()
        platformInterface.reset()

        if let service = boxService {
            try? service.close()
            boxService = nil
        }
        if let server = commandServer {
            try? server.close()
            commandServer = nil
        }
    }

    func writeMessage(_ message: String) {
        commandServer?.writeMessage(message)
        log.info("\(message, privacy: .public)")
    }
}
