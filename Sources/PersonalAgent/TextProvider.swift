import Foundation
import Security

enum TextProvider: String {
    case bedrock = "Amazon Bedrock"
    case openAI = "OpenAI"

    static var selected: Self {
        TextProvider(rawValue: UserDefaults.standard.string(forKey: "textProvider") ?? "") ?? .bedrock
    }
}

enum OpenAIKey {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.skymore.PersonalAgent",
        kSecAttrAccount as String: "OpenAI"
    ]

    static func read() throws -> String {
        var query = item
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { throw CloudError.missingKey }
        guard status == errSecSuccess, let data = value as? Data,
              let key = String(data: data, encoding: .utf8) else { throw CloudError.keychain }
        return key
    }

    static func save(_ key: String) async throws {
        let data = Data(key.utf8)
        var attributes = item
        attributes[kSecValueData as String] = data
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw CloudError.keychain }
    }

    static func remove() async throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudError.keychain }
    }
}
