import Foundation
import Security

enum TextProvider: String {
    case bedrock = "Amazon Bedrock"
    case openAI = "OpenAI"

    static var selected: Self {
        TextProvider(rawValue: UserDefaults.standard.string(forKey: "textProvider") ?? "") ?? .bedrock
    }
}

enum SpeechProvider: String {
    case transcribe = "Amazon Transcribe"
    case assemblyAI = "AssemblyAI"

    static var selected: Self {
        SpeechProvider(rawValue: UserDefaults.standard.string(forKey: "speechProvider") ?? "") ?? .transcribe
    }
}

enum ServiceKey: String {
    case openAI = "OpenAI"
    case assemblyAI = "AssemblyAI"

    private var item: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.skymore.PersonalAgent",
        kSecAttrAccount as String: rawValue
    ] }

    func read() throws -> String {
        var query = item
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { throw CloudError.missingKey(self) }
        guard status == errSecSuccess, let data = value as? Data,
              let key = String(data: data, encoding: .utf8) else { throw CloudError.keychain(self) }
        return key
    }

    func save(_ key: String) async throws {
        let data = Data(key.utf8)
        var attributes = item
        attributes[kSecValueData as String] = data
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw CloudError.keychain(self) }
    }

    func remove() async throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudError.keychain(self) }
    }
}
