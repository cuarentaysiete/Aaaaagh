// TranslatorViewModel.swift
// AppState: orchestrates input/output state, streaming, swap, word alternatives,
// character limits, idle model unload, and model registry integration.
//
// Aligned with the Domain + Infrastructure API:
//   - ModelRegistryStore (profile, isActiveModelValid, bundledModelsRoot)
//   - MLXTranslationEngine (translate(_:) -> AsyncThrowingStream<String> of *delta*
//     chunks; wordAlternatives(_:) -> [String]; load(); unload())
//   - TranslationRequest / WordAlternativeRequest (sourceLanguageOption, word, etc.)

import Foundation
import Combine
import AppKit
import Domain

@MainActor
final class TranslatorViewModel: ObservableObject {

    // MARK: - Published state

    @Published var inputText: String = "" {
        didSet {
            // Enforce the max input length (hard limit): trim if over.
            if inputText.count > maxInputCharacters {
                inputText = String(inputText.prefix(maxInputCharacters))
            }
            guard inputText != oldValue else { return }
            scheduleRedetect(); invalidateIdleTimer()
            // Real-time translation: debounce 500ms after the user stops typing.
            scheduleAutoTranslate()
        }
    }
    @Published var outputText: String = "" {
        didSet { outputCopied = false }
    }

    @Published var sourceLanguageOption: SourceLanguageOption = .auto
    @Published var targetLanguage: Language = .defaultLanguage

    @Published var detectedLanguage: Language?
    @Published var detectionIsUncertain: Bool = true

    @Published private(set) var isTranslating: Bool = false
    @Published private(set) var isLoadingAlternatives: Bool = false

    @Published var selectedOutputWord: String?
    @Published var wordAlternatives: [String] = []

    @Published var inputCopied: Bool = false
    @Published var outputCopied: Bool = false

    @Published var statusMessage: String = "Ready"

    // MARK: - Collaborators

    let modelStore: ModelRegistryStore
    private let engine: MLXTranslationEngine
    private let detector: LanguageDetectionService
    private var cancellables = Set<AnyCancellable>()

    // Cancellation handles.
    private var translationTask: Task<Void, Never>?
    private var alternativesTask: Task<Void, Never>?
    private var autoTranslateTask: Task<Void, Never>?

    // Idle unload.
    private var idleWorkItem: DispatchWorkItem?
    private let idleInterval: TimeInterval

    // Copy badge auto-dismiss.
    private var copyBadgeWorkItem: DispatchWorkItem?

    // MARK: - Init

    init(
        modelStore: ModelRegistryStore,
        engine: MLXTranslationEngine,
        detector: LanguageDetectionService = LanguageDetectionService()
    ) {
        self.modelStore = modelStore
        self.engine = engine
        self.detector = detector
        self.idleInterval = TimeInterval(modelStore.profile.idleUnloadSeconds)

        // React to model changes (validity flips, profile changes).
        modelStore.$profile
            .removeDuplicates()
            .sink { [weak self] _ in self?.handleActiveModelChanged() }
            .store(in: &cancellables)

        modelStore.$isActiveModelValid
            .removeDuplicates()
            .sink { [weak self] valid in
                self?.statusMessage = valid ? "Model ready (loads on demand)" : "No valid model"
            }
            .store(in: &cancellables)

        handleActiveModelChanged()
    }

    // MARK: - Derived state

    var maxInputCharacters: Int { modelStore.profile.maxInputCharacters }
    var isModelValid: Bool { modelStore.isActiveModelValid }
    var isModelLoaded: Bool { engine.isLoaded }
    var panesDisabled: Bool { !isModelValid }
    
    /// True if the target language is outside the active model's supported set.
    var targetLanguageWarning: String? {
        let profile = modelStore.profile
        if !profile.supports(targetLanguage) {
            return "⚠️ \(profile.displayName) doesn't support \(targetLanguage.englishName)"
        }
        return nil
    }

    /// The effective source language (resolving `.auto` with detection).
    var effectiveSourceLanguage: SourceLanguageOption {
        switch sourceLanguageOption {
        case .auto:
            if let d = detectedLanguage, !detectionIsUncertain { return .language(d) }
            return .auto
        case .language:
            return sourceLanguageOption
        }
    }

    // MARK: - Detection

    private func scheduleRedetect() {
        Task { @MainActor in
            guard sourceLanguageOption == .auto else {
                detectedLanguage = nil
                detectionIsUncertain = false
                return
            }
            let result = detector.detect(inputText)
            detectedLanguage = result.language
            detectionIsUncertain = result.isUncertain
        }
    }

    // MARK: - Language change handlers (auto-retranslate)

    /// Called when the source language changes. Retrigger auto-detection and
    /// retranslate if there's input.
    func sourceLanguageChanged() {
        scheduleRedetect()
        scheduleAutoTranslate()
    }

    /// Called when the target language changes. Retranslate if there's input.
    func targetLanguageChanged() {
        scheduleAutoTranslate()
    }

    // MARK: - Real-time translation (debounced)

    /// Debounce: 500ms after the user stops typing, trigger a translation.
    private func scheduleAutoTranslate() {
        autoTranslateTask?.cancel()
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            // If the input is empty, clear the output.
            outputText = ""
            statusMessage = "Ready"
            return
        }
        autoTranslateTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000) // 500ms
            guard !Task.isCancelled else { return }
            translate()
        }
    }

    // MARK: - Translation (streaming, incremental chunks)

    func translate() {
        guard !panesDisabled else {
            statusMessage = "No valid model. Open Model Settings."
            return
        }
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            statusMessage = "Nothing to translate."
            return
        }

        // If source and target are the same, don't translate (no sense).
        let effectiveSource: Language?
        switch sourceLanguageOption {
        case .auto:
            effectiveSource = detectedLanguage
        case .language(let l):
            effectiveSource = l
        }
        if let src = effectiveSource, src.code == targetLanguage.code {
            outputText = inputText
            statusMessage = "Same language"
            return
        }

        cancelTranslation()
        cancelAlternatives()

        let request = TranslationRequest(
            text: inputText,
            sourceLanguage: sourceLanguageOption,
            targetLanguage: targetLanguage
        )

        outputText = ""
        isTranslating = true
        statusMessage = "Translating…"
        invalidateIdleTimer()

        // Ensure the model is loaded before streaming.
        let detectedSource = (sourceLanguageOption == .auto)
            ? detectedLanguage
            : { if case .language(let l) = sourceLanguageOption { return l } else { return nil } }()

        translationTask = Task { @MainActor [weak self, engine] in
            guard let self else { return }
            var chunkCount = 0
            do {
                // Load on demand (no-op if already loaded).
                try await engine.load()
                let stream = engine.translate(request, sourceLanguage: detectedSource)
                for try await chunk in stream {
                    // Engine yields *delta* chunks; append incrementally.
                    chunkCount += 1
                    self.outputText += chunk
                    self.invalidateIdleTimer()
                }
                self.isTranslating = false
                if chunkCount == 0 {
                    self.statusMessage = "No output from model (0 chunks). Check model + prompt."
                } else if let reason = TranslationOutputValidator.reject(
                    output: self.outputText,
                    input: text,
                    target: request.targetLanguage
                ) {
                    // The model wrote something that is plainly not a translation
                    // (a letter, a definition, unrelated text). Show it but flag it,
                    // rather than presenting it as a clean result.
                    self.statusMessage = "Suspicious output: \(reason)"
                } else {
                    self.statusMessage = "Done"
                }
            } catch is CancellationError {
                self.isTranslating = false
                self.statusMessage = "Cancelled"
            } catch {
                self.isTranslating = false
                self.statusMessage = "Error: \(error.localizedDescription)"
            }
        }
    }

    func cancelTranslation() {
        autoTranslateTask?.cancel()
        autoTranslateTask = nil
        translationTask?.cancel()
        translationTask = nil
        isTranslating = false
    }

    // MARK: - Swap

    func swap() {
        cancelTranslation()
        cancelAlternatives()
        
        // Swap the text.
        let newInput = outputText
        outputText = ""
        inputText = newInput
        
        // Swap the languages.
        let previousSource = sourceLanguageOption
        let previousTarget = targetLanguage
        
        // The new source is the old target (always a concrete language).
        sourceLanguageOption = .language(previousTarget)
        
        // The new target is the old source (if it was a concrete language, use it;
        // if it was auto, use the detected language or fall back to default).
        switch previousSource {
        case .language(let l):
            targetLanguage = l
        case .auto:
            if let d = detectedLanguage, !detectionIsUncertain {
                targetLanguage = d
            } else {
                targetLanguage = Language.defaultLanguage
            }
        }
        
        statusMessage = "Swapped"
        invalidateIdleTimer()
        scheduleRedetect()
        scheduleAutoTranslate()
    }

    func clearInput() {
        cancelTranslation()
        cancelAlternatives()
        inputText = ""
        outputText = ""
        detectedLanguage = nil
        detectionIsUncertain = true
        selectedOutputWord = nil
        wordAlternatives = []
    }

    // MARK: - Copy

    func copyInput() {
        guard !inputText.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(inputText, forType: .string)
        flashInputCopied()
    }

    func copyOutput() {
        guard !outputText.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(outputText, forType: .string)
        flashOutputCopied()
    }

    private func flashInputCopied() {
        inputCopied = true
        copyBadgeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.inputCopied = false }
        copyBadgeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func flashOutputCopied() {
        outputCopied = true
        copyBadgeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.outputCopied = false }
        copyBadgeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    // MARK: - Word alternatives

    func requestAlternativesForWord(_ word: String, contextSentence: String) {
        guard !panesDisabled else { return }
        guard !word.isEmpty else { return }
        cancelAlternatives()

        selectedOutputWord = word
        isLoadingAlternatives = true
        statusMessage = "Looking up alternatives…"

        let sourceLang: Language
        switch effectiveSourceLanguage {
        case .auto: sourceLang = detectedLanguage ?? targetLanguage
        case .language(let l): sourceLang = l
        }

        let request = WordAlternativeRequest(
            selectedWord: word,
            contextSentence: contextSentence,
            sourceLanguage: sourceLang,
            targetLanguage: targetLanguage
        )

        alternativesTask = Task { @MainActor [weak self, engine] in
            guard let self else { return }
            do {
                try await engine.load()
                let alts = try await engine.wordAlternatives(request)
                if self.selectedOutputWord == word {
                    self.wordAlternatives = alts
                }
                self.isLoadingAlternatives = false
                self.statusMessage = "Ready"
            } catch is CancellationError {
                self.isLoadingAlternatives = false
            } catch {
                self.isLoadingAlternatives = false
                self.statusMessage = "Alternatives unavailable"
            }
        }
    }

    func replaceSelectedWord(with alternative: String) {
        guard let word = selectedOutputWord, !word.isEmpty else { return }
        var text = outputText
        
        // Find all occurrences of the word (whole-word match).
        var ranges: [Range<String.Index>] = []
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            // Check if it's a whole word (not part of a larger word).
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let beforeChar = text[text.index(before: range.lowerBound)]
                beforeOK = !beforeChar.isLetter && !beforeChar.isNumber
            }
            
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let afterChar = text[text.index(range.upperBound, offsetBy: 1)]
                afterOK = !afterChar.isLetter && !afterChar.isNumber
            }
            
            if beforeOK && afterOK {
                ranges.append(range)
            }
            searchRange = range.upperBound..<text.endIndex
        }
        
        // Replace the first whole-word occurrence.
        if let range = ranges.first {
            text.replaceSubrange(range, with: alternative)
        }
        
        outputText = text
        selectedOutputWord = nil
        wordAlternatives = []
    }

    func cancelAlternatives() {
        alternativesTask?.cancel()
        alternativesTask = nil
        isLoadingAlternatives = false
    }

    // MARK: - Model change handling

    private func handleActiveModelChanged() {
        cancelTranslation()
        cancelAlternatives()
        // Rebuild the engine against the (possibly new) model directory.
        let dir = modelStore.profile.localDirectoryURL
        let profile = modelStore.profile
        // The engine is created at VM init; on model change we update it in place.
        engine.update(profile: profile, modelDirectory: dir)
        statusMessage = isModelValid ? "Model ready (loads on demand)" : "No valid model"
        invalidateIdleTimer()
    }

    // MARK: - Idle unload

    func invalidateIdleTimer() {
        idleWorkItem?.cancel()
        guard isModelValid else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.engine.unload()
                self?.statusMessage = "Model unloaded (idle)"
            }
        }
        idleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + idleInterval, execute: item)
    }
}
