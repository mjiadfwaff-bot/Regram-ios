import Foundation

// MARK: - Defaults

public enum MixLinkConfigDefaults {
    /// Default fallback HTTPS endpoints used when no endpoints have been discovered yet or all remote lists are empty.
    /// Can be overridden/augmented at launch via RG_CONFIG (`mixlink_seed_endpoints`).
    public static let defaultSeedEndpoints: [String] = [
        "https://mixlink.cc/config",
    ]

    /// Built-in Ed25519 public keys (key_id -> Base64 raw 32-byte public key).
    /// Production builds should inject their live key(s) via RG_CONFIG (`mixlink_config_public_keys`)
    /// generated with `build-system/mixlink/sign-config.py keygen`.
    public static let defaultPublicKeys: [String: String] = [:]

    public static let defaultTTLSeconds: TimeInterval = 3600
    public static let defaultFailCooldownHours: Double = 6.0
    public static let defaultRequestTimeoutSeconds: TimeInterval = 4.0
    public static let maxSupportedSchemaVersion: Int = 1
    public static let officialClusterId: String = "official"
    public static let officialNodeId: String = "official-default"
}

// MARK: - Signed Envelope & Remote Payload

public struct MixLinkConfigEnvelope: Codable, Equatable {
    public let payloadBase64: String
    public let signature: String
    public let keyId: String

    enum CodingKeys: String, CodingKey {
        case payloadBase64 = "payload_base64"
        case signature
        case keyId = "key_id"
    }

    public init(payloadBase64: String, signature: String, keyId: String) {
        self.payloadBase64 = payloadBase64
        self.signature = signature
        self.keyId = keyId
    }
}

public struct MixLinkRemoteConfigPayload: Codable, Equatable {
    public var schemaVersion: Int
    public var configVersion: Int64
    public var ttlSeconds: TimeInterval
    public var failCooldownHours: Double
    public var requestTimeoutSeconds: TimeInterval
    public var configEndpoints: [String]
    public var env: MixLinkEnvConfig
    public var nodes: [MixLinkNodeConfig]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case configVersion = "config_version"
        case ttlSeconds = "ttl_seconds"
        case failCooldownHours = "fail_cooldown_hours"
        case requestTimeoutSeconds = "request_timeout_seconds"
        case configEndpoints = "config_endpoints"
        case env
        case nodes
    }

    public init(
        schemaVersion: Int = 1,
        configVersion: Int64 = 0,
        ttlSeconds: TimeInterval = MixLinkConfigDefaults.defaultTTLSeconds,
        failCooldownHours: Double = MixLinkConfigDefaults.defaultFailCooldownHours,
        requestTimeoutSeconds: TimeInterval = MixLinkConfigDefaults.defaultRequestTimeoutSeconds,
        configEndpoints: [String] = [],
        env: MixLinkEnvConfig = MixLinkEnvConfig(),
        nodes: [MixLinkNodeConfig] = [MixLinkNodeConfig.builtinOfficial]
    ) {
        self.schemaVersion = schemaVersion
        self.configVersion = configVersion
        self.ttlSeconds = ttlSeconds
        self.failCooldownHours = failCooldownHours
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.configEndpoints = configEndpoints
        self.env = env
        self.nodes = nodes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.configVersion = try c.decodeIfPresent(Int64.self, forKey: .configVersion) ?? 0
        self.ttlSeconds = max(60, try c.decodeIfPresent(TimeInterval.self, forKey: .ttlSeconds) ?? MixLinkConfigDefaults.defaultTTLSeconds)
        self.failCooldownHours = max(0.05, try c.decodeIfPresent(Double.self, forKey: .failCooldownHours) ?? MixLinkConfigDefaults.defaultFailCooldownHours)
        self.requestTimeoutSeconds = min(30, max(1, try c.decodeIfPresent(TimeInterval.self, forKey: .requestTimeoutSeconds) ?? MixLinkConfigDefaults.defaultRequestTimeoutSeconds))
        self.configEndpoints = try c.decodeIfPresent([String].self, forKey: .configEndpoints) ?? []
        self.env = try c.decodeIfPresent(MixLinkEnvConfig.self, forKey: .env) ?? MixLinkEnvConfig()
        self.nodes = try c.decodeIfPresent([MixLinkNodeConfig].self, forKey: .nodes) ?? []
    }
}

// MARK: - Environment & Feature Flags

public struct MixLinkFeatureFlags: Codable, Equatable {
    public var allowOfficialNodes: Bool
    public var allowSelfHostedNodes: Bool
    public var autoSelectBestNode: Bool
    public var allowCustomNodeImport: Bool
    public var allowQrNodeImport: Bool
    public var defaultSelectionMode: String

    enum CodingKeys: String, CodingKey {
        case allowOfficialNodes = "allow_official_nodes"
        case allowSelfHostedNodes = "allow_self_hosted_nodes"
        case autoSelectBestNode = "auto_select_best_node"
        case allowCustomNodeImport = "allow_custom_node_import"
        case allowQrNodeImport = "allow_qr_node_import"
        case defaultSelectionMode = "default_selection_mode"
    }

    public init(
        allowOfficialNodes: Bool = true,
        allowSelfHostedNodes: Bool = true,
        autoSelectBestNode: Bool = true,
        allowCustomNodeImport: Bool = true,
        allowQrNodeImport: Bool = true,
        defaultSelectionMode: String = "auto"
    ) {
        self.allowOfficialNodes = allowOfficialNodes
        self.allowSelfHostedNodes = allowSelfHostedNodes
        self.autoSelectBestNode = autoSelectBestNode
        self.allowCustomNodeImport = allowCustomNodeImport
        self.allowQrNodeImport = allowQrNodeImport
        self.defaultSelectionMode = defaultSelectionMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.allowOfficialNodes = try c.decodeIfPresent(Bool.self, forKey: .allowOfficialNodes) ?? true
        self.allowSelfHostedNodes = try c.decodeIfPresent(Bool.self, forKey: .allowSelfHostedNodes) ?? true
        self.autoSelectBestNode = try c.decodeIfPresent(Bool.self, forKey: .autoSelectBestNode) ?? true
        self.allowCustomNodeImport = try c.decodeIfPresent(Bool.self, forKey: .allowCustomNodeImport) ?? true
        self.allowQrNodeImport = try c.decodeIfPresent(Bool.self, forKey: .allowQrNodeImport) ?? true
        self.defaultSelectionMode = try c.decodeIfPresent(String.self, forKey: .defaultSelectionMode) ?? "auto"
    }
}

public struct MixLinkEnvConfig: Codable, Equatable {
    public var brandName: String
    public var brandNameZh: String
    public var clientApiBase: String?
    public var supportUrl: String?
    public var tosUrl: String?
    public var privacyUrl: String?
    public var nodeStoreUrl: String?
    public var extra: [String: String]
    public var featureFlags: MixLinkFeatureFlags

    enum CodingKeys: String, CodingKey {
        case brandName = "brand_name"
        case brandNameZh = "brand_name_zh"
        case clientApiBase = "client_api_base"
        case supportUrl = "support_url"
        case tosUrl = "tos_url"
        case privacyUrl = "privacy_url"
        case nodeStoreUrl = "node_store_url"
        case extra
        case featureFlags = "feature_flags"
    }

    public init(
        brandName: String = "MixLink",
        brandNameZh: String = "纸灰机",
        clientApiBase: String? = nil,
        supportUrl: String? = "https://mixlink.cc",
        tosUrl: String? = "https://mixlink.cc/tos",
        privacyUrl: String? = "https://mixlink.cc/privacy",
        nodeStoreUrl: String? = nil,
        extra: [String: String] = [:],
        featureFlags: MixLinkFeatureFlags = MixLinkFeatureFlags()
    ) {
        self.brandName = brandName
        self.brandNameZh = brandNameZh
        self.clientApiBase = clientApiBase
        self.supportUrl = supportUrl
        self.tosUrl = tosUrl
        self.privacyUrl = privacyUrl
        self.nodeStoreUrl = nodeStoreUrl
        self.extra = extra
        self.featureFlags = featureFlags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.brandName = try c.decodeIfPresent(String.self, forKey: .brandName) ?? "MixLink"
        self.brandNameZh = try c.decodeIfPresent(String.self, forKey: .brandNameZh) ?? "纸灰机"
        self.clientApiBase = try c.decodeIfPresent(String.self, forKey: .clientApiBase)
        self.supportUrl = try c.decodeIfPresent(String.self, forKey: .supportUrl)
        self.tosUrl = try c.decodeIfPresent(String.self, forKey: .tosUrl)
        self.privacyUrl = try c.decodeIfPresent(String.self, forKey: .privacyUrl)
        self.nodeStoreUrl = try c.decodeIfPresent(String.self, forKey: .nodeStoreUrl)
        self.extra = try c.decodeIfPresent([String: String].self, forKey: .extra) ?? [:]
        self.featureFlags = try c.decodeIfPresent(MixLinkFeatureFlags.self, forKey: .featureFlags) ?? MixLinkFeatureFlags()
    }
}

// MARK: - Nodes & Commercial Metadata

public enum MixLinkNodeType: String, Codable, Equatable {
    case official
    case gramsrv
}

public enum MixLinkNodeSource: String, Codable, Equatable {
    case builtin
    case remote
    case qrImported = "qr_imported"
    case manual
}

public struct MixLinkDatacenterEndpoint: Codable, Equatable {
    public var dcId: Int
    public var host: String
    public var port: UInt16

    enum CodingKeys: String, CodingKey {
        case dcId = "dc_id"
        case host
        case port
    }

    public init(dcId: Int, host: String, port: UInt16 = 443) {
        self.dcId = dcId
        self.host = host
        self.port = port
    }
}

public struct MixLinkNodeProbeConfig: Codable, Equatable {
    public var type: String // "tcp" or "http"
    public var host: String?
    public var port: UInt16?
    public var httpUrl: String?

    enum CodingKeys: String, CodingKey {
        case type
        case host
        case port
        case httpUrl = "http_url"
    }

    public init(type: String = "tcp", host: String? = nil, port: UInt16? = nil, httpUrl: String? = nil) {
        self.type = type
        self.host = host
        self.port = port
        self.httpUrl = httpUrl
    }
}

public struct MixLinkNodeCommercialMeta: Codable, Equatable {
    public var providerName: String?
    public var region: String?
    public var tags: [String]
    public var expiresAt: TimeInterval?
    public var recommended: Bool
    public var subscriptionUrl: String?
    public var purchaseUrl: String?

    enum CodingKeys: String, CodingKey {
        case providerName = "provider_name"
        case region
        case tags
        case expiresAt = "expires_at"
        case recommended
        case subscriptionUrl = "subscription_url"
        case purchaseUrl = "purchase_url"
    }

    public init(
        providerName: String? = nil,
        region: String? = nil,
        tags: [String] = [],
        expiresAt: TimeInterval? = nil,
        recommended: Bool = false,
        subscriptionUrl: String? = nil,
        purchaseUrl: String? = nil
    ) {
        self.providerName = providerName
        self.region = region
        self.tags = tags
        self.expiresAt = expiresAt
        self.recommended = recommended
        self.subscriptionUrl = subscriptionUrl
        self.purchaseUrl = purchaseUrl
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.providerName = try c.decodeIfPresent(String.self, forKey: .providerName)
        self.region = try c.decodeIfPresent(String.self, forKey: .region)
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.expiresAt = try c.decodeIfPresent(TimeInterval.self, forKey: .expiresAt)
        self.recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
        self.subscriptionUrl = try c.decodeIfPresent(String.self, forKey: .subscriptionUrl)
        self.purchaseUrl = try c.decodeIfPresent(String.self, forKey: .purchaseUrl)
    }
}

public struct MixLinkNodeConfig: Codable, Equatable, Identifiable {
    public var id: String
    public var clusterId: String
    public var name: String
    public var type: MixLinkNodeType
    public var source: MixLinkNodeSource
    public var enabled: Bool
    public var priority: Int
    public var defaultDcId: Int
    public var dcs: [MixLinkDatacenterEndpoint]
    public var fallbackAllDcsToDefault: Bool
    public var rsaPublicKeysPem: [String]
    public var apiId: Int32?
    public var apiHash: String?
    public var probe: MixLinkNodeProbeConfig?
    public var commercial: MixLinkNodeCommercialMeta?

    enum CodingKeys: String, CodingKey {
        case id
        case clusterId = "cluster_id"
        case name
        case type
        case source
        case enabled
        case priority
        case defaultDcId = "default_dc_id"
        case dcs
        case fallbackAllDcsToDefault = "fallback_all_dcs_to_default"
        case rsaPublicKeysPem = "rsa_public_keys_pem"
        case apiId = "api_id"
        case apiHash = "api_hash"
        case probe
        case commercial
    }

    public init(
        id: String,
        clusterId: String,
        name: String,
        type: MixLinkNodeType,
        source: MixLinkNodeSource = .remote,
        enabled: Bool = true,
        priority: Int = 20,
        defaultDcId: Int = 2,
        dcs: [MixLinkDatacenterEndpoint] = [],
        fallbackAllDcsToDefault: Bool = true,
        rsaPublicKeysPem: [String] = [],
        apiId: Int32? = nil,
        apiHash: String? = nil,
        probe: MixLinkNodeProbeConfig? = nil,
        commercial: MixLinkNodeCommercialMeta? = nil
    ) {
        self.id = id
        self.clusterId = clusterId
        self.name = name
        self.type = type
        self.source = source
        self.enabled = enabled
        self.priority = priority
        self.defaultDcId = defaultDcId
        self.dcs = dcs
        self.fallbackAllDcsToDefault = fallbackAllDcsToDefault
        self.rsaPublicKeysPem = rsaPublicKeysPem
        self.apiId = apiId
        self.apiHash = apiHash
        self.probe = probe
        self.commercial = commercial
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.type = try c.decode(MixLinkNodeType.self, forKey: .type)
        let defaultCluster = (self.type == .official) ? MixLinkConfigDefaults.officialClusterId : self.id
        self.clusterId = try c.decodeIfPresent(String.self, forKey: .clusterId) ?? defaultCluster
        self.name = try c.decode(String.self, forKey: .name)
        self.source = try c.decodeIfPresent(MixLinkNodeSource.self, forKey: .source) ?? .remote
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? (self.type == .official ? 50 : 20)
        self.defaultDcId = try c.decodeIfPresent(Int.self, forKey: .defaultDcId) ?? 2
        self.dcs = try c.decodeIfPresent([MixLinkDatacenterEndpoint].self, forKey: .dcs) ?? []
        self.fallbackAllDcsToDefault = try c.decodeIfPresent(Bool.self, forKey: .fallbackAllDcsToDefault) ?? true
        self.rsaPublicKeysPem = try c.decodeIfPresent([String].self, forKey: .rsaPublicKeysPem) ?? []
        self.apiId = try c.decodeIfPresent(Int32.self, forKey: .apiId)
        self.apiHash = try c.decodeIfPresent(String.self, forKey: .apiHash)
        self.probe = try c.decodeIfPresent(MixLinkNodeProbeConfig.self, forKey: .probe)
        self.commercial = try c.decodeIfPresent(MixLinkNodeCommercialMeta.self, forKey: .commercial)
    }

    /// Resolved datacenter map (dcId -> endpoint), optionally populating DCs 1..5 for single-DC gramsrv nodes.
    public func resolvedDatacenterMap() -> [Int: MixLinkDatacenterEndpoint] {
        guard self.type == .gramsrv, !self.dcs.isEmpty else {
            return [:]
        }
        var result: [Int: MixLinkDatacenterEndpoint] = [:]
        for ep in self.dcs {
            result[ep.dcId] = ep
        }
        if self.fallbackAllDcsToDefault {
            let primary = result[self.defaultDcId] ?? self.dcs[0]
            for dc in 1 ... 5 where result[dc] == nil {
                result[dc] = MixLinkDatacenterEndpoint(dcId: dc, host: primary.host, port: primary.port)
            }
        }
        return result
    }

    /// Primary TCP host/port used for latency probing if explicit probe config is omitted.
    public var effectiveProbeTarget: MixLinkNodeProbeConfig? {
        if let probe = self.probe {
            return probe
        }
        if self.type == .official {
            return MixLinkNodeProbeConfig(type: "tcp", host: "149.154.167.50", port: 443)
        }
        if let primary = self.dcs.first(where: { $0.dcId == self.defaultDcId }) ?? self.dcs.first {
            return MixLinkNodeProbeConfig(type: "tcp", host: primary.host, port: primary.port)
        }
        return nil
    }

    public static let builtinOfficial = MixLinkNodeConfig(
        id: MixLinkConfigDefaults.officialNodeId,
        clusterId: MixLinkConfigDefaults.officialClusterId,
        name: "Official",
        type: .official,
        source: .builtin,
        enabled: true,
        priority: 50,
        defaultDcId: 2,
        dcs: [],
        fallbackAllDcsToDefault: false,
        rsaPublicKeysPem: [],
        probe: MixLinkNodeProbeConfig(type: "tcp", host: "149.154.167.50", port: 443)
    )
}

// MARK: - Selection, Probe, Snapshot, Persistent State

public enum MixLinkNodeSelectionMode: Codable, Equatable {
    case auto
    case manual(nodeId: String)

    enum CodingKeys: String, CodingKey {
        case kind
        case nodeId = "node_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        if kind == "manual", let nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId), !nodeId.isEmpty {
            self = .manual(nodeId: nodeId)
        } else {
            self = .auto
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .auto:
            try c.encode("auto", forKey: .kind)
        case let .manual(nodeId):
            try c.encode("manual", forKey: .kind)
            try c.encode(nodeId, forKey: .nodeId)
        }
    }
}

public struct MixLinkNodeProbeResult: Codable, Equatable {
    public let nodeId: String
    public let reachable: Bool
    public let latencyMs: Double?
    public let errorDescription: String?
    public let measuredAt: TimeInterval

    public init(
        nodeId: String,
        reachable: Bool,
        latencyMs: Double?,
        errorDescription: String? = nil,
        measuredAt: TimeInterval
    ) {
        self.nodeId = nodeId
        self.reachable = reachable
        self.latencyMs = latencyMs
        self.errorDescription = errorDescription
        self.measuredAt = measuredAt
    }
}

public struct MixLinkActiveNodeSnapshot: Codable, Equatable {
    public let clusterId: String
    public let node: MixLinkNodeConfig
    public let selectionMode: MixLinkNodeSelectionMode
    public let env: MixLinkEnvConfig

    public var isCustomGramsrvNode: Bool {
        return self.node.type == .gramsrv && !self.node.dcs.isEmpty
    }

    public static let defaultOfficial = MixLinkActiveNodeSnapshot(
        clusterId: MixLinkConfigDefaults.officialClusterId,
        node: .builtinOfficial,
        selectionMode: .auto,
        env: MixLinkEnvConfig()
    )
}

public struct MixLinkConfigPersistentState: Codable, Equatable {
    public var lastSucceededEndpoint: String?
    public var knownEndpoints: [String]
    public var customSubscriptions: [String]
    public var failedAtByEndpoint: [String: TimeInterval]
    public var lastErrorByEndpoint: [String: String]
    public var lastFetchedAt: TimeInterval?
    public var cachedPayload: MixLinkRemoteConfigPayload?
    public var customNodes: [MixLinkNodeConfig]
    public var selectionMode: MixLinkNodeSelectionMode
    public var activeClusterId: String
    public var activeNodeId: String
    public var knownClusterIds: [String]

    public init(
        lastSucceededEndpoint: String? = nil,
        knownEndpoints: [String] = [],
        customSubscriptions: [String] = [],
        failedAtByEndpoint: [String: TimeInterval] = [:],
        lastErrorByEndpoint: [String: String] = [:],
        lastFetchedAt: TimeInterval? = nil,
        cachedPayload: MixLinkRemoteConfigPayload? = nil,
        customNodes: [MixLinkNodeConfig] = [],
        selectionMode: MixLinkNodeSelectionMode = .auto,
        activeClusterId: String = MixLinkConfigDefaults.officialClusterId,
        activeNodeId: String = MixLinkConfigDefaults.officialNodeId,
        knownClusterIds: [String] = [MixLinkConfigDefaults.officialClusterId]
    ) {
        self.lastSucceededEndpoint = lastSucceededEndpoint
        self.knownEndpoints = knownEndpoints
        self.customSubscriptions = customSubscriptions
        self.failedAtByEndpoint = failedAtByEndpoint
        self.lastErrorByEndpoint = lastErrorByEndpoint
        self.lastFetchedAt = lastFetchedAt
        self.cachedPayload = cachedPayload
        self.customNodes = customNodes
        self.selectionMode = selectionMode
        self.activeClusterId = activeClusterId
        self.activeNodeId = activeNodeId
        self.knownClusterIds = knownClusterIds
    }
}

public enum MixLinkNodeSwitchResult: Equatable {
    case unchanged
    case appliedSameCluster(node: MixLinkNodeConfig)
    case requiresRestartForClusterChange(fromClusterId: String, toClusterId: String, node: MixLinkNodeConfig)
}

public struct MixLinkEndpointStatus: Equatable, Identifiable {
    public var id: String { self.url }
    public let url: String
    public let isLastSucceeded: Bool
    public let isSeed: Bool
    public let isSubscription: Bool
    public let failedAt: TimeInterval?
    public let cooldownRemainingSeconds: TimeInterval
    public let lastError: String?

    public var isCoolingDown: Bool {
        return self.cooldownRemainingSeconds > 0
    }
}
