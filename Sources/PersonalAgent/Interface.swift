import SwiftUI
import Synchronization

enum InterfaceLanguage: String {
    case system, chinese = "zh-Hans", english = "en"

    func resolved(preferred: [String] = Locale.preferredLanguages) -> Self {
        guard self == .system else { return self }
        for language in preferred {
            switch Locale(identifier: language).language.languageCode {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
}

enum Appearance: String {
    case system, light, dark

    var native: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

@Observable
final class Interface {
    static let shared = Interface()

    // SwiftUI observes changes. Export and speech workers also read the language.
    private let choice = Mutex((InterfaceLanguage(rawValue: UserDefaults.standard.string(forKey: "interfaceLanguage") ?? "") ?? .system).resolved())

    var language: InterfaceLanguage {
        get {
            access(keyPath: \.language)
            return choice.withLock { $0 }
        }
        set {
            let resolved = newValue.resolved()
            withMutation(keyPath: \.language) { choice.withLock { $0 = resolved } }
        }
    }

    var locale: Locale { Locale(identifier: language.rawValue) }
}

func ui(_ chinese: String, _ english: String) -> String {
    Interface.shared.language == .chinese ? chinese : english
}

struct InterfacePreferences: View {
    @AppStorage("interfaceLanguage") private var language = InterfaceLanguage.system
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some View {
        Section(ui("界面", "Interface")) {
            Picker(ui("界面语言", "Language"), selection: $language) {
                Text(ui("跟随系统", "System")).tag(InterfaceLanguage.system)
                Text("简体中文").tag(InterfaceLanguage.chinese)
                Text("English").tag(InterfaceLanguage.english)
            }
            .onChange(of: language) { Interface.shared.language = language }
            Picker(ui("外观", "Appearance"), selection: $appearance) {
                Text(ui("跟随系统", "System")).tag(Appearance.system)
                Text(ui("浅色", "Light")).tag(Appearance.light)
                Text(ui("深色", "Dark")).tag(Appearance.dark)
            }
            .onChange(of: appearance) { NSApp.appearance = appearance.native }
        }.pickerStyle(.segmented)
    }
}
