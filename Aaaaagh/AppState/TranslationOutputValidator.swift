// TranslationOutputValidator.swift
// AppState: heuristics that spot when the model produced something that is not
// a translation (a letter, a dictionary definition, unrelated text, a loop).
// Pure Swift, no MLX, so it can be unit-tested without loading a model.

import Foundation
import Domain

enum TranslationOutputValidator {
    /// Returns a short human-readable reason when the output looks wrong,
    /// or `nil` when the output is plausible enough to present as "Done".
    static func reject(output rawOutput: String, input rawInput: String, target: Language) -> String? {
        let output = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { return "model returned nothing" }

        // 1. Boilerplate the model uses when it decides to *answer* instead of
        //    translate (seen in screenshots: "Dear friend, ... Sincerely, [Your Name]").
        let chatMarkers = [
            "dear ", "sincerely", "your name", "best regards",
            "i hope you", "i am writing to you", "if you could help me",
            "please provide a solution",
        ]
        let lower = output.lowercased()
        if let hit = chatMarkers.first(where: { lower.contains($0) }) {
            return "model wrote a message/email instead of translating (\"\(hit)\")"
        }

        // 2. Dictionary-definition pattern: `"Caquita" is a Spanish word that
        //    means "little girl"`.
        if lower.range(of: "\\bis a \\w+ (word|term|phrase|expression)\\b", options: .regularExpression) != nil
            || lower.contains("that means") || lower.contains("which means") {
            return "model defined the word instead of translating it"
        }

        // 3. Length blow-up. A translation is never several times longer than the
        //    source. Short inputs are the risky case, so the threshold scales.
        let inputCount = max(1, input.count)
        let ratio = Double(output.count) / Double(inputCount)
        if output.count > 24, ratio > 4.0 {
            return "output is \(Int(ratio))× longer than the input"
        }

        // 4. Repetition loop: one token or phrase repeated back-to-back.
        if isLooping(output) {
            return "model looped on the same word"
        }

        // 5. Wrong script for the target (e.g. asked for Chinese, got Latin).
        if let expected = expectedScript(for: target), !containsScript(output, expected) {
            return "output is not in \(target.englishName)"
        }

        return nil
    }

    // MARK: - Helpers

    /// True when a single short token or a 2-word phrase dominates the output.
    private static func isLooping(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { $0.lowercased() }
        guard words.count >= 4 else { return false }

        // Same word repeated at least 4 times and making up most of the output.
        var counts: [String: Int] = [:]
        for w in words { counts[w, default: 0] += 1 }
        if let top = counts.values.max(), top >= 4, Double(top) / Double(words.count) > 0.6 {
            return true
        }

        // Adjacent duplicates dominating the sequence.
        var adjacent = 0
        for i in 1..<words.count where words[i] == words[i - 1] { adjacent += 1 }
        return Double(adjacent) / Double(words.count - 1) > 0.6
    }

    /// A Unicode range we expect to see when the target really uses one.
    private enum Script {
        case cjk, hangul, arabic, cyrillic
    }

    private static func expectedScript(for target: Language) -> Script? {
        switch target.code {
        case "zh-Hans", "zh-Hant", "ja": return .cjk
        case "ko": return .hangul
        case "ar", "he", "fa", "ur": return .arabic
        case "ru", "uk", "bg", "sr", "mk", "be": return .cyrillic
        default: return nil
        }
    }

    private static func containsScript(_ text: String, _ script: Script) -> Bool {
        let ranges: [ClosedRange<UInt32>]
        switch script {
        case .cjk: ranges = [0x3040...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF]
        case .hangul: ranges = [0x1100...0x11FF, 0xAC00...0xD7AF]
        case .arabic: ranges = [0x0600...0x06FF, 0x0750...0x077F]
        case .cyrillic: ranges = [0x0400...0x04FF]
        }
        for scalar in text.unicodeScalars where scalar.value >= 0x80 {
            if ranges.contains(where: { $0.contains(scalar.value) }) { return true }
        }
        return false
    }
}
