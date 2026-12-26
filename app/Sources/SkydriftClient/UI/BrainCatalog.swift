import Foundation
import SkydriftCore

/// A model service the app offers as its brain.
public struct BrainChoice: Identifiable, Equatable, Sendable {
    /// Stored in the settings, and the brain's vendor prefix.
    public let id: String
    public let name: String
    /// Keychain account and environment variable of its key; nil needs none.
    public let keyAccount: String?
    public let defaultModel: String
    /// Where to get a key, or what it needs instead.
    public let hint: String

    /// Follows a fixed script without looking at the screen.
    public var scripted: Bool { id == "fake" }

    /// What the brain is started with, `vendor:model`.
    public func spec(model: String) -> String {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(id):\(m.isEmpty ? defaultModel : m)"
    }
}

public enum BrainCatalog {
    public static let chatGPT = BrainChoice(id: "codex", name: "ChatGPT Plus", keyAccount: nil, defaultModel: "gpt-6.1-terra",
                                            hint: "Uses the plan you already pay for")

    /// Anthropic does not let other apps use a Claude sign-in, so this takes an
    /// API key. Max, Ultra and Team plans include monthly credits for it.
    public static let claude = choice("anthropic", name: "Claude")

    public static let local = BrainChoice(id: "none", name: "Local commands", keyAccount: nil, defaultModel: "",
                                          hint: "Uses local speech and exact commands.")

    /// Everything else: keys, free tiers and demo.
    public static let others: [BrainChoice] = [
        BrainChoice(id: "deepseek", name: "DeepSeek Flash", keyAccount: "DEEPSEEK_API_KEY", defaultModel: "deepseek-flash",
                    hint: "Get a key at platform.deepseek.com"),
        choice("gemini", name: "Gemini"),
        choice("openrouter", name: "OpenRouter"),
        choice("vercel-ai-gateway", name: "Vercel AI Gateway"),
        choice("openai", name: "OpenAI API"),
        claude,
        choice("fake", name: "Demo"),
    ]

    public static let planners = [chatGPT] + others.filter { !$0.scripted }

    public static let all = [local, chatGPT] + others.filter { $0 != local }

    public static func choice(id: String?) -> BrainChoice {
        guard let id else { return local }
        return all.first { $0.id == id } ?? local
    }

    /// Names, defaults and hints that `BrainLaunch` already has.
    private static func choice(_ vendor: String, name: String) -> BrainChoice {
        let p = BrainLaunch.providers.first { $0.vendor == vendor }!
        return BrainChoice(id: vendor, name: name, keyAccount: p.keyAccount, defaultModel: p.defaultModel, hint: p.keyHint)
    }

    /// Every Keychain account handed to a brain this app starts.
    public static let keyAccounts = Array(Set(all.compactMap(\.keyAccount) + DecisionModel.allCases.compactMap(\.keyAccount))).sorted()

    /// Demo would click blindly, so it only ever plans.
    public static func effectiveMode(_ mode: InputMode, brain: BrainChoice) -> InputMode { brain.scripted ? .dryRun : mode }
}

/// Who answers the small questions: is this step safe, which control is meant,
/// was that said to Skydrift. See docs/decision-models.md.
public enum DecisionModel: String, CaseIterable, Identifiable, Sendable {
    case server, builtIn, openAI, subQ

    /// What a fresh install uses. While its server does not answer, the brain
    /// falls back to the built-in rules.
    public static let standard = DecisionModel.server
    public static let defaultServer = "http://127.0.0.1:8000"
    /// Installs and starts a server at `defaultServer`, run in the Skydrift
    /// folder. Once installed, the app starts it by itself (DeciderProcess).
    public static let serverCommand = "make decider"

    /// True when `serverCommand` would bring up the server at this address.
    public static func startsWithCommand(_ server: String) -> Bool {
        guard let here = BrainLaunch.localEndpoint(server), let ours = BrainLaunch.localEndpoint(defaultServer) else { return false }
        return here == ours
    }

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .builtIn: return "Built-in rules (fallback)"
        case .server: return "OpenDecider nano (local)"
        case .openAI: return "OpenAI gpt-6-luna"
        case .subQ: return "SubQ Snap"
        }
    }

    public var keyAccount: String? {
        switch self {
        case .builtIn, .server: return nil
        case .openAI: return "OPENAI_API_KEY"
        case .subQ: return "SUBQ_API_KEY"
        }
    }

    /// The brain's `decider` setting. `server` is used by `.server` only.
    public func spec(server: String) -> String {
        switch self {
        case .builtIn: return "local"
        case .server: return "systemone:" + (Self.serverURL(server) ?? Self.defaultServer)
        case .openAI: return "openai:gpt-6-luna"
        case .subQ: return "subq:subq-snap-1.3"
        }
    }

    /// `text` as an http(s) address, or nil.
    public static func serverURL(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), ["http", "https"].contains(u.scheme?.lowercased()), u.host?.isEmpty == false else { return nil }
        return t
    }

    /// The environment variable the brain reads the setting from.
    public static let variable = "SKYDRIFT_DECIDER"
}
