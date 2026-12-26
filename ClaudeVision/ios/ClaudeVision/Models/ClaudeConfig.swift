import Foundation

/// A language VisionClaude can listen to and speak.
enum SpeechLanguage: String, Codable, CaseIterable, Identifiable {
    case english
    case arabic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .arabic: return "العربية"
        }
    }

    /// Locale for speech recognition, and the preferred one for a voice.
    var localeIdentifier: String {
        switch self {
        case .english: return "en-US"
        case .arabic: return "ar-SA"
        }
    }

    /// Added to each message so Claude answers in the chosen language.
    var replyInstruction: String? {
        switch self {
        case .english: return nil
        case .arabic: return "Reply in Arabic, in Arabic script, unless the user asks for another language."
        }
    }

    /// The language to read `text` aloud in, by which script most of its letters use.
    /// An English voice can't pronounce Arabic script, whatever language is selected.
    static func dominant(in text: String) -> SpeechLanguage {
        var arabic = 0
        var latin = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
                arabic += 1
            case 0x0041...0x024F:
                latin += 1
            default:
                break
            }
        }
        return arabic > latin ? .arabic : .english
    }
}

struct ClaudeConfig: Codable {
    var gatewayHost: String = "MR-DULA-SOLUTIONS.local"
    var gatewayPort: Int = 18790
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""
    // Optional, so settings saved before this existed still load.
    private var savedSpeechLanguage: SpeechLanguage?

    var speechLanguage: SpeechLanguage {
        get { savedSpeechLanguage ?? .english }
        set { savedSpeechLanguage = newValue }
    }

    var baseURL: URL {
        URL(string: "http://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        if !channelToken.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: channelToken)]
        }
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            return ClaudeConfig()
        }
        return config
    }
}
