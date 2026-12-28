import Foundation
import RGAppGroupIdentifier

public final class MixLinkConfigStore {
    private static let activeClusterDefaultsKey = "mixlink_active_cluster_id"
    private static let activeSnapshotDefaultsKey = "mixlink_active_node_snapshot_v1"
    private static let configDirectoryName = "mixlink-config"
    private static let stateFileName = "state.json"

    private let lock = NSLock()
    private let baseDirectoryOverride: URL?
    private let userDefaultsOverride: UserDefaults?
    private var cachedState: MixLinkConfigPersistentState?

    public init(baseDirectory: URL? = nil, userDefaults: UserDefaults? = nil) {
        self.baseDirectoryOverride = baseDirectory
        self.userDefaultsOverride = userDefaults
    }

    // MARK: - Cluster Data Directory Isolation

    /// Maps a cluster identifier to a safe, deterministic data directory name under the App Group container.
    /// Delegates to `rgMixLinkDataDirectoryName(forClusterId:)` so the main app and all 6 extensions share
    /// a single source of truth.
    public static func dataDirectoryName(forClusterId clusterId: String) -> String {
        return rgMixLinkDataDirectoryName(forClusterId: clusterId)
    }

    /// Synchronous, fast O(1) active rootPath resolution used by the main app and all 6 extensions at process launch.
    public static func activeRootPath(appGroupPath: String, userDefaults: UserDefaults? = nil) -> String {
        return rgActiveTelegramDataRootPath(appGroupPath, userDefaults: userDefaults)
    }

    /// Synchronous active node snapshot for TelegramCore `initializedNetwork(...)` across main app and extensions.
    public static func activeSnapshotSync(userDefaults: UserDefaults? = nil) -> MixLinkActiveNodeSnapshot {
        let defaults = userDefaults ?? rgSharedUserDefaults()
        if let data = defaults?.data(forKey: self.activeSnapshotDefaultsKey),
           let snapshot = try? JSONDecoder().decode(MixLinkActiveNodeSnapshot.self, from: data) {
            return snapshot
        }
        return .defaultOfficial
    }

    /// Returns whether a cluster's isolated data directory already has persisted Postbox account metadata on disk.
    public static func hasExistingAccountData(appGroupPath: String, clusterId: String) -> Bool {
        let rootPath = appGroupPath + "/" + self.dataDirectoryName(forClusterId: clusterId)
        let metadataPath = rootPath + "/accounts-metadata"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: metadataPath, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: metadataPath)) ?? []
        return !entries.isEmpty
    }

    // MARK: - State Read / Write

    private func resolvedUserDefaults() -> UserDefaults? {
        return self.userDefaultsOverride ?? rgSharedUserDefaults()
    }

    private func stateFileURL() -> URL? {
        guard let base = self.baseDirectoryOverride ?? rgDataContainerURL() else {
            return nil
        }
        return base
            .appendingPathComponent(Self.configDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.stateFileName, isDirectory: false)
    }

    public func loadState() -> MixLinkConfigPersistentState {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let cached = self.cachedState {
            return cached
        }
        var state = MixLinkConfigPersistentState()
        if let url = self.stateFileURL(),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(MixLinkConfigPersistentState.self, from: data) {
            state = decoded
        }
        self.cachedState = state
        return state
    }

    @discardableResult
    public func updateState(_ mutate: (inout MixLinkConfigPersistentState) -> Void) -> MixLinkConfigPersistentState {
        self.lock.lock()
        defer { self.lock.unlock() }

        var state: MixLinkConfigPersistentState
        if let cached = self.cachedState {
            state = cached
        } else if let url = self.stateFileURL(),
                  let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(MixLinkConfigPersistentState.self, from: data) {
            state = decoded
        } else {
            state = MixLinkConfigPersistentState()
        }

        mutate(&state)

        if !state.knownClusterIds.contains(state.activeClusterId) {
            state.knownClusterIds.append(state.activeClusterId)
        }
        if !state.knownClusterIds.contains(MixLinkConfigDefaults.officialClusterId) {
            state.knownClusterIds.insert(MixLinkConfigDefaults.officialClusterId, at: 0)
        }

        self.cachedState = state
        self.persistLocked(state)
        self.syncDefaultsSnapshotLocked(state)
        return state
    }

    public func syncDefaultsSnapshot() {
        self.lock.lock()
        defer { self.lock.unlock() }
        let state = self.cachedState ?? MixLinkConfigPersistentState()
        self.syncDefaultsSnapshotLocked(state)
    }

    private func persistLocked(_ state: MixLinkConfigPersistentState) {
        guard let url = self.stateFileURL() else {
            return
        }
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: [.atomic])
        } catch {
            // Keep in-memory state + UserDefaults snapshot consistent even if disk write fails.
        }
    }

    private func syncDefaultsSnapshotLocked(_ state: MixLinkConfigPersistentState) {
        guard let defaults = self.resolvedUserDefaults() else {
            return
        }
        let allNodes = Self.mergedNodes(state: state)
        let resolvedNode = allNodes.first(where: { $0.id == state.activeNodeId })
            ?? allNodes.first(where: { $0.clusterId == state.activeClusterId && $0.enabled })
            ?? .builtinOfficial
        let env = state.cachedPayload?.env ?? MixLinkEnvConfig()
        let snapshot = MixLinkActiveNodeSnapshot(
            clusterId: resolvedNode.clusterId,
            node: resolvedNode,
            selectionMode: state.selectionMode,
            env: env
        )
        defaults.set(snapshot.clusterId, forKey: Self.activeClusterDefaultsKey)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.activeSnapshotDefaultsKey)
        }
        defaults.synchronize()
    }

    // MARK: - Merged Node Catalog

    /// Merges remote `/config` nodes + user-imported QR/custom nodes + guaranteed official fallback node.
    /// Custom nodes are never wiped when `/config` refreshes.
    public static func mergedNodes(state: MixLinkConfigPersistentState) -> [MixLinkNodeConfig] {
        let flags = state.cachedPayload?.env.featureFlags ?? MixLinkFeatureFlags()
        var byId: [String: MixLinkNodeConfig] = [:]
        var orderedIds: [String] = []

        func upsert(_ node: MixLinkNodeConfig) {
            if node.type == .official && !flags.allowOfficialNodes {
                return
            }
            if node.type == .gramsrv && !flags.allowSelfHostedNodes && node.source == .remote {
                return
            }
            if byId[node.id] == nil {
                orderedIds.append(node.id)
            }
            byId[node.id] = node
        }

        if let remoteNodes = state.cachedPayload?.nodes {
            for var node in remoteNodes {
                node.source = .remote
                upsert(node)
            }
        }

        for node in state.customNodes {
            upsert(node)
        }

        // Always keep an official node available if allowed (and guaranteed fallback when catalog is empty).
        let hasOfficial = orderedIds.compactMap { byId[$0] }.contains(where: { $0.type == .official })
        if !hasOfficial && (flags.allowOfficialNodes || orderedIds.isEmpty) {
            upsert(.builtinOfficial)
        }

        return orderedIds.compactMap { byId[$0] }
    }
}
