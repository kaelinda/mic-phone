import CryptoKit
import Foundation
import Network
import Security

public enum LinkSecurity {
    enum Failure: LocalizedError {
        case keychain(OSStatus), identity
        var errorDescription: String? {
            switch self {
            case .keychain(let status): return "无法读取或保存配对凭据，请检查钥匙串（\(status)）"
            case .identity: return "无法创建此 Mac 的加密连接身份"
            }
        }
    }

    private static func query(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "local.micphone.link.v1", kSecAttrAccount: key]
    }

    public static func loadSecret(_ key: String) throws -> Data? {
        var request = query(key)
        request[kSecReturnData] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw Failure.keychain(status) }
        return data
    }

    public static func saveSecret(_ data: Data, key: String) throws {
        var attributes = query(key)
        attributes[kSecValueData] = data
        #if os(iOS)
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(key) as CFDictionary, [kSecValueData: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    public static func deleteSecret(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }

    static let certificateName = "mic-phone.local"

    static func fingerprint(_ der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    static func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: tls, tcp: tcp)
    }

    /// Pin the exact leaf from the QR code, then check name, purpose and expiry
    /// with a private trust evaluation. No system trust settings are changed.
    static func accepts(_ certificate: SecCertificate, pin: String, at date: Date = Date()) -> Bool {
        guard fingerprint(SecCertificateCopyData(certificate) as Data) == pin else { return false }
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, certificateName as CFString)
        guard SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess, let trust,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    public static func clientParameters(fingerprint: String, onMismatch: @escaping () -> Void) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, peer, complete in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            guard let leaf = chain?.first, accepts(leaf, pin: fingerprint) else {
                DispatchQueue.main.async { onMismatch() }
                complete(false)
                return
            }
            complete(true)
        }, DispatchQueue(label: "MicPhone.verifyTLS"))
        return parameters(tls)
    }
}
