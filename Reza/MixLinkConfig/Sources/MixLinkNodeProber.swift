import Foundation
import Network

public final class MixLinkNodeProber {
    private let timeoutSeconds: TimeInterval
    private let queue = DispatchQueue(label: "com.mixlink.node.prober", attributes: .concurrent)

    public init(timeoutSeconds: TimeInterval = 3.0) {
        self.timeoutSeconds = timeoutSeconds
    }

    public func probeAll(
        nodes: [MixLinkNodeConfig],
        completion: @escaping ([String: MixLinkNodeProbeResult]) -> Void
    ) {
        let enabledNodes = nodes.filter { $0.enabled }
        if enabledNodes.isEmpty {
            completion([:])
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var results: [String: MixLinkNodeProbeResult] = [:]

        for node in enabledNodes {
            group.enter()
            self.probe(node: node) { result in
                lock.lock()
                results[node.id] = result
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            completion(results)
        }
    }

    public func probe(
        node: MixLinkNodeConfig,
        completion: @escaping (MixLinkNodeProbeResult) -> Void
    ) {
        guard let target = node.effectiveProbeTarget else {
            completion(MixLinkNodeProbeResult(
                nodeId: node.id,
                reachable: false,
                latencyMs: nil,
                errorDescription: "No probe target",
                measuredAt: Date().timeIntervalSince1970
            ))
            return
        }

        if target.type.lowercased() == "http", let httpUrlString = target.httpUrl, let url = URL(string: httpUrlString) {
            self.probeHTTP(nodeId: node.id, url: url, completion: completion)
        } else if let host = target.host, !host.isEmpty, let port = target.port, port > 0 {
            self.probeTCP(nodeId: node.id, host: host, port: port, completion: completion)
        } else {
            completion(MixLinkNodeProbeResult(
                nodeId: node.id,
                reachable: false,
                latencyMs: nil,
                errorDescription: "Invalid probe target",
                measuredAt: Date().timeIntervalSince1970
            ))
        }
    }

    private func probeTCP(
        nodeId: String,
        host: String,
        port: UInt16,
        completion: @escaping (MixLinkNodeProbeResult) -> Void
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(MixLinkNodeProbeResult(nodeId: nodeId, reachable: false, latencyMs: nil, errorDescription: "Invalid port", measuredAt: Date().timeIntervalSince1970))
            return
        }

        let start = CFAbsoluteTimeGetCurrent()
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let lock = NSLock()
        var finished = false

        func complete(reachable: Bool, error: String?) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            connection.cancel()
            let latencyMs = reachable ? max(1.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0) : nil
            completion(MixLinkNodeProbeResult(
                nodeId: nodeId,
                reachable: reachable,
                latencyMs: latencyMs,
                errorDescription: error,
                measuredAt: Date().timeIntervalSince1970
            ))
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                complete(reachable: true, error: nil)
            case let .failed(err):
                complete(reachable: false, error: err.localizedDescription)
            case .cancelled:
                complete(reachable: false, error: "Cancelled")
            default:
                break
            }
        }

        connection.start(queue: self.queue)
        self.queue.asyncAfter(deadline: .now() + self.timeoutSeconds) {
            complete(reachable: false, error: "Timeout")
        }
    }

    private func probeHTTP(
        nodeId: String,
        url: URL,
        completion: @escaping (MixLinkNodeProbeResult) -> Void
    ) {
        let start = CFAbsoluteTimeGetCurrent()
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = self.timeoutSeconds
        config.timeoutIntervalForResource = self.timeoutSeconds + 1.0
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: self.timeoutSeconds)
        request.httpMethod = "HEAD"

        let task = session.dataTask(with: request) { _, response, error in
            defer { session.finishTasksAndInvalidate() }
            if let error {
                completion(MixLinkNodeProbeResult(nodeId: nodeId, reachable: false, latencyMs: nil, errorDescription: error.localizedDescription, measuredAt: Date().timeIntervalSince1970))
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (200 ... 399).contains(code)
            let latencyMs = ok ? max(1.0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0) : nil
            completion(MixLinkNodeProbeResult(
                nodeId: nodeId,
                reachable: ok,
                latencyMs: latencyMs,
                errorDescription: ok ? nil : "HTTP \(code)",
                measuredAt: Date().timeIntervalSince1970
            ))
        }
        task.resume()
    }

    // MARK: - Pure Auto-Selection Ranking

    /// Selects the optimal node in `auto` mode.
    /// - When `restrictToClusterId` is non-nil (e.g., user is already signed into a cluster),
    ///   selection stays strictly inside that cluster so auto-selection never logs the user out.
    /// - When `restrictToClusterId` is nil (pre-login), considers all enabled nodes and ranks
    ///   reachable nodes by `score = Double(priority) * 10.0 + latencyMs`.
    public static func selectBestNode(
        nodes: [MixLinkNodeConfig],
        probeResults: [String: MixLinkNodeProbeResult],
        restrictToClusterId: String? = nil
    ) -> MixLinkNodeConfig {
        let candidates = nodes.filter { node in
            guard node.enabled else { return false }
            if let clusterId = restrictToClusterId {
                return node.clusterId == clusterId
            }
            return true
        }

        guard !candidates.isEmpty else {
            return nodes.first(where: { $0.type == .official }) ?? .builtinOfficial
        }

        let reachable = candidates.filter { probeResults[$0.id]?.reachable == true }
        if !reachable.isEmpty {
            return reachable.min { lhs, rhs in
                let lLatency = probeResults[lhs.id]?.latencyMs ?? 10_000
                let rLatency = probeResults[rhs.id]?.latencyMs ?? 10_000
                let lScore = Double(lhs.priority) * 10.0 + lLatency
                let rScore = Double(rhs.priority) * 10.0 + rLatency
                if lScore == rScore {
                    return lhs.id < rhs.id
                }
                return lScore < rScore
            } ?? reachable[0]
        }

        // If no probe succeeded yet, prefer official (when unrestricted) or lowest priority value.
        if restrictToClusterId == nil, let official = candidates.first(where: { $0.type == .official }) {
            return official
        }
        return candidates.min { lhs, rhs in
            if lhs.priority == rhs.priority {
                return lhs.id < rhs.id
            }
            return lhs.priority < rhs.priority
        } ?? candidates[0]
    }
}
