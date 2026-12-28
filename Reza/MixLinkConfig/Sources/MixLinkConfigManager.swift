import Foundation
import RGAppGroupIdentifier

public extension Notification.Name {
    static let mixLinkConfigDidChange = Notification.Name("MixLinkConfig.DidChange")
    static let mixLinkProbeResultsDidChange = Notification.Name("MixLinkConfig.ProbeResultsDidChange")
}

public final class MixLinkConfigManager {
    public static let shared = MixLinkConfigManager()

    public let store: MixLinkConfigStore
    public let prober: MixLinkNodeProber
    public private(set) var fetcher: MixLinkConfigFetcher

    private let lock = NSLock()
    private var seedEndpoints: [String] = MixLinkConfigDefaults.defaultSeedEndpoints
    private var publicKeysById: [String: String] = MixLinkConfigDefaults.defaultPublicKeys
    private var probeResults: [String: MixLinkNodeProbeResult] = [:]
    private var isBootstrapped = false

    private final class ConfigBox {
        let lock = NSLock()
        var seedEndpoints: [String] = MixLinkConfigDefaults.defaultSeedEndpoints
        var publicKeysById: [String: String] = MixLinkConfigDefaults.defaultPublicKeys
    }

    private let configBox = ConfigBox()

    public init(
        store: MixLinkConfigStore = MixLinkConfigStore(),
        prober: MixLinkNodeProber = MixLinkNodeProber(),
        transport: MixLinkHTTPTransport? = nil,
        nowProvider: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        allowInsecureLocalhostForTests: Bool = false
    ) {
        self.store = store
        self.prober = prober
        let box = self.configBox
        self.fetcher = MixLinkConfigFetcher(
            store: store,
            verifierProvider: {
                box.lock.lock()
                let keys = box.publicKeysById
                box.lock.unlock()
                return MixLinkConfigVerifier(publicKeysById: keys)
            },
            seedEndpointsProvider: {
                box.lock.lock()
                let seeds = box.seedEndpoints
                box.lock.unlock()
                return seeds
            },
            transport: transport,
            nowProvider: nowProvider,
            allowInsecureLocalhostForTests: allowInsecureLocalhostForTests
        )
    }

    /// Configures build-time seed endpoints and trusted Ed25519 public keys (e.g. from RG_CONFIG).
    public func configure(seedEndpoints: [String]? = nil, publicKeysById: [String: String]? = nil) {
        self.configBox.lock.lock()
        if let seeds = seedEndpoints, !seeds.isEmpty {
            self.configBox.seedEndpoints = seeds
        }
        if let keys = publicKeysById, !keys.isEmpty {
            for (k, v) in keys {
                self.configBox.publicKeysById[k] = v
            }
        }
        self.configBox.lock.unlock()
    }

    public func currentSeedEndpoints() -> [String] {
        self.configBox.lock.lock()
        defer { self.configBox.lock.unlock() }
        return self.configBox.seedEndpoints
    }

    public func currentPublicKeys() -> [String: String] {
        self.configBox.lock.lock()
        defer { self.configBox.lock.unlock() }
        return self.configBox.publicKeysById
    }

    // MARK: - Startup Bootstrap

    /// Starts background config refresh and network recovery monitoring without blocking launch.
    /// Ensures the shared UserDefaults snapshot is immediately consistent for main app and extensions.
    public func bootstrap() {
        self.lock.lock()
        let alreadyBootstrapped = self.isBootstrapped
        self.isBootstrapped = true
        self.lock.unlock()

        let _ = self.store.loadState()
        self.store.syncDefaultsSnapshot()

        guard !alreadyBootstrapped else { return }

        self.fetcher.startNetworkRecoveryMonitor { [weak self] in
            self?.refreshIfNeeded()
        }
        self.refreshIfNeeded()
    }

    public func refreshIfNeeded() {
        if self.fetcher.isTTLExpired() {
            self.refreshConfig(forceIgnoreCooldown: false)
        }
    }

    public func refreshConfig(
        forceIgnoreCooldown: Bool = false,
        completion: ((Result<MixLinkConfigFetchResult, MixLinkConfigFetchError>) -> Void)? = nil
    ) {
        self.fetcher.fetch(forceIgnoreCooldown: forceIgnoreCooldown) { [weak self] result in
            guard let self else { return }
            self.postConfigChanged()
            if case .success = result {
                self.probeAllNodes(autoApplyIfInAutoMode: true)
            }
            completion?(result)
        }
    }

    // MARK: - Read State

    public var currentState: MixLinkConfigPersistentState {
        return self.store.loadState()
    }

    public var activeSnapshot: MixLinkActiveNodeSnapshot {
        let state = self.store.loadState()
        let nodes = MixLinkConfigStore.mergedNodes(state: state)
        let activeNode = nodes.first(where: { $0.id == state.activeNodeId })
            ?? nodes.first(where: { $0.clusterId == state.activeClusterId && $0.enabled })
            ?? .builtinOfficial
        let env = state.cachedPayload?.env ?? MixLinkEnvConfig()
        return MixLinkActiveNodeSnapshot(
            clusterId: activeNode.clusterId,
            node: activeNode,
            selectionMode: state.selectionMode,
            env: env
        )
    }

    public var allNodes: [MixLinkNodeConfig] {
        return MixLinkConfigStore.mergedNodes(state: self.store.loadState())
    }

    public var endpointStatuses: [MixLinkEndpointStatus] {
        return MixLinkConfigFetcher.endpointStatuses(
            state: self.store.loadState(),
            seedEndpoints: self.currentSeedEndpoints(),
            now: Date().timeIntervalSince1970
        )
    }

    public func currentProbeResults() -> [String: MixLinkNodeProbeResult] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.probeResults
    }

    // MARK: - Probing & Node Selection

    public func probeAllNodes(
        autoApplyIfInAutoMode: Bool = false,
        allowCrossClusterAutoSwitch: Bool = false,
        completion: (([String: MixLinkNodeProbeResult]) -> Void)? = nil
    ) {
        let nodes = self.allNodes
        self.prober.probeAll(nodes: nodes) { [weak self] results in
            guard let self else { return }
            self.lock.lock()
            self.probeResults = results
            self.lock.unlock()

            if autoApplyIfInAutoMode {
                let state = self.store.loadState()
                if state.selectionMode == .auto {
                    let restrictCluster: String? = allowCrossClusterAutoSwitch ? nil : state.activeClusterId
                    let best = MixLinkNodeProber.selectBestNode(
                        nodes: nodes,
                        probeResults: results,
                        restrictToClusterId: restrictCluster
                    )
                    if best.id != state.activeNodeId {
                        self.store.updateState { s in
                            s.activeNodeId = best.id
                            s.activeClusterId = best.clusterId
                        }
                        self.postConfigChanged()
                    }
                }
            }

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .mixLinkProbeResultsDidChange, object: self)
            }
            completion?(results)
        }
    }

    /// Switches to automatic mode within the current cluster (or picks best available node).
    @discardableResult
    public func setAutoSelectionMode(allowCrossCluster: Bool = false) -> MixLinkNodeSwitchResult {
        let state = self.store.loadState()
        let nodes = MixLinkConfigStore.mergedNodes(state: state)
        let results = self.currentProbeResults()
        let best = MixLinkNodeProber.selectBestNode(
            nodes: nodes,
            probeResults: results,
            restrictToClusterId: allowCrossCluster ? nil : state.activeClusterId
        )
        let previousCluster = state.activeClusterId
        self.store.updateState { s in
            s.selectionMode = .auto
            s.activeNodeId = best.id
            s.activeClusterId = best.clusterId
        }
        self.postConfigChanged()
        if best.clusterId != previousCluster {
            return .requiresRestartForClusterChange(fromClusterId: previousCluster, toClusterId: best.clusterId, node: best)
        }
        return .appliedSameCluster(node: best)
    }

    /// Manually selects a specific node.
    /// - Preserves accounts in all clusters by storing each cluster in its own Postbox directory.
    /// - Returns `.requiresRestartForClusterChange` when switching between different clusters.
    @discardableResult
    public func selectNode(id nodeId: String) -> MixLinkNodeSwitchResult {
        let state = self.store.loadState()
        let nodes = MixLinkConfigStore.mergedNodes(state: state)
        guard let target = nodes.first(where: { $0.id == nodeId }) else {
            return .unchanged
        }
        let previousCluster = state.activeClusterId
        let previousNode = state.activeNodeId
        if previousNode == target.id && state.selectionMode == .manual(nodeId: target.id) {
            return .unchanged
        }

        self.store.updateState { s in
            s.selectionMode = .manual(nodeId: target.id)
            s.activeNodeId = target.id
            s.activeClusterId = target.clusterId
        }
        self.postConfigChanged()

        if target.clusterId != previousCluster {
            return .requiresRestartForClusterChange(fromClusterId: previousCluster, toClusterId: target.clusterId, node: target)
        }
        return .appliedSameCluster(node: target)
    }

    // MARK: - Commercial / QR Code Import

    public func importFromQRCodeOrURL(_ raw: String) -> Result<MixLinkNodeImportOutcome, MixLinkNodeImportError> {
        let verifier = MixLinkConfigVerifier(publicKeysById: self.currentPublicKeys())
        do {
            let outcome = try MixLinkNodeImportParser.parse(rawString: raw, verifier: verifier)
            switch outcome {
            case let .importedNodes(nodes):
                self.store.updateState { state in
                    for node in nodes {
                        state.customNodes.removeAll(where: { $0.id == node.id })
                        state.customNodes.append(node)
                        if let sub = node.commercial?.subscriptionUrl,
                           let norm = MixLinkConfigFetcher.normalizeEndpoint(sub),
                           !state.customSubscriptions.contains(norm) {
                            state.customSubscriptions.append(norm)
                        }
                    }
                }
                self.postConfigChanged()
                self.probeAllNodes()
            case let .addedSubscription(url):
                self.store.updateState { state in
                    if let norm = MixLinkConfigFetcher.normalizeEndpoint(url),
                       !state.customSubscriptions.contains(norm) {
                        state.customSubscriptions.insert(norm, at: 0)
                    }
                    state.failedAtByEndpoint.removeValue(forKey: url)
                }
                self.postConfigChanged()
                self.refreshConfig(forceIgnoreCooldown: false)
            }
            return .success(outcome)
        } catch let error as MixLinkNodeImportError {
            return .failure(error)
        } catch {
            return .failure(.invalidJSON(String(describing: error)))
        }
    }

    public func removeCustomNode(id nodeId: String) -> MixLinkNodeSwitchResult {
        let state = self.store.loadState()
        let wasActive = (state.activeNodeId == nodeId)
        let previousCluster = state.activeClusterId

        self.store.updateState { s in
            s.customNodes.removeAll(where: { $0.id == nodeId })
            if wasActive {
                s.selectionMode = .auto
                s.activeClusterId = MixLinkConfigDefaults.officialClusterId
                s.activeNodeId = MixLinkConfigDefaults.officialNodeId
            }
        }
        self.postConfigChanged()

        if wasActive && previousCluster != MixLinkConfigDefaults.officialClusterId {
            return .requiresRestartForClusterChange(
                fromClusterId: previousCluster,
                toClusterId: MixLinkConfigDefaults.officialClusterId,
                node: .builtinOfficial
            )
        }
        return wasActive ? .appliedSameCluster(node: .builtinOfficial) : .unchanged
    }

    private func postConfigChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mixLinkConfigDidChange, object: self)
        }
    }
}
