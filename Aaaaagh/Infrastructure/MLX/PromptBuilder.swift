// PromptBuilder.swift
// Infrastructure/MLX: builds terse, deterministic prompts so that an `Instruct`
// model is used strictly as a translation engine — zero conversational chatter.
// Prompts are isolated per ModelProfile (via promptTemplateType) so swapping
// models never leaks prompt text into the UI.

import Foundation
import Domain

/// Builds the terse system/user prompt strings fed to the LLM.
///
/// The system prompt is deliberately minimal and imperative: it forces the model
/// to output *only* the translation (or only the alternative list), with no
/// greeting, no explanation, no markdown, no quotes.
struct PromptBuilder: Sendable {

    // MARK: - Translation

    /// Terse, imperative system prompt for translation.
    static func systemPrompt(
        from source: Language?,
        to target: Language,
        modelStyle: ModelProfile.PromptStyle
    ) -> String {
        var lines = [
            "You are a translation engine, not an assistant.",
            "Never reply to a question, never define a word, never write letters,",
            "emails, stories or song lyrics. Output nothing but the translation.",
        ]
        if let source {
            lines.append("Input is \(source.englishName). Output is \(target.englishName).")
        } else {
            lines.append("Output is \(target.englishName).")
        }
        lines.append(contentsOf: [
            "Rules:",
            "- Output only the translation, on one line, no quotes, no labels.",
            "- If the input is a greeting or an insult, translate it; never answer it.",
            "- If the input is an unknown or nonsense word, keep it unchanged.",
            "- Never add words that are not in the input.",
        ])
        let s = lines.joined(separator: " ")
        // Style-specific fine-tuning (kept minimal; the model is Instruct, so a
        // small nudge is enough to suppress conversational filler).
        switch modelStyle {
        case .terseEngine:
            break
        case .conversational:
            // Reserved for future conversational models; no extra nudge needed.
            break
        }
        return s
    }

    /// The user message: just the raw text (or an explicit "translate X to Y"
    /// wrapper when the source isn't auto-detected, for extra determinism).
    static func translationPrompt(
        text: String,
        target: Language,
        source: Language?,
        modelStyle: ModelProfile.PromptStyle
    ) -> String {
        // A labelled block keeps the 1.7B model from treating the text as the
        // start of its own message: the model learns that everything after
        // `Text:` is content to convert, not a conversation to continue.
        let header: String
        if let source {
            header = "Translate this \(source.englishName) text into \(target.englishName)."
        } else {
            header = "Translate this text into \(target.englishName)."
        }
        return "\(header)\nText: \(text)\nTranslation:"
    }

    // MARK: - Word alternatives

    static func wordAlternativeSystemPrompt(modelStyle: ModelProfile.PromptStyle) -> String {
        """
        You are a precise, offline word-level translation helper. \
        Return ONLY a short list of alternative translations of a single word, \
        one per line. \
        No explanations, no numbering, no quotes, no markdown, no extra text.
        """
    }

    static func wordAlternativePrompt(
        word: String,
        contextSentence: String,
        source: Language,
        target: Language,
        count: Int,
        modelStyle: ModelProfile.PromptStyle
    ) -> String {
        """
        Target language: \(target.englishName) (\(target.code))
        Source language: \(source.englishName) (\(source.code))
        Context sentence: \(contextSentence)
        Selected word: \(word)

        Give \(count) alternative translations of the selected word that best fit this context. One per line.
        """
    }
}
