import Foundation
import Network

public typealias MixLinkHTTPTransport = (_ url: URL, _ timeout: TimeInterval, _ completion: @escaping (Result<Data, Error>) -> Void) -> Void

public enum MixLinkConfigFetchError: Error, Equatable, CustomStringConvertible {
    case invalidURL(String)
    case insecureScheme(String)
    case httpStatus(Int)
    case transportError(String)
    case allEndpointsFailed([String: String])

    public var description: String {
        switch self {
        case let .invalidURL(url):
            return "Invalid URL: \(url)"
        case let .insecureScheme(url):
            return "Only HTTPS endpoints are allowed: \(url)"
        case let .httpStatus(code):
            return "HTTP \(code)"
        case let .transportError(msg):
            return msg
        case let .allEndpointsFailed(errors):
            return "All config endpoints failed (\(errors.count) tried)"
        }
    }
}

public struct MixLinkConfigFetchResult: Equatable {
    public let succeededEndpoint: String
    public let payload: MixLinkRemoteConfigPayload
    public let updatedVersion: Bool
    public let failedEndpointsInThisRun: [String: String]
}

public final class MixLinkConfigFetcher {
    private let store: MixLinkConfigStore
    private let verifierProvider: () -> MixLinkConfigVerifier
    private let seedEndpointsProvider: () -> [String]
    private let transport: MixLinkHTTPTransport
    private let nowProvider: () -> TimeInterval
    private let allowInsecureLocalhostForTests: Bool

    private let queue = DispatchQueue(label: "com.mixlink.config.fetcher")
    private var isFetching = false
    private var pendingCompletions: [(Result<MixLinkConfigFetchResult, MixLinkConfigFetchError>) -> Void] = []

    private var pathMonitor: NWPathMonitor?
    private var wasOffline = false

    public init(
        store: MixLinkConfigStore,
        verifierProvider: @escaping () -> MixLinkConfigVerifier,
        seedEndpointsProvider: @escaping () -> [String],
        transport: MixLinkHTTPTransport? = nil,
        nowProvider: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        allowInsecureLocalhostForTests: Bool = false
    ) {
        self.store = store
        self.verifierProvider = verifierProvider
        self.seedEndpointsProvider = seedEndpointsProvider
        self.transport = transport ?? Self.defaultHTTPTransport
        self.nowProvider = nowProvider
        self.allowInsecureLocalhostForTests = allowInsecureLocalhostForTests
    }

    deinit {
        self.pathMonitor?.cancel()
    }

    // MARK: - Pure Candidate Ordering & Cooldown Logic

    public static func normalizeEndpoint(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return nil
        }
        return url.absoluteString
    }

    public static func cooldownSeconds(for state: MixLinkConfigPersistentState) -> TimeInterval {
        let hours = state.cachedPayload?.failCooldownHours ?? MixLinkConfigDefaults.defaultFailCooldownHours
        return max(60.0, hours * 3600.0)
    }

    public static func isInCooldown(
        endpoint: String,
        failedAtByEndpoint: [String: TimeInterval],
        cooldownSeconds: TimeInterval,
        now: TimeInterval
    ) -> Bool {
        guard let failedAt = failedAtByEndpoint[endpoint] else {
            return false
        }
        return (now - failedAt) < cooldownSeconds
    }

    public static func cooldownRemainingSeconds(
        endpoint: String,
        failedAtByEndpoint: [String: TimeInterval],
        cooldownSeconds: TimeInterval,
        now: TimeInterval
    ) -> TimeInterval {
        guard let failedAt = failedAtByEndpoint[endpoint] else {
            return 0
        }
        return max(0, cooldownSeconds - (now - failedAt))
    }

    /// Constructs the ordered endpoint candidate list:
    /// 1. `lastSucceededEndpoint` first (if not in cooldown)
    /// 2. `customSubscriptions` and `knownEndpoints` (uncooled, deduplicated)
    /// 3. Built-in `seedEndpoints` (uncooled, deduplicated)
    /// 4. Safety fallback: if EVERY endpoint is currently in cooldown, retry all sorted by oldest `failedAt` first.
    public static func buildCandidateQueue(
        state: MixLinkConfigPersistentState,
        seedEndpoints: [String],
        now: TimeInterval,
        ignoreCooldown: Bool = false
    ) -> [String] {
        let cooldown = Self.cooldownSeconds(for: state)
        var allUnique: [String] = []
        var seen = Set<String>()

        func collect(_ raw: String?) {
            guard let raw, let norm = Self.normalizeEndpoint(raw), !seen.contains(norm) else {
                return
            }
            seen.insert(norm)
            allUnique.append(norm)
        }

        collect(state.lastSucceededEndpoint)
        for url in state.customSubscriptions { collect(url) }
        for url in state.knownEndpoints { collect(url) }
        for url in seedEndpoints { collect(url) }

        if ignoreCooldown {
            return allUnique
        }

        let eligible = allUnique.filter {
            !Self.isInCooldown(endpoint: $0, failedAtByEndpoint: state.failedAtByEndpoint, cooldownSeconds: cooldown, now: now)
        }
        if !eligible.isEmpty {
            return eligible
        }

        // All endpoints are cooling down: fall back to retrying oldest failures first so the client never deadlocks.
        return allUnique.sorted { lhs, rhs in
            let lTime = state.failedAtByEndpoint[lhs] ?? 0
            let rTime = state.failedAtByEndpoint[rhs] ?? 0
            if lTime == rTime {
                return lhs < rhs
            }
            return lTime < rTime
        }
    }

    public static func endpointStatuses(
        state: MixLinkConfigPersistentState,
        seedEndpoints: [String],
        now: TimeInterval
    ) -> [MixLinkEndpointStatus] {
        let cooldown = Self.cooldownSeconds(for: state)
        let seedSet = Set(seedEndpoints.compactMap(Self.normalizeEndpoint))
        let subSet = Set(state.customSubscriptions.compactMap(Self.normalizeEndpoint))
        let ordered = Self.buildCandidateQueue(state: state, seedEndpoints: seedEndpoints, now: now, ignoreCooldown: true)
        return ordered.map { url in
            MixLinkEndpointStatus(
                url: url,
                isLastSucceeded: url == state.lastSucceededEndpoint,
                isSeed: seedSet.contains(url),
                isSubscription: subSet.contains(url),
                failedAt: state.failedAtByEndpoint[url],
                cooldownRemainingSeconds: Self.cooldownRemainingSeconds(
                    endpoint: url,
                    failedAtByEndpoint: state.failedAtByEndpoint,
                    cooldownSeconds: cooldown,
                    now: now
                ),
                lastError: state.lastErrorByEndpoint[url]
            )
        }
    }

    // MARK: - Polling & Network Recovery

    public func startNetworkRecoveryMonitor(onRecovered: @escaping () -> Void) {
        self.queue.async { [weak self] in
            guard let self, self.pathMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let isOnline = (path.status == .satisfied)
                if !isOnline {
                    self.wasOffline = true
                } else if self.wasOffline {
                    self.wasOffline = false
                    onRecovered()
                }
            }
            self.pathMonitor = monitor
            monitor.start(queue: self.queue)
        }
    }

    public func isTTLExpired() -> Bool {
        let state = self.store.loadState()
        guard let lastFetchedAt = state.lastFetchedAt else {
            return true
        }
        let ttl = state.cachedPayload?.ttlSeconds ?? MixLinkConfigDefaults.defaultTTLSeconds
        return (self.nowProvider() - lastFetchedAt) >= ttl
    }

    public func fetch(
        forceIgnoreCooldown: Bool = false,
        completion: ((Result<MixLinkConfigFetchResult, MixLinkConfigFetchError>) -> Void)? = nil
    ) {
        self.queue.async { [weak self] in
            guard let self else { return }
            if let completion {
                self.pendingCompletions.append(completion)
            }
            if self.isFetching {
                return
            }
            self.isFetching = true

            var state = self.store.loadState()
            if forceIgnoreCooldown {
                state = self.store.updateState { s in
                    s.failedAtByEndpoint.removeAll()
                    s.lastErrorByEndpoint.removeAll()
                }
            }

            let now = self.nowProvider()
            let seeds = self.seedEndpointsProvider()
            let candidates = Self.buildCandidateQueue(
                state: state,
                seedEndpoints: seeds,
                now: now,
                ignoreCooldown: forceIgnoreCooldown
            )
            let timeout = state.cachedPayload?.requestTimeoutSeconds ?? MixLinkConfigDefaults.defaultRequestTimeoutSeconds

            self.tryNext(
                candidates: candidates,
                index: 0,
                timeout: timeout,
                runFailures: [:]
            )
        }
    }

    private func tryNext(
        candidates: [String],
        index: Int,
        timeout: TimeInterval,
        runFailures: [String: String]
    ) {
        guard index < candidates.count else {
            self.finishFetch(.failure(.allEndpointsFailed(runFailures)))
            return
        }

        let endpoint = candidates[index]
        guard let url = URL(string: endpoint) else {
            var nextFailures = runFailures
            nextFailures[endpoint] = "Invalid URL"
            self.recordFailure(endpoint: endpoint, reason: "Invalid URL")
            self.tryNext(candidates: candidates, index: index + 1, timeout: timeout, runFailures: nextFailures)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        let isLocalhost = (url.host == "127.0.0.1" || url.host == "localhost")
        if scheme != "https" && !(self.allowInsecureLocalhostForTests && scheme == "http" && isLocalhost) {
            let reason = MixLinkConfigFetchError.insecureScheme(endpoint).description
            var nextFailures = runFailures
            nextFailures[endpoint] = reason
            self.recordFailure(endpoint: endpoint, reason: reason)
            self.tryNext(candidates: candidates, index: index + 1, timeout: timeout, runFailures: nextFailures)
            return
        }

        self.transport(url, timeout) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                switch result {
                case let .failure(error):
                    let reason = String(describing: error)
                    var nextFailures = runFailures
                    nextFailures[endpoint] = reason
                    self.recordFailure(endpoint: endpoint, reason: reason)
                    self.tryNext(candidates: candidates, index: index + 1, timeout: timeout, runFailures: nextFailures)

                case let .success(data):
                    let verifier = self.verifierProvider()
                    do {
                        let payload = try verifier.verifyAndDecodeConfig(data)
                        let updatedVersion = self.recordSuccess(endpoint: endpoint, payload: payload)
                        let fetchResult = MixLinkConfigFetchResult(
                            succeededEndpoint: endpoint,
                            payload: payload,
                            updatedVersion: updatedVersion,
                            failedEndpointsInThisRun: runFailures
                        )
                        self.finishFetch(.success(fetchResult))
                    } catch {
                        let reason = String(describing: error)
                        var nextFailures = runFailures
                        nextFailures[endpoint] = reason
                        self.recordFailure(endpoint: endpoint, reason: reason)
                        self.tryNext(candidates: candidates, index: index + 1, timeout: timeout, runFailures: nextFailures)
                    }
                }
            }
        }
    }

    private func recordFailure(endpoint: String, reason: String) {
        let now = self.nowProvider()
        self.store.updateState { state in
            state.failedAtByEndpoint[endpoint] = now
            state.lastErrorByEndpoint[endpoint] = reason
        }
    }

    private func recordSuccess(endpoint: String, payload: MixLinkRemoteConfigPayload) -> Bool {
        let now = self.nowProvider()
        let seeds = self.seedEndpointsProvider()
        var didUpdateVersion = false

        self.store.updateState { state in
            state.lastSucceededEndpoint = endpoint
            state.failedAtByEndpoint.removeValue(forKey: endpoint)
            state.lastErrorByEndpoint.removeValue(forKey: endpoint)
            state.lastFetchedAt = now

            // Update known endpoints from payload while keeping built-in seed endpoints as permanent fallback.
            var merged: [String] = []
            var seen = Set<String>()
            for raw in payload.configEndpoints + [endpoint] + seeds {
                if let norm = Self.normalizeEndpoint(raw), !seen.contains(norm) {
                    seen.insert(norm)
                    merged.append(norm)
                }
            }
            state.knownEndpoints = merged

            let currentVersion = state.cachedPayload?.configVersion ?? 0
            if payload.configVersion >= currentVersion {
                state.cachedPayload = payload
                didUpdateVersion = true
            }
        }
        return didUpdateVersion
    }

    private func finishFetch(_ result: Result<MixLinkConfigFetchResult, MixLinkConfigFetchError>) {
        self.isFetching = false
        let completions = self.pendingCompletions
        self.pendingCompletions.removeAll()
        for completion in completions {
            completion(result)
        }
    }

    // MARK: - Default URLSession Transport

    private static let defaultHTTPTransport: MixLinkHTTPTransport = { url, timeout, completion in
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2.0

        let session = URLSession(configuration: config)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let task = session.dataTask(with: request) { data, response, error in
            defer { session.finishTasksAndInvalidate() }
            if let error {
                completion(.failure(MixLinkConfigFetchError.transportError(error.localizedDescription)))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(MixLinkConfigFetchError.transportError("Non-HTTP response")))
                return
            }
            guard (200 ... 299).contains(http.statusCode) else {
                completion(.failure(MixLinkConfigFetchError.httpStatus(http.statusCode)))
                return
            }
            completion(.success(data ?? Data()))
        }
        task.resume()
    }
}
