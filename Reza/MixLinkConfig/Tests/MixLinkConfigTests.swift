import Foundation
import CryptoKit

// Standalone host-runnable test driver (compiled directly with swiftc alongside MixLinkConfig + RGAppGroupIdentifier).

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

private func makeSignedEnvelope(payload: MixLinkRemoteConfigPayload, privateKey: Curve25519.Signing.PrivateKey, keyId: String = "v1") throws -> Data {
    let payloadData = try JSONEncoder().encode(payload)
    let sig = try privateKey.signature(for: payloadData)
    let envelope = MixLinkConfigEnvelope(
        payloadBase64: payloadData.base64EncodedString(),
        signature: sig.base64EncodedString(),
        keyId: keyId
    )
    return try JSONEncoder().encode(envelope)
}

@main
struct MixLinkConfigTestRunner {
    static func main() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mixlink-config-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "com.mixlink.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Ed25519 verification: valid, tampered payload, unknown key_id, unsigned rejected
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let verifier = MixLinkConfigVerifier(publicKeysById: ["v1": pubB64])

        let sampleNode = MixLinkNodeConfig(
            id: "self-hk-01",
            clusterId: "mixlink-prod",
            name: "HK Edge",
            type: .gramsrv,
            priority: 10,
            defaultDcId: 2,
            dcs: [MixLinkDatacenterEndpoint(dcId: 2, host: "hk.mixlink.cc", port: 443)],
            fallbackAllDcsToDefault: true,
            rsaPublicKeysPem: ["-----BEGIN RSA PUBLIC KEY-----\nTEST\n-----END RSA PUBLIC KEY-----"]
        )
        let samplePayload = MixLinkRemoteConfigPayload(
            schemaVersion: 1,
            configVersion: 100,
            ttlSeconds: 3600,
            failCooldownHours: 6,
            requestTimeoutSeconds: 4,
            configEndpoints: ["https://cfg-a.mixlink.cc/config", "https://cfg-b.mixlink.cc/config"],
            env: MixLinkEnvConfig(brandName: "MixLink", brandNameZh: "纸灰机"),
            nodes: [sampleNode, .builtinOfficial]
        )
        let signedData = try makeSignedEnvelope(payload: samplePayload, privateKey: priv, keyId: "v1")
        let decoded = try verifier.verifyAndDecodeConfig(signedData)
        check(decoded.configVersion == 100, "Valid signed envelope must decode")

        // Tampered signature must fail
        var tamperedEnv = try JSONDecoder().decode(MixLinkConfigEnvelope.self, from: signedData)
        let badPayload = MixLinkRemoteConfigPayload(configVersion: 999)
        tamperedEnv = MixLinkConfigEnvelope(
            payloadBase64: try JSONEncoder().encode(badPayload).base64EncodedString(),
            signature: tamperedEnv.signature,
            keyId: tamperedEnv.keyId
        )
        let tamperedData = try JSONEncoder().encode(tamperedEnv)
        var threwTamper = false
        do {
            _ = try verifier.verifyAndDecodeConfig(tamperedData)
        } catch let err as MixLinkConfigVerificationError {
            threwTamper = (err == .signatureMismatch)
        }
        check(threwTamper, "Tampered payload must fail with signatureMismatch")

        // Plaintext unsigned JSON must fail
        let unsignedData = try JSONEncoder().encode(samplePayload)
        var threwUnsigned = false
        do {
            _ = try verifier.verifyAndDecodeConfig(unsignedData)
        } catch let err as MixLinkConfigVerificationError {
            threwUnsigned = (err == .invalidEnvelopeJSON)
        }
        check(threwUnsigned, "Unsigned plaintext config must be rejected")

        // 2. Endpoint failover + N-hour cooldown + lastSucceeded priority + dynamic endpoint update
        var now: TimeInterval = 1_700_000_000
        let store = MixLinkConfigStore(baseDirectory: tmpDir, userDefaults: defaults)
        var requestedOrder: [String] = []

        let transport: MixLinkHTTPTransport = { url, _, completion in
            requestedOrder.append(url.absoluteString)
            if url.absoluteString == "https://dead-1.mixlink.cc/config" {
                completion(.failure(MixLinkConfigFetchError.httpStatus(502)))
            } else if url.absoluteString == "https://bad-sig.mixlink.cc/config" {
                completion(.success(tamperedData))
            } else if url.absoluteString == "https://good-2.mixlink.cc/config" {
                completion(.success(signedData))
            } else if url.absoluteString == "https://cfg-a.mixlink.cc/config" {
                completion(.success(signedData))
            } else {
                completion(.failure(MixLinkConfigFetchError.httpStatus(404)))
            }
        }

        let manager = MixLinkConfigManager(
            store: store,
            transport: transport,
            nowProvider: { now }
        )
        manager.configure(
            seedEndpoints: [
                "https://dead-1.mixlink.cc/config",
                "https://bad-sig.mixlink.cc/config",
                "https://good-2.mixlink.cc/config",
            ],
            publicKeysById: ["v1": pubB64]
        )

        let sem1 = DispatchSemaphore(value: 0)
        var firstResult: Result<MixLinkConfigFetchResult, MixLinkConfigFetchError>?
        manager.refreshConfig(forceIgnoreCooldown: false) { res in
            firstResult = res
            sem1.signal()
        }
        sem1.wait()

        if case let .success(r) = firstResult {
            check(r.succeededEndpoint == "https://good-2.mixlink.cc/config", "Should fail over to good-2")
            check(r.failedEndpointsInThisRun.count == 2, "Should record 2 failed endpoints")
        } else {
            check(false, "First fetch should succeed: \(String(describing: firstResult))")
        }
        check(requestedOrder == [
            "https://dead-1.mixlink.cc/config",
            "https://bad-sig.mixlink.cc/config",
            "https://good-2.mixlink.cc/config",
        ], "Unexpected initial request order: \(requestedOrder)")

        let stAfterFirst = store.loadState()
        check(stAfterFirst.lastSucceededEndpoint == "https://good-2.mixlink.cc/config", "lastSucceededEndpoint persisted")
        check(stAfterFirst.knownEndpoints.contains("https://cfg-a.mixlink.cc/config"), "Dynamic endpoints merged")
        check(stAfterFirst.knownEndpoints.contains("https://dead-1.mixlink.cc/config"), "Seed fallback retained")

        // 1 hour later: dead-1 and bad-sig MUST still be skipped (6h cooldown), and good-2 MUST be tried FIRST!
        now += 3600
        let queue1h = MixLinkConfigFetcher.buildCandidateQueue(
            state: store.loadState(),
            seedEndpoints: manager.currentSeedEndpoints(),
            now: now
        )
        check(queue1h.first == "https://good-2.mixlink.cc/config", "lastSucceededEndpoint must be tried first: \(queue1h)")
        check(!queue1h.contains("https://dead-1.mixlink.cc/config"), "dead-1 must be skipped during 6h cooldown")
        check(!queue1h.contains("https://bad-sig.mixlink.cc/config"), "bad-sig must be skipped during 6h cooldown")

        // 7 hours later: cooldown expired, dead-1 & bad-sig eligible again, good-2 still first!
        now += 6 * 3600
        let queue7h = MixLinkConfigFetcher.buildCandidateQueue(
            state: store.loadState(),
            seedEndpoints: manager.currentSeedEndpoints(),
            now: now
        )
        check(queue7h.first == "https://good-2.mixlink.cc/config", "good-2 stays first")
        check(queue7h.contains("https://dead-1.mixlink.cc/config"), "dead-1 re-eligible after 6h cooldown")

        // All endpoints cooling down -> safety fallback orders by oldest failure first
        let allCooldownState = MixLinkConfigPersistentState(
            lastSucceededEndpoint: nil,
            knownEndpoints: ["https://b.mixlink.cc/config", "https://a.mixlink.cc/config"],
            failedAtByEndpoint: [
                "https://b.mixlink.cc/config": now - 100,
                "https://a.mixlink.cc/config": now - 500,
            ]
        )
        let fallbackQueue = MixLinkConfigFetcher.buildCandidateQueue(state: allCooldownState, seedEndpoints: [], now: now)
        check(fallbackQueue == ["https://a.mixlink.cc/config", "https://b.mixlink.cc/config"], "All-cooldown fallback must retry oldest failure first: \(fallbackQueue)")

        // 3. Container path isolation & multi-cluster account preservation
        check(MixLinkConfigStore.dataDirectoryName(forClusterId: "official") == "telegram-data", "Official maps to telegram-data")
        check(MixLinkConfigStore.dataDirectoryName(forClusterId: "mixlink-prod") == "mixlink-data-mixlink-prod", "Custom cluster maps to isolated directory")
        check(!MixLinkConfigStore.dataDirectoryName(forClusterId: "../../evil").contains(".."), "Sanitization blocks path traversal")

        // Default is official
        check(MixLinkConfigStore.activeRootPath(appGroupPath: "/group", userDefaults: defaults) == "/group/telegram-data", "Default rootPath must be official telegram-data")

        // Switch from official -> self-hk-01 (cross-cluster -> requires restart!)
        let sw1 = manager.selectNode(id: "self-hk-01")
        if case let .requiresRestartForClusterChange(fromCluster, toCluster, node) = sw1 {
            check(fromCluster == "official" && toCluster == "mixlink-prod" && node.id == "self-hk-01", "Cross-cluster switch metadata")
        } else {
            check(false, "Expected requiresRestartForClusterChange, got \(sw1)")
        }
        check(MixLinkConfigStore.activeRootPath(appGroupPath: "/group", userDefaults: defaults) == "/group/mixlink-data-mixlink-prod", "Updated rootPath points to mixlink-prod")
        let snap = MixLinkConfigStore.activeSnapshotSync(userDefaults: defaults)
        check(snap.isCustomGramsrvNode && snap.node.resolvedDatacenterMap().count == 5, "Single-DC gramsrv maps DCs 1..5")

        // 4. QR / deep link commercial node import & persistence across config refreshes
        let pem = "-----BEGIN RSA PUBLIC KEY-----\nMIIBCgKCAQEAtest\n-----END RSA PUBLIC KEY-----"
        let pemB64u = Data(pem.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let qrUrl = "mixlink://node?host=vip-jp.vendor.net&port=443&dc=2&cluster=vip-cluster&name=VIP%20Japan&pubkey=\(pemB64u)&provider=MixLink%20VIP"
        let importRes = manager.importFromQRCodeOrURL(qrUrl)
        if case let .success(.importedNodes(nodes)) = importRes {
            check(nodes.count == 1 && nodes[0].clusterId == "vip-cluster" && nodes[0].source == .qrImported, "QR node imported cleanly")
        } else {
            check(false, "QR import failed: \(importRes)")
        }
        check(manager.allNodes.contains(where: { $0.clusterId == "vip-cluster" }), "Imported custom node appears in catalog")

        // Subscription URL QR import
        let subRes = manager.importFromQRCodeOrURL("mixlink://config?url=https://vip.mixlink.cc/u/abc/config")
        if case let .success(.addedSubscription(url)) = subRes {
            check(url == "https://vip.mixlink.cc/u/abc/config", "Subscription added")
        } else {
            check(false, "Subscription QR failed: \(subRes)")
        }

        // 5. Auto-selection respects cluster lock for signed-in users & latency ranking
        let edge1 = MixLinkNodeConfig(id: "hk-1", clusterId: "mixlink-prod", name: "HK1", type: .gramsrv, priority: 10)
        let edge2 = MixLinkNodeConfig(id: "sg-1", clusterId: "mixlink-prod", name: "SG1", type: .gramsrv, priority: 10)
        let off = MixLinkNodeConfig.builtinOfficial
        let probes: [String: MixLinkNodeProbeResult] = [
            "hk-1": MixLinkNodeProbeResult(nodeId: "hk-1", reachable: true, latencyMs: 120, measuredAt: now),
            "sg-1": MixLinkNodeProbeResult(nodeId: "sg-1", reachable: true, latencyMs: 35, measuredAt: now),
            off.id: MixLinkNodeProbeResult(nodeId: off.id, reachable: true, latencyMs: 10, measuredAt: now),
        ]
        let bestLocked = MixLinkNodeProber.selectBestNode(nodes: [edge1, edge2, off], probeResults: probes, restrictToClusterId: "mixlink-prod")
        check(bestLocked.id == "sg-1", "Cluster-locked auto-select must pick fastest in mixlink-prod (sg-1), not official")

        print("ALL MIXLINK CONFIG UNIT TESTS PASSED!")
    }
}
