import Foundation
import Security

#if KEYCHAIN_HELPER
private enum L10n {
    static func tr(_ zh: String, _ en: String) -> String {
        if let override = ProcessInfo.processInfo.environment["HERMES_APP_LANGUAGE"] {
            return override == "zh-Hans" ? zh : en
        }
        return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true ? zh : en
    }
}
#endif

struct Credentials: Codable, Sendable {
    var sessionToken = ""
    var accessToken = ""
    var refreshToken = ""
    var provider = ""
    var expiresAt: Double = 0
}
struct KeychainError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct CredentialRequest: Codable {
    let operation: String
    let service: String
    var credentials: Credentials? = nil
}
struct CredentialResponse: Codable {
    var credentials: Credentials? = nil
    var error: String? = nil
}
enum Keychain {
    static func load(service: String) throws -> Credentials {
        #if !KEYCHAIN_HELPER
        if let response = try helper(CredentialRequest(operation: "load", service: service)) {
            guard let credentials = response.credentials else { throw KeychainError(message: L10n.tr("凭据组件未返回登录信息", "Credential Helper did not return login credentials")) }
            return credentials
        }
        #endif
        var query = base(service); query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return try decode(status: status, data: result as? Data)
    }
    static func decode(status: OSStatus, data: Data?) throws -> Credentials {
        if status == errSecItemNotFound { return Credentials() }
        guard status == errSecSuccess else {
            throw KeychainError(message: L10n.tr("无法读取 Keychain 登录凭据（\(status)）。请解锁钥匙串并允许 HermesMac 凭据组件访问，然后重新连接；已保存的凭据未被删除。", "Unable to read Keychain login credentials (\(status)). Unlock your Keychain, allow access for the HermesMac Credential Helper, and reconnect; saved credentials were not deleted."))
        }
        guard let data, let value = try? JSONDecoder().decode(Credentials.self, from: data) else {
            throw KeychainError(message: L10n.tr("Keychain 登录凭据格式无效，无法恢复；请重新登录。", "Keychain login credentials are invalid and cannot be recovered; please sign in again."))
        }
        return value
    }
    static func save(_ credentials: Credentials, service: String) throws {
        #if !KEYCHAIN_HELPER
        if try helper(CredentialRequest(operation: "save", service: service, credentials: credentials)) != nil { return }
        #endif
        let data = try JSONEncoder().encode(credentials)
        let query = base(service)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecItemNotFound {
            var insert = query; insert[kSecValueData as String] = data; insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(insert as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(message: L10n.tr("Keychain 保存失败：\(status)", "Failed to save to Keychain: \(status)")) }; return
        }
        guard update == errSecSuccess else { throw KeychainError(message: L10n.tr("Keychain 保存失败：\(update)", "Failed to save to Keychain: \(update)")) }
    }
    #if !KEYCHAIN_HELPER
    private static func helper(_ request: CredentialRequest) throws -> CredentialResponse? {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "HermesCredentialHelper") else {
            // SwiftPM unit tests inject credentials and can use their own test items.
            if ["com.hermes.mac", "com.hermes.mac.dev"].contains(Bundle.main.bundleIdentifier ?? "") {
                throw KeychainError(message: L10n.tr("应用缺少凭据组件，请通过构建脚本重新构建。", "Credential Helper is missing from the app. Rebuild using the build script."))
            }
            return nil
        }
        let process = Process()
        process.executableURL = executable
        var env = ProcessInfo.processInfo.environment
        env["HERMES_APP_LANGUAGE"] = L10n.language.rawValue
        process.environment = env
        let input = Pipe(); let output = Pipe()
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(try JSONEncoder().encode(request))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let response = try? JSONDecoder().decode(CredentialResponse.self, from: data) else {
            throw KeychainError(message: L10n.tr("凭据组件未能完成请求，登录信息仍保存在 Keychain 中。", "Credential Helper failed to complete the request; login credentials remain saved in Keychain."))
        }
        if let error = response.error { throw KeychainError(message: error) }
        guard process.terminationStatus == 0 else { throw KeychainError(message: L10n.tr("凭据组件退出异常", "Credential Helper exited unexpectedly")) }
        return response
    }
    #endif
    private static func base(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.hermes.mac.credentials", kSecAttrAccount as String: service]
    }
}
