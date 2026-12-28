import Foundation
import CryptoKit

public enum MixLinkConfigVerificationError: Error, Equatable, CustomStringConvertible {
    case invalidEnvelopeJSON
    case missingPublicKey(keyId: String)
    case invalidPublicKeyFormat(keyId: String)
    case invalidBase64Payload
    case invalidBase64Signature
    case signatureMismatch
    case invalidPayloadJSON(String)
    case unsupportedSchemaVersion(Int)

    public var description: String {
        switch self {
        case .invalidEnvelopeJSON:
            return "Invalid signed config envelope JSON"
        case let .missingPublicKey(keyId):
            return "No trusted Ed25519 public key configured for key_id=\(keyId)"
        case let .invalidPublicKeyFormat(keyId):
            return "Malformed Ed25519 public key for key_id=\(keyId)"
        case .invalidBase64Payload:
            return "Malformed payload_base64"
        case .invalidBase64Signature:
            return "Malformed signature base64"
        case .signatureMismatch:
            return "Ed25519 signature verification failed"
        case let .invalidPayloadJSON(detail):
            return "Invalid config payload JSON: \(detail)"
        case let .unsupportedSchemaVersion(v):
            return "Unsupported config schema_version=\(v)"
        }
    }
}

public struct MixLinkConfigVerifier {
    public let publicKeysById: [String: String]

    public init(publicKeysById: [String: String]) {
        self.publicKeysById = publicKeysById
    }

    /// Strictly verifies a signed Ed25519 envelope and returns the decoded raw payload bytes.
    public func verifyEnvelopeData(_ data: Data) throws -> Data {
        let envelope: MixLinkConfigEnvelope
        do {
            envelope = try JSONDecoder().decode(MixLinkConfigEnvelope.self, from: data)
        } catch {
            throw MixLinkConfigVerificationError.invalidEnvelopeJSON
        }

        guard let publicKeyBase64 = self.publicKeysById[envelope.keyId], !publicKeyBase64.isEmpty else {
            throw MixLinkConfigVerificationError.missingPublicKey(keyId: envelope.keyId)
        }
        guard let rawKey = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey) else {
            throw MixLinkConfigVerificationError.invalidPublicKeyFormat(keyId: envelope.keyId)
        }
        guard let payloadData = Data(base64Encoded: envelope.payloadBase64) else {
            throw MixLinkConfigVerificationError.invalidBase64Payload
        }
        guard let signatureData = Data(base64Encoded: envelope.signature) else {
            throw MixLinkConfigVerificationError.invalidBase64Signature
        }
        guard publicKey.isValidSignature(signatureData, for: payloadData) else {
            throw MixLinkConfigVerificationError.signatureMismatch
        }
        return payloadData
    }

    /// Strictly verifies and decodes a remote `/config` payload.
    public func verifyAndDecodeConfig(_ data: Data) throws -> MixLinkRemoteConfigPayload {
        let payloadData = try self.verifyEnvelopeData(data)
        let payload: MixLinkRemoteConfigPayload
        do {
            payload = try JSONDecoder().decode(MixLinkRemoteConfigPayload.self, from: payloadData)
        } catch {
            throw MixLinkConfigVerificationError.invalidPayloadJSON(String(describing: error))
        }
        guard payload.schemaVersion >= 1 && payload.schemaVersion <= MixLinkConfigDefaults.maxSupportedSchemaVersion else {
            throw MixLinkConfigVerificationError.unsupportedSchemaVersion(payload.schemaVersion)
        }
        return payload
    }
}
