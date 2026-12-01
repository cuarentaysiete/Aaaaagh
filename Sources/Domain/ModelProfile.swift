// ModelProfile.swift
// Domain: a configurable description of a local MLX model.
// Nothing here hardcodes paths or prompt strings inside the UI layer.
// All members are `public` so the `Aaaaagh` target can use them.

import Foundation

/// A fully self-describing local model. The engine loads `localDirectoryURL`
/// lazily and applies sampling limits / prompt style from here.
public struct ModelProfile: Identifiable, Equatable, Codable, Sendable {

    // MARK: - PromptStyle (nested)

    /// The prompt-building strategy used by a profile. Nesting it inside
    /// `ModelProfile` keeps it a domain concept; a top-level `PromptStyle`
    /// typealias below lets both `PromptStyle` and `ModelProfile.PromptStyle`
    /// work interchangeably.
    public enum PromptStyle: String, Codable, CaseIterable, Sendable {
        /// Terse, deterministic, non-conversational translation prompts (the correct
        /// choice for `Instruct` models used strictly as a translation engine).
        case terseEngine
        /// A looser, more conversational chat-style prompt (reserved for future models).
        case conversational
    }

    // MARK: - Stored properties

    /// Stable identifier, e.g. `"eurolm-1.7b-instruct-4bit"`.
    public var id: String
    public var displayName: String
    /// Absolute or app-relative URL to the folder containing config.json,
    /// tokenizer files and .safetensors weights.
    public var localDirectoryURL: URL
    public var promptStyle: PromptStyle
    /// Max tokens of context the model supports (from config.json max_position_embeddings).
    public var contextWindow: Int
    /// Practical character budget for user input, derived from `contextWindow`.
    public var maxInputCharacters: Int
    /// Hard cap on generated tokens per translation (safety, on top of EOS).
    public var maxOutputTokens: Int
    /// Sampling temperature (low for deterministic translation).
    public var samplingTemperature: Double
    /// Nucleus sampling threshold.
    public var topP: Double
    /// Extra stop-token IDs (in addition to the model's built-in EOS).
    public var stopTokenIDs: Set<Int>
    /// Languages this model can actually translate to/from. `nil` means
    /// "assume any". EuroLLM-1.7B was fine-tuned on ~23 European languages
    /// only; feeding it CJK makes it loop or hallucinate, so the engine must
    /// refuse rather than run the model.
    public var supportedLanguageCodes: Set<String>?
    /// Seconds of inactivity after which the engine should release the model.
    public var idleUnloadSeconds: Int

    public init(
        id: String,
        displayName: String,
        localDirectoryURL: URL,
        promptStyle: PromptStyle = .terseEngine,
        contextWindow: Int,
        maxInputCharacters: Int,
        maxOutputTokens: Int = 512,
        samplingTemperature: Double = 0.3,
        topP: Double = 0.9,
        stopTokenIDs: Set<Int> = [],
        supportedLanguageCodes: Set<String>? = nil,
        idleUnloadSeconds: Int = 120
    ) {
        self.id = id
        self.displayName = displayName
        self.localDirectoryURL = localDirectoryURL
        self.promptStyle = promptStyle
        self.contextWindow = contextWindow
        self.maxInputCharacters = maxInputCharacters
        self.maxOutputTokens = maxOutputTokens
        self.samplingTemperature = samplingTemperature
        self.topP = topP
        self.stopTokenIDs = stopTokenIDs
        self.supportedLanguageCodes = supportedLanguageCodes
        self.idleUnloadSeconds = idleUnloadSeconds
    }

    /// True when the model can handle this language. Unknown languages are
    /// allowed only when the profile declares no restriction.
    public func supports(_ language: Language) -> Bool {
        guard let allowed = supportedLanguageCodes else { return true }
        return allowed.contains(language.code)
    }

    /// Languages a profile can handle, filtered from the domain list (UI use).
    public func supportedLanguages(from all: [Language]) -> [Language] {
        guard let allowed = supportedLanguageCodes else { return all }
        return all.filter { allowed.contains($0.code) }
    }
}

// MARK: - Convenience typealias

/// Top-level alias so both `PromptStyle` and `ModelProfile.PromptStyle` resolve.
public typealias PromptStyle = ModelProfile.PromptStyle

extension ModelProfile {
    /// The default profile for the bundled EuroLLM 1.7B Instruct (4-bit) model.
    ///
    /// `contextWindow` = 4096 (from the model's config.json). `maxInputCharacters`
    /// = 3000 (safe budget with headroom for prompt + output, CJK-safe). EOS for
    /// this model is token id 4 (`</s>`), which MLX also honors from the model's
    /// own generation config; listed here as a belt-and-braces stop set.
    public static func defaultEuroLLM(bundledModelsRoot: URL) -> ModelProfile {
        let dir = bundledModelsRoot
            .appendingPathComponent("EuroLLM-1.7B-Instruct-4bit", isDirectory: true)
        return ModelProfile(
            id: "eurolm-1.7b-instruct-4bit",
            displayName: "EuroLLM 1.7B (4-bit)",
            localDirectoryURL: dir,
            promptStyle: .terseEngine,
            contextWindow: 4096,
            maxInputCharacters: 3000,
            maxOutputTokens: 512,
            samplingTemperature: 0.0,
            topP: 1.0,
            stopTokenIDs: [4],
            // EuroLLM's translation fine-tune covers European languages only.
            supportedLanguageCodes: Set(Language.europeanLanguages.map { $0.code }),
            idleUnloadSeconds: 120
        )
    }

    /// Compute a safe input-character budget from a token context window.
    public static func practicalCharacterBudget(
        maxContextTokens: Int,
        reservedPromptTokens: Int = 512,
        outputShare: Double = 0.4,
        charsPerToken: Double = 1.4
    ) -> Int {
        let availableForInput = max(0, maxContextTokens - reservedPromptTokens)
        let inputTokens = Int(Double(availableForInput) * (1.0 - outputShare))
        let chars = Int(Double(inputTokens) * charsPerToken)
        return max(0, chars)
    }
}
