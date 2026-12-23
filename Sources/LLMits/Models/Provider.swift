import SwiftUI

public enum Provider: String, Codable, CaseIterable, Identifiable {
    case anthropic
    case openai
    case antigravity
    /// The shared Grok / Cursor plan. Keeps the raw value "cursor" so existing
    /// accounts, Keychain keys and snapshots stay valid.
    case cursor
    case kimi

    public var id: String { rawValue }

    /// Grok Build was a separate provider ("grok") until it moved to Cursor
    /// accounts. Saved data still has that value, and a single value that fails
    /// to decode would drop the whole saved account list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let provider = Provider(rawValue: raw == "grok" ? "cursor" : raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown provider \(raw)")
        }
        self = provider
    }

    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic (Claude)"
        case .openai: return "OpenAI (Codex / ChatGPT)"
        case .antigravity: return "Antigravity"
        case .cursor: return "Grok / Cursor"
        case .kimi: return "Kimi Code"
        }
    }

    /// Loaded icons are cached — NSImage(contentsOf:) does a disk read + SVG
    /// parse, so it must not run on every render (the Add sheet draws 6 icons
    /// per keystroke).
    private static var iconCache: [Provider: NSImage] = [:]

    @ViewBuilder
    var icon: some View {
        if let nsImage = cachedIcon {

            Image(nsImage: nsImage)
                .resizable()
                .renderingMode(.template)
                .foregroundColor(brandColor)

        } else {
            // Fallback if resource fails
            Image(systemName: "questionmark.app")
                .resizable()
                .foregroundColor(.red)
        }
    }

    private var cachedIcon: NSImage? {
        if let cached = Self.iconCache[self] { return cached }
        guard let url = Bundle.module.url(forResource: rawValue, withExtension: "svg"),
              let nsImage = NSImage(contentsOf: url) else { return nil }
        Self.iconCache[self] = nsImage
        return nsImage
    }

    var brandColor: Color {
        switch self {
        case .anthropic: return Color(red: 0.82, green: 0.55, blue: 0.36)   // warm tan
        case .openai: return Color(red: 0.34, green: 0.76, blue: 0.67)      // teal
        case .antigravity: return Color(red: 0.26, green: 0.52, blue: 0.96) // blue
        case .cursor: return Color(red: 0.60, green: 0.40, blue: 0.90)      // purple
        case .kimi: return Color(red: 0.35, green: 0.34, blue: 0.84)        // indigo (Moonshot)
        }
    }

    var tokenLabel: String {
        switch self {
        case .anthropic: return "Session Token (from claude.ai)"
        case .openai: return "Session Token (from chatgpt.com)"
        case .antigravity: return "Auto-discovered from agy CLI / Antigravity (no token needed)"
        case .cursor: return "Auto-discovered from Grok Build or the Cursor app"
        case .kimi: return "Auto-discovered from ~/.kimi-code/credentials (Kimi Code CLI)"
        }
    }

    /// Whether this provider auto-discovers credentials (no manual token paste)
    var isAutoDiscovered: Bool {
        switch self {
        case .antigravity, .cursor, .kimi: return true
        default: return false
        }
    }
}
