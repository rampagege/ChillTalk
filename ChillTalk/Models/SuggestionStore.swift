import Combine
import Foundation

/// Correction suggestions from the history: a cheap LLM reads dictations and points out
/// words that were probably misheard; the user accepts them as vocabulary rules or ignores
/// them. Kept in suggestions.json and not synced: each Mac scans its own history.
@MainActor
final class SuggestionStore: ObservableObject {
    static let shared = SuggestionStore()
    /// Automatic scans wait while this many suggestions are unreviewed.
    static let maxPending = 30
    /// A batch that failed this many times in a row is skipped, so it isn't paid for forever.
    static let maxFailures = 3

    /// Oldest first.
    @Published private(set) var pending: [CorrectionSuggestion] = []
    @Published private(set) var isScanning = false
    /// Outcome of the last manual scan, shown under the button.
    @Published private(set) var status: String?

    /// Pairs (`CorrectionSuggestion.key`) never suggested again: ignored, or accepted. An
    /// accepted pair needs it too: "term only" leaves no rule behind, and an edited spelling
    /// leaves a rule for a different pair than the one the model keeps finding.
    private var ignored: Set<String> = []
    private var scanned: Set<UUID> = []
    /// First record of a failing batch → failures in a row. Not saved.
    private var failures: [UUID: Int] = [:]

    private let url: URL
    private let history: HistoryStore
    private let vocabulary: VocabularyStore
    private let settings = SettingsManager.shared

    private struct File: Codable {
        var pending: [CorrectionSuggestion]
        var ignored: [String]
        var scanned: [UUID]
    }

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChillTalk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("suggestions.json")
        // Not default arguments: those are evaluated outside the main actor.
        history = HistoryStore.shared
        vocabulary = VocabularyStore.shared
        if let data = try? Data(contentsOf: url), let file = try? Self.decoder.decode(File.self, from: data) {
            pending = file.pending
            ignored = Set(file.ignored)
            scanned = Set(file.scanned)
        }
    }

    /// Records not scanned yet.
    var unscannedCount: Int {
        CorrectionSuggestions.unscanned(history.records, scanned: scanned).count
    }

    /// Why the chosen model can't scan, or nil when it can.
    var unavailableReason: String? {
        if !history.isHistoryEnabled { return String(localized: "历史记录已关闭") }
        switch settings.getHistoryScanModel() {
        case .polish where settings.getPolishAPIKey().isEmpty:
            return String(localized: "需要先在「文字润色」填写\(settings.getPolishProvider().displayName)密钥")
        case .openAILuna where settings.getOpenAIAPIKey().isEmpty:
            return String(localized: "需要先在「语音识别 → OpenAI」填写密钥")
        default:
            return nil
        }
    }

    // MARK: Scanning

    /// After each dictation: scans one batch once enough unscanned records are waiting.
    /// With 跟润色走 only while polish is on: that's the user's consent to send recognized
    /// text to the polish provider.
    func dictationRecorded() {
        guard settings.scansHistoryAutomatically(), !isScanning, unavailableReason == nil,
              pending.count < Self.maxPending,
              settings.getHistoryScanModel() == .openAILuna || settings.isPolishEnabled(),
              unscannedCount >= CorrectionSuggestions.batchSize else { return }
        scan(manual: false)
    }

    /// 开始扫描: everything not scanned yet, batch by batch.
    func scanAll() {
        guard !isScanning else { return }
        if let reason = unavailableReason {
            status = reason
            return
        }
        scan(manual: true)
    }

    private func scan(manual: Bool) {
        isScanning = true
        status = nil
        scanNext(manual: manual, found: 0)
    }

    private func scanNext(manual: Bool, found: Int) {
        guard let config = configuration(),
              let (batch, context) = CorrectionSuggestions.nextBatch(history.records, scanned: scanned) else {
            finish(manual: manual, found: found, error: nil)
            return
        }
        // Only the user's own terms: a long list of preset pack terms pulls the model into
        // "correcting" ordinary words into them.
        let terms = vocabulary.entries.filter { $0.source != .pack }.suffix(300).map(\.term)
        let user = CorrectionSuggestions.userMessage(batch: batch, context: context, terms: Array(terms))
        HistoryScanClient.complete(config, system: CorrectionSuggestions.systemPrompt, user: user) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch result.map(CorrectionSuggestions.parse) {
                case .success(let findings?):
                    let before = self.pending.count
                    let new = CorrectionSuggestions.suggestions(from: findings, batch: batch, terms: self.termSet(),
                                                                knownRules: self.knownRules(), ignored: self.ignored)
                    self.pending = CorrectionSuggestions.merge(new, into: self.pending)
                    self.failures[batch[0].id] = nil
                    self.markScanned(batch)
                    let total = found + self.pending.count - before
                    if manual {
                        self.scanNext(manual: true, found: total)
                    } else {
                        self.finish(manual: false, found: total, error: nil)
                    }
                case .success(nil):
                    self.failed(batch, manual: manual, found: found, error: HistoryScanClient.ScanError.invalidResponse)
                case .failure(let error):
                    self.failed(batch, manual: manual, found: found, error: error)
                }
            }
        }
    }

    private func failed(_ batch: [DictationRecord], manual: Bool, found: Int, error: Error) {
        print("⚠️ History scan failed: \(error.localizedDescription)")
        let count = (failures[batch[0].id] ?? 0) + 1
        failures[batch[0].id] = count
        if count >= Self.maxFailures { markScanned(batch) }
        finish(manual: manual, found: found, error: error)
    }

    private func finish(manual: Bool, found: Int, error: Error?) {
        isScanning = false
        save()
        guard manual else { return }
        if let error {
            status = String(localized: "扫描失败：\(error.localizedDescription)")
        } else if found > 0 {
            status = String(localized: "找到 \(found) 条新建议")
        } else {
            status = String(localized: "没有发现新的听错的词")
        }
    }

    private func markScanned(_ batch: [DictationRecord]) {
        scanned.formUnion(batch.map(\.id))
        // Forget records that have fallen out of the history.
        scanned.formIntersection(history.records.map(\.id))
        save()
    }

    private func configuration() -> HistoryScanClient.Configuration? {
        switch settings.getHistoryScanModel() {
        case .polish:
            let provider = settings.getPolishProvider()
            let key = settings.getPolishAPIKey()
            guard !key.isEmpty, let url = URL(string: provider.endpoint) else { return nil }
            var config = HistoryScanClient.Configuration(endpoint: url, apiKey: key, model: provider.defaultModel)
            // Qwen hybrid models would otherwise think first, which costs more and takes longer.
            if provider == .dashScope { config.extraBody["enable_thinking"] = false }
            return config
        case .openAILuna:
            let key = settings.getOpenAIAPIKey()
            guard !key.isEmpty, let url = URL(string: HistoryScanModel.openAIEndpoint) else { return nil }
            var config = HistoryScanClient.Configuration(endpoint: url, apiKey: key, model: HistoryScanModel.lunaModel)
            // Telling 拉克 from Lark takes a little reasoning; low keeps it cheap.
            config.extraBody["reasoning_effort"] = "low"
            config.isOpenAIReasoningModel = true
            return config
        }
    }

    private func termSet() -> Set<String> {
        Set(vocabulary.entries.map { $0.term.lowercased() })
    }

    private func knownRules() -> Set<String> {
        Set(vocabulary.entries.flatMap { entry in
            (entry.misrecognitions + (entry.contextualMisrecognitions ?? []))
                .map { CorrectionSuggestion.key(wrong: $0, correct: entry.term) }
        })
    }

    // MARK: Review

    /// Saves an edit to a pending suggestion (its spelling or action).
    func update(_ suggestion: CorrectionSuggestion) {
        guard let index = pending.firstIndex(where: { $0.id == suggestion.id }) else { return }
        pending[index] = suggestion
        save()
    }

    /// Adds it to the vocabulary: with a replacement rule, or as a term only. The user has
    /// confirmed it, so unlike spoken corrections it replaces right away.
    func accept(_ suggestion: CorrectionSuggestion) {
        let term = suggestion.correct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        switch suggestion.action {
        case .autoReplace:
            vocabulary.add(term: term, misrecognitions: [suggestion.wrong], source: .correction)
        case .termOnly:
            vocabulary.add(term: term, misrecognitions: [], contextual: [suggestion.wrong], source: .correction)
        }
        ignored.insert(suggestion.id)
        remove(suggestion)
    }

    /// Accepts every pending suggestion with this action (one group on the page).
    func acceptAll(action: CorrectionSuggestion.Action) {
        for suggestion in pending where suggestion.action == action { accept(suggestion) }
    }

    /// Never suggests this pair again.
    func ignore(_ suggestion: CorrectionSuggestion) {
        ignored.insert(suggestion.id)
        remove(suggestion)
    }

    private func remove(_ suggestion: CorrectionSuggestion) {
        pending.removeAll { $0.id == suggestion.id }
        save()
    }

    // MARK: Persistence

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static let ioQueue = DispatchQueue(label: "com.chilltalk.suggestions.io", qos: .utility)

    private func save() {
        let file = File(pending: pending, ignored: ignored.sorted(), scanned: Array(scanned))
        let url = self.url
        Self.ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            do {
                try encoder.encode(file).write(to: url, options: .atomic)
            } catch {
                print("⚠️ Failed to save suggestions: \(error.localizedDescription)")
            }
        }
    }
}
