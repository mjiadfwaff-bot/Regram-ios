import Foundation
import CryptoKit

public enum MixLinkNodeImportOutcome: Equatable {
    case importedNodes([MixLinkNodeConfig])
    case addedSubscription(url: String)
}

public enum MixLinkNodeImportError: Error, Equatable, CustomStringConvertible {
    case unsupportedFormat
    case invalidBase64
    case invalidJSON(String)
    case missingRequiredFields(String)
    case insecureSubscriptionURL(String)
    case signatureFailed(String)

    public var description: String {
        switch self {
        case .unsupportedFormat:
            return "Unsupported MixLink QR / link format"
        case .invalidBase64:
            return "Invalid base64 payload in QR / link"
        case let .invalidJSON(detail):
            return "Invalid JSON in QR / link: \(detail)"
        case let .missingRequiredFields(field):
            return "Missing required field: \(field)"
        case let .insecureSubscriptionURL(url):
            return "Subscription URL must use HTTPS: \(url)"
        case let .signatureFailed(reason):
            return "Signed import verification failed: \(reason)"
        }
    }
}

/// Parses QR codes and `mixlink://` deep links for commercial or self-hosted node onboarding.
///
/// Supported formats:
/// 1. `mixlink://config?url=https://vendor.example.com/u/token/config` (adds signed subscription endpoint)
/// 2. `mixlink://node?data=<base64url(JSON node | [node] | signed envelope)>`
/// 3. `mixlink://node?host=edge.example.com&port=443&dc=2&cluster=vip-hk&name=VIP%20HK&pubkey=<base64url(PEM)>[&api_id=...&api_hash=...&provider=...]`
/// 4. Raw JSON (single `MixLinkNodeConfig`, `[MixLinkNodeConfig]`, or `MixLinkConfigEnvelope`)
public enum MixLinkNodeImportParser {
    public static func canHandle(url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "mixlink" else { return false }
        let host = url.host?.lowercased() ?? ""
        return host == "node" || host == "config" || host == "import"
    }

    public static func parse(
        rawString: String,
        verifier: MixLinkConfigVerifier? = nil
    ) throws -> MixLinkNodeImportOutcome {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MixLinkNodeImportError.unsupportedFormat
        }

        // Case A: Raw JSON or signed envelope scanned from QR
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return try Self.parseJSONData(Data(trimmed.utf8), verifier: verifier)
        }

        // Case B: mixlink:// deep link or https://.../config subscription QR
        guard let url = URL(string: trimmed) else {
            throw MixLinkNodeImportError.unsupportedFormat
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "https" {
            return .addedSubscription(url: url.absoluteString)
        }
        guard scheme == "mixlink" else {
            throw MixLinkNodeImportError.unsupportedFormat
        }

        let action = (url.host ?? "").lowercased()
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = Dictionary(
            (comps?.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let v = item.value else { return nil }
                return (item.name.lowercased(), v)
            },
            uniquingKeysWith: { _, new in new }
        )

        if action == "config" {
            guard let subUrl = queryItems["url"], !subUrl.isEmpty else {
                throw MixLinkNodeImportError.missingRequiredFields("url")
            }
            guard let parsedSub = URL(string: subUrl), parsedSub.scheme?.lowercased() == "https", parsedSub.host != nil else {
                throw MixLinkNodeImportError.insecureSubscriptionURL(subUrl)
            }
            return .addedSubscription(url: parsedSub.absoluteString)
        }

        if action == "node" || action == "import" {
            if let encoded = queryItems["data"], !encoded.isEmpty {
                guard let decoded = Self.decodeBase64OrBase64URL(encoded) else {
                    throw MixLinkNodeImportError.invalidBase64
                }
                return try Self.parseJSONData(decoded, verifier: verifier)
            }
            return try Self.parseQueryNode(queryItems)
        }

        throw MixLinkNodeImportError.unsupportedFormat
    }

    private static func parseJSONData(
        _ data: Data,
        verifier: MixLinkConfigVerifier?
    ) throws -> MixLinkNodeImportOutcome {
        let decoder = JSONDecoder()

        // 1. Signed MixLinkConfigEnvelope
        if let _ = try? decoder.decode(MixLinkConfigEnvelope.self, from: data) {
            guard let verifier else {
                throw MixLinkNodeImportError.signatureFailed("No verifier configured")
            }
            do {
                let payloadData = try verifier.verifyEnvelopeData(data)
                if let remotePayload = try? decoder.decode(MixLinkRemoteConfigPayload.self, from: payloadData), !remotePayload.nodes.isEmpty {
                    let nodes = remotePayload.nodes.map { Self.markImported($0) }
                    return .importedNodes(nodes)
                }
                if let single = try? decoder.decode(MixLinkNodeConfig.self, from: payloadData) {
                    return .importedNodes([Self.markImported(single)])
                }
                if let many = try? decoder.decode([MixLinkNodeConfig].self, from: payloadData), !many.isEmpty {
                    return .importedNodes(many.map { Self.markImported($0) })
                }
                throw MixLinkNodeImportError.invalidJSON("Envelope payload contains no nodes")
            } catch let err as MixLinkConfigVerificationError {
                throw MixLinkNodeImportError.signatureFailed(err.description)
            }
        }

        // 2. Array of MixLinkNodeConfig
        if let nodes = try? decoder.decode([MixLinkNodeConfig].self, from: data), !nodes.isEmpty {
            return .importedNodes(nodes.map { Self.markImported($0) })
        }

        // 3. Single MixLinkNodeConfig
        do {
            let node = try decoder.decode(MixLinkNodeConfig.self, from: data)
            return .importedNodes([Self.markImported(node)])
        } catch {
            throw MixLinkNodeImportError.invalidJSON(String(describing: error))
        }
    }

    private static func parseQueryNode(_ q: [String: String]) throws -> MixLinkNodeImportOutcome {
        guard let host = q["host"]?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            throw MixLinkNodeImportError.missingRequiredFields("host")
        }
        let port = UInt16(q["port"] ?? "") ?? 443
        let dcId = Int(q["dc"] ?? q["dc_id"] ?? "") ?? 2
        let type = MixLinkNodeType(rawValue: (q["type"] ?? "gramsrv").lowercased()) ?? .gramsrv

        var pemKeys: [String] = []
        if let rawPubKey = q["pubkey"], !rawPubKey.isEmpty {
            if rawPubKey.contains("BEGIN RSA PUBLIC KEY") {
                pemKeys.append(rawPubKey)
            } else if let decoded = Self.decodeBase64OrBase64URL(rawPubKey),
                      let pem = String(data: decoded, encoding: .utf8),
                      pem.contains("PUBLIC KEY") {
                pemKeys.append(pem)
            } else {
                throw MixLinkNodeImportError.invalidBase64
            }
        }

        if type == .gramsrv && pemKeys.isEmpty {
            throw MixLinkNodeImportError.missingRequiredFields("pubkey")
        }

        let stableHash = SHA256.hash(data: Data("\(host):\(port):\(dcId)".utf8))
            .prefix(4)
            .map { String(format: "%02x", $0) }
            .joined()
        let nodeId = q["id"] ?? "qr-\(stableHash)"
        let clusterId = (type == .official)
            ? MixLinkConfigDefaults.officialClusterId
            : (q["cluster"] ?? q["cluster_id"] ?? "custom-\(stableHash)")
        let name = q["name"] ?? "\(host):\(port)"
        let apiId = Int32(q["api_id"] ?? "")
        let apiHash = q["api_hash"]
        let provider = q["provider"]
        let region = q["region"]
        let subUrl = q["subscription_url"]

        let commercial: MixLinkNodeCommercialMeta? = (provider != nil || region != nil || subUrl != nil)
            ? MixLinkNodeCommercialMeta(providerName: provider, region: region, subscriptionUrl: subUrl)
            : nil

        let node = MixLinkNodeConfig(
            id: nodeId,
            clusterId: clusterId,
            name: name,
            type: type,
            source: .qrImported,
            enabled: true,
            priority: 10,
            defaultDcId: dcId,
            dcs: type == .gramsrv ? [MixLinkDatacenterEndpoint(dcId: dcId, host: host, port: port)] : [],
            fallbackAllDcsToDefault: true,
            rsaPublicKeysPem: pemKeys,
            apiId: apiId,
            apiHash: apiHash,
            probe: MixLinkNodeProbeConfig(type: "tcp", host: host, port: port),
            commercial: commercial
        )
        return .importedNodes([node])
    }

    private static func markImported(_ node: MixLinkNodeConfig) -> MixLinkNodeConfig {
        var copy = node
        copy.source = .qrImported
        copy.enabled = true
        return copy
    }

    private static func decodeBase64OrBase64URL(_ input: String) -> Data? {
        var s = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 {
            s += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: s)
    }
}
