#if canImport(Erebruspq)
import Erebruspq
#endif
import CryptoKit
import FlutterMacOS

/// macOS implementation of `dev.erebrus/singbox` — WireGuard keygen and tunnel
/// control via [TunnelManager] + the ErebrusTunnel Network Extension.
final class SingboxBridge {
    static let shared = SingboxBridge()
    static let methodChannel = "dev.erebrus/singbox"
    static let statusChannel = "dev.erebrus/singbox/status"
    static let statsChannel = "dev.erebrus/singbox/stats"

    private var statusSink: FlutterEventSink?
    private(set) var stage = "disconnected"

    private init() {
        TunnelManager.shared.onStageChange = { [weak self] stage in
            self?.publishStage(stage)
        }
    }

    func register(with messenger: FlutterBinaryMessenger) {
        let method = FlutterMethodChannel(name: Self.methodChannel, binaryMessenger: messenger)
        method.setMethodCallHandler { [weak self] call, result in
            guard let self else { return }
            switch call.method {
            case "prepare":
                Task {
                    let ok = await TunnelManager.shared.prepare()
                    self.complete(result, with: ok)
                }
            case "start":
                guard let args = call.arguments as? [String: Any],
                      let config = args["config"] as? String else {
                    result(FlutterError(code: "ARGS", message: "config required", details: nil))
                    return
                }
                let name = (args["name"] as? String) ?? "Erebrus"
                let routing = TunnelRouting(
                    includeAllNetworks: (args["includeAllNetworks"] as? Bool) ?? false,
                    excludeLocalNetworks: (args["excludeLocalNetworks"] as? Bool) ?? true
                )
                Task {
                    do {
                        try await TunnelManager.shared.start(
                            config: config, profileName: name, routing: routing
                        )
                        self.complete(result, with: nil)
                    } catch {
                        self.publishStage("error")
                        self.complete(
                            result,
                            with: FlutterError(
                                code: "START",
                                message: error.localizedDescription,
                                details: nil
                            )
                        )
                    }
                }
            case "stop":
                Task {
                    await TunnelManager.shared.stop()
                    self.complete(result, with: nil)
                }
            case "usesLegacyProbe":
                guard let tag = call.arguments as? String,
                      tag.hasPrefix("sealed-wg-"),
                      let config = try? TunnelConfiguration.load(id: tag) else {
                    result(false)
                    return
                }
                result(TunnelConfiguration.usesLegacyProbe(config, tag: tag))
            case "activeTunnelKind":
                Task { self.complete(result, with: await TunnelManager.shared.activeTunnelKind()) }
            case "setQuantumRequired":
                guard let required = (call.arguments as? [String: Any])?["required"] as? Bool,
                      let defaults = UserDefaults(suiteName: TunnelConstants.appGroup) else {
                    result(FlutterError(code: "POLICY", message: "Cannot save tunnel policy", details: nil))
                    return
                }
                defaults.set(required, forKey: TunnelConfiguration.policyKey)
                let stored = defaults.object(forKey: TunnelConfiguration.policyKey) as? Bool
                let saved = defaults.synchronize() && stored == required
                TunnelManager.shared.policyWritten(saved: saved)
                result(saved)
            case "stage":
                result(self.stage)
            case "genWgKeys":
                result(self.generateWireGuardKeyPair())
            case "sealPsk":
                self.sealPsk(call.arguments as? [String: Any], result: result)
            case "setAppProxy", "clearAppProxy":
                // WKWebView and all other app traffic already traverse the
                // full-device packet tunnel.
                result(true)
            case "setOnDemandEnabled":
                let args = call.arguments as? [String: Any]
                let enabled = args?["enabled"] as? Bool ?? false
                let allowBlock = args?["allowBlock"] as? Bool ?? false
                Task {
                    let updated = await TunnelManager.shared.setOnDemandEnabled(
                        enabled, allowBlockProfile: allowBlock
                    )
                    self.complete(result, with: updated)
                }
            case "clearConfiguration":
                Task {
                    do {
                        try await TunnelManager.shared.clearConfiguration()
                        self.complete(result, with: true)
                    } catch {
                        self.complete(result, with: FlutterError(code: "CLEAR", message: "Cannot clear saved tunnel", details: nil))
                    }
                }
            case "lastError":
                Task {
                    let error = await TunnelManager.shared.lastError
                    self.complete(result, with: error)
                }
            default:
                result(FlutterMethodNotImplemented)
            }
        }

        let status = FlutterEventChannel(name: Self.statusChannel, binaryMessenger: messenger)
        status.setStreamHandler(StatusStreamHandler(bridge: self))

        let stats = FlutterEventChannel(name: Self.statsChannel, binaryMessenger: messenger)
        stats.setStreamHandler(StatsStreamHandler())
    }

    func bindStatusSink(_ sink: @escaping FlutterEventSink) {
        statusSink = sink
        TunnelManager.shared.refreshStageFromSystem()
        sink(stage)
    }

    func unbindStatusSink() {
        statusSink = nil
    }

    private func publishStage(_ value: String) {
        onPlatformThread { [weak self] in
            guard let self else { return }
            self.stage = value
            self.statusSink?(value)
        }
    }

    private func complete(_ result: @escaping FlutterResult, with value: Any?) {
        onPlatformThread {
            result(value)
        }
    }

    private func onPlatformThread(_ action: @escaping () -> Void) {
        if Thread.isMainThread {
            action()
        } else {
            DispatchQueue.main.async(execute: action)
        }
    }

    /// Seals a fresh WireGuard PSK to the node's signed age hybrid recipient
    /// (erebruspq.SealPSK). The PSK is returned to Dart once and never logged;
    /// the Go error text is fixed and carries no key material. Without the
    /// Erebruspq framework linked (scripts/setup-runner-erebruspq.rb) this
    /// reports SEAL_UNAVAILABLE and the app stays classical.
    private func sealPsk(_ args: [String: Any]?, result: @escaping FlutterResult) {
        #if canImport(Erebruspq)
        func arg(_ name: String) -> String { args?[name] as? String ?? "" }
        let nodeId = arg("nodeId")
        let nodeWgPublicKey = arg("nodeWgPublicKey")
        let clientWgPublicKey = arg("clientWgPublicKey")
        let recipient = arg("pskRecipient")
        let signature = arg("pskRecipientSig")
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSError?
            let sealed = ErebruspqSealPSK(nodeId, nodeWgPublicKey, clientWgPublicKey, recipient, signature, &error)
            DispatchQueue.main.async {
                if let sealed, error == nil {
                    result(["psk": sealed.psk, "sealed": sealed.sealed])
                } else {
                    result(FlutterError(code: "SEAL_FAILED", message: error?.localizedDescription ?? "sealing failed", details: nil))
                }
            }
        }
        #else
        result(FlutterError(code: "SEAL_UNAVAILABLE", message: "Erebruspq is not linked into this build", details: nil))
        #endif
    }

    private func generateWireGuardKeyPair() -> [String: String] {
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = privateKey.publicKey
        return [
            "private": privateKey.rawRepresentation.base64EncodedString(),
            "public": publicKey.rawRepresentation.base64EncodedString(),
        ]
    }
}

private final class StatusStreamHandler: NSObject, FlutterStreamHandler {
    weak var bridge: SingboxBridge?
    init(bridge: SingboxBridge) { self.bridge = bridge }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        bridge?.bindStatusSink(events)
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        bridge?.unbindStatusSink()
        return nil
    }
}

private final class StatsStreamHandler: NSObject, FlutterStreamHandler {
    private var timer: Timer?
    private var eventSink: FlutterEventSink?

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        emitStats()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            self?.emitStats()
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        timer?.invalidate()
        timer = nil
        eventSink = nil
        return nil
    }

    private func emitStats() {
        let defaults = sharedAppGroupDefaults
        eventSink?([
            "rx_bytes": defaults.integer(forKey: TunnelConstants.StatsKeys.rxBytes),
            "tx_bytes": defaults.integer(forKey: TunnelConstants.StatsKeys.txBytes),
            "downlink_bps": defaults.integer(
                forKey: TunnelConstants.StatsKeys.downlinkBps
            ),
            "uplink_bps": defaults.integer(
                forKey: TunnelConstants.StatsKeys.uplinkBps
            ),
        ])
    }

    private var sharedAppGroupDefaults: UserDefaults {
        UserDefaults(suiteName: TunnelConstants.appGroup) ?? .standard
    }
}
