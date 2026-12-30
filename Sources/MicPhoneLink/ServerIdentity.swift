#if os(macOS)
import CryptoKit
import Foundation
import Network
import Security

public struct ServerIdentity {
    private struct Stored: Codable {
        let privateKey: Data
        let certificate: Data
    }

    public let fingerprint: String
    let certificate: SecCertificate
    private let identity: SecIdentity

    public static func loadOrCreate() throws -> ServerIdentity {
        try loadOrCreate(key: "mac.identity.v1")
    }

    static func loadOrCreate(key: String) throws -> ServerIdentity {
        if let data = try LinkSecurity.loadSecret(key) {
            let saved = try JSONDecoder().decode(Stored.self, from: data)
            let result = try ServerIdentity(saved)
            if LinkSecurity.accepts(result.certificate, pin: result.fingerprint) { return result }
        }
        let saved = try generate()
        let result = try ServerIdentity(saved)
        guard LinkSecurity.accepts(result.certificate, pin: result.fingerprint) else {
            throw LinkSecurity.Failure.identity
        }
        try LinkSecurity.saveSecret(JSONEncoder().encode(saved), key: key)
        return result
    }

    /// In-memory identity for a local integration test.
    public static func ephemeral() throws -> ServerIdentity {
        try ServerIdentity(generate())
    }

    private init(_ stored: Stored) throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        guard let key = SecKeyCreateWithData(stored.privateKey as CFData, attributes as CFDictionary, nil),
              let cert = SecCertificateCreateWithData(nil, stored.certificate as CFData),
              let identity = SecIdentityCreate(nil, cert, key) else { throw LinkSecurity.Failure.identity }
        self.identity = identity
        certificate = cert
        fingerprint = LinkSecurity.fingerprint(stored.certificate)
    }

    public func parameters() throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        guard let local = sec_identity_create(identity) else { throw LinkSecurity.Failure.identity }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        return LinkSecurity.parameters(tls)
    }

    private static func generate() throws -> Stored {
        // Apple's system OpenSSL accepts a PEM key on stdin. The private key
        // never appears on the command line, in logs, or in a temporary file.
        let privateKey = P256.Signing.PrivateKey()
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.environment = [:]
        process.arguments = [
            "req", "-new", "-batch", "-x509", "-sha256", "-days", "365",
            "-key", "/dev/stdin", "-outform", "DER", "-subj", "/CN=\(LinkSecurity.certificateName)",
            "-addext", "basicConstraints=critical,CA:FALSE",
            "-addext", "keyUsage=critical,digitalSignature",
            "-addext", "extendedKeyUsage=serverAuth",
            "-addext", "subjectAltName=DNS:\(LinkSecurity.certificateName)"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(privateKey.pemRepresentation.utf8))
        try input.fileHandleForWriting.close()
        let certificate = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let certificate else { throw LinkSecurity.Failure.identity }
        return Stored(privateKey: privateKey.x963Representation, certificate: certificate)
    }
}
#endif
