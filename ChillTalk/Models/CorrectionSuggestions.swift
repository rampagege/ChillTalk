import Foundation

/// A word the history scan (see SuggestionStore) thinks was misheard, waiting for the user
/// to accept it as a vocabulary rule or ignore it.
struct CorrectionSuggestion: Codable, Identifiable, Equatable {
    enum Action: String, Codable {
        /// Add a rule that replaces `wrong` with `correct`.
        case autoReplace
        /// `wrong` is an ordinary word: add `correct` as a hot word and let polish fix `wrong`
        /// when the sentence is about it, but never replace it. (The name predates polish
        /// fixing it; it's stored in suggestions.json.)
        case termOnly
    }

    /// `key(wrong:correct:)` of the pair as found; stays put while `correct` is edited.
    let id: String
    let wrong: String
    /// What it should have been; the user may edit it before accepting.
    var correct: String
    var action: Action
    /// The model's one-line reason, in the user's language.
    let reason: String
    /// `wrong` is itself an ordinary word (绘画), so replacing it everywhere could change
    /// text the user meant.
    let wrongIsWord: Bool
    /// The sentence it came from, copied so the row still shows if the record is deleted.
    let example: String
    var recordIDs: [UUID]
    let foundAt: Date

    init(wrong: String, correct: String, reason: String, wrongIsWord: Bool, example: String,
         recordIDs: [UUID], foundAt: Date) {
        id = Self.key(wrong: wrong, correct: correct)
        self.wrong = wrong
        self.correct = correct
        action = wrongIsWord ? .termOnly : .autoReplace
        self.reason = reason
        self.wrongIsWord = wrongIsWord
        self.example = example
        self.recordIDs = recordIDs
        self.foundAt = foundAt
    }

    /// Identifies a pair across scans and in the ignore list, ignoring case.
    static func key(wrong: String, correct: String) -> String {
        wrong.lowercased() + "→" + correct.lowercased()
    }

    /// Whether accepting this one already fixes `other`: a shorter pair inside it that gives
    /// the same result (绘画 → 会话 covers 绘画详情 → 会话详情).
    func covers(_ other: CorrectionSuggestion) -> Bool {
        id != other.id && other.wrong.count > wrong.count && other.wrong.contains(wrong)
            && other.wrong.replacingOccurrences(of: wrong, with: correct) == other.correct
    }
}

/// The pure parts of the history scan: which records to send, the prompt, and turning the
/// model's answer into suggestions.
enum CorrectionSuggestions {
    static let batchSize = 20
    /// Records said just before a batch, sent so the model knows what the user was talking about.
    static let contextSize = 5
    /// Shorter texts ("好的") have nothing to mishear.
    static let minTextLength = 4
    /// Same as VocabularyStore.minReplaceLength: shorter rules are never applied.
    static let minWrongLength = 2

    /// Worth scanning: not corrected by hand (the user already said what it should be) and
    /// long enough. The caller passes only this Mac's records.
    static func isEligible(_ record: DictationRecord) -> Bool {
        record.correctedText == nil && record.finalText.count >= minTextLength
    }

    /// Eligible records not scanned yet, in the order given.
    static func unscanned(_ records: [DictationRecord], scanned: Set<UUID>) -> [DictationRecord] {
        records.filter { isEligible($0) && !scanned.contains($0.id) }
    }

    /// The newest `batchSize` unscanned records and the `contextSize` records said just
    /// before them, both oldest first. `records` is newest first, as HistoryStore keeps it.
    static func nextBatch(_ records: [DictationRecord], scanned: Set<UUID>)
        -> (batch: [DictationRecord], context: [DictationRecord])? {
        let batch = Array(unscanned(records, scanned: scanned).prefix(batchSize))
        guard let oldest = batch.last else { return nil }
        let context = records.filter { $0.date < oldest.date }.prefix(contextSize)
        return (batch.reversed(), context.reversed())
    }

    // MARK: Prompt

    static let systemPrompt = """
    You review one person's dictation history, written by speech recognition, and find words \
    the recognizer misheard: a name, product, technical term or English word written as a \
    similar-sounding wrong word or a transliteration. For example 拉克 for "Lark" in a sentence \
    about 飞书, or 绘画 for 会话 in a sentence about chat sessions. Judge from the surrounding \
    sentences, and the terms this person is known to use, what they most likely said.

    The person reviews every suggestion by hand, so a wrong one costs more than a missed \
    one. Most records have no mistakes; an empty list is a good answer.

    Rules:
    - Report a word only when it sounds like the correct one and the sentence clearly needs \
    the correct one. If you can't name a single likely word, leave it out.
    - Leave alone: names, abbreviations and codenames you don't recognize (they are probably \
    real), words that make sense as written, translations (电报 for Telegram), style, \
    grammar, punctuation and filler words.
    - Never rewrite a phrase, turn number words into digits, swap one real name for another, \
    or spell a Chinese word in pinyin.
    - Don't pick a name for its sound alone: the record or its neighbors must point to it.
    - "wrong": copied exactly from the record, only the misheard word (at most 12 characters).
    - "correct": what the person most likely said, written the way they would write it \
    (English words stay in English, with their usual capitalization).
    - "wrongIsWord": true when "wrong" is itself an ordinary word or name people really use \
    (绘画), false when it means nothing here (拉克).
    - "reason": one short sentence, at most 20 words, in the language of the record. Don't \
    think aloud; if you have doubts, leave the item out.
    - Records under "Context" are for reference only; never report words from them.

    Answer with JSON only:
    {"suggestions":[{"record":1,"wrong":"…","correct":"…","wrongIsWord":false,"reason":"…"}]}
    """

    static func userMessage(batch: [DictationRecord], context: [DictationRecord], terms: [String]) -> String {
        var lines: [String] = []
        if !terms.isEmpty {
            lines.append("Known terms: " + terms.joined(separator: ", "))
            lines.append("")
        }
        if !context.isEmpty {
            lines.append("Context (do not report):")
            lines += context.map { "- " + oneLine($0.finalText) }
            lines.append("")
        }
        lines.append("Records:")
        for (index, record) in batch.enumerated() {
            lines.append("[\(index + 1)] " + oneLine(record.finalText))
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: Answer

    /// One item of the model's answer, before checking. `record` counts from 1.
    struct Finding: Equatable {
        var record: Int
        var wrong: String
        var correct: String
        var wrongIsWord: Bool
        var reason: String
    }

    /// Nil when the answer isn't the JSON asked for (a ```json fence is fine, and so is a bare
    /// array of items, which Qwen sometimes sends). Items with a missing or mistyped field are
    /// dropped; the rest are kept.
    static func parse(_ content: String) -> [Finding]? {
        guard let start = content.firstIndex(where: { $0 == "{" || $0 == "[" }),
              let end = content.lastIndex(of: content[start] == "{" ? "}" : "]"), start < end,
              let data = String(content[start...end]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let items = (json as? [String: Any])?["suggestions"] as? [[String: Any]] ?? json as? [[String: Any]]
        else { return nil }
        return items.compactMap { item in
            guard let record = item["record"] as? Int, let wrong = item["wrong"] as? String,
                  let correct = item["correct"] as? String else { return nil }
            return Finding(record: record, wrong: wrong, correct: correct,
                           wrongIsWord: item["wrongIsWord"] as? Bool ?? false,
                           reason: item["reason"] as? String ?? "")
        }
    }

    /// Turns findings into suggestions, dropping what doesn't hold up:
    /// - the record must exist and contain `wrong` (in the inserted or the raw text);
    /// - lengths a vocabulary rule can use; not a case-only or empty change;
    /// - no hedging ("家谱/族谱", a comment instead of a word);
    /// - `wrong` isn't a vocabulary term, and the pair isn't a rule already or ignored.
    /// `terms` is lowercased; `knownRules` and `ignored` hold `CorrectionSuggestion.key`s.
    static func suggestions(from findings: [Finding], batch: [DictationRecord], terms: Set<String>,
                            knownRules: Set<String>, ignored: Set<String>, now: Date = Date()) -> [CorrectionSuggestion] {
        var result: [CorrectionSuggestion] = []
        for finding in findings {
            let wrong = finding.wrong.trimmingCharacters(in: .whitespacesAndNewlines)
            let correct = finding.correct.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = CorrectionSuggestion.key(wrong: wrong, correct: correct)
            guard batch.indices.contains(finding.record - 1),
                  (minWrongLength...CorrectionDiff.maxWrongLength).contains(wrong.count),
                  !correct.isEmpty, correct.count <= CorrectionDiff.maxCorrectLength,
                  wrong.lowercased() != correct.lowercased(),
                  !isHedged(wrong), !isHedged(correct),
                  !terms.contains(wrong.lowercased()), !knownRules.contains(key), !ignored.contains(key) else { continue }
            let record = batch[finding.record - 1]
            let example: String
            if record.finalText.contains(wrong) {
                example = record.finalText
            } else if record.rawText.contains(wrong) {
                example = record.rawText
            } else {
                continue  // the model made it up
            }
            let suggestion = CorrectionSuggestion(wrong: wrong, correct: correct,
                                                  reason: finding.reason.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  wrongIsWord: finding.wrongIsWord, example: example,
                                                  recordIDs: [record.id], foundAt: now)
            result = merge([suggestion], into: result)
        }
        return result
    }

    /// A spelling a rule can't use: Chinese punctuation (a phrase or a comment, not a word),
    /// or alternatives like 家谱/族谱 (a slash is fine in CI/CD).
    static func isHedged(_ text: String) -> Bool {
        let hasChinese = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return text.contains(where: { "，。、；：！？（）".contains($0) }) || (hasChinese && text.contains("/"))
    }

    /// Adds new suggestions to the pending ones. The same pair again only adds its records,
    /// so the user's edits to a pending suggestion survive later scans.
    static func merge(_ new: [CorrectionSuggestion], into pending: [CorrectionSuggestion]) -> [CorrectionSuggestion] {
        var result = pending
        for suggestion in new {
            if let index = result.firstIndex(where: { $0.id == suggestion.id || $0.covers(suggestion) }) {
                for id in suggestion.recordIDs where !result[index].recordIDs.contains(id) {
                    result[index].recordIDs.append(id)
                }
            } else {
                // 绘画 → 会话 makes a pending 绘画详情 → 会话详情 redundant.
                var merged = suggestion
                for covered in result where suggestion.covers(covered) {
                    for id in covered.recordIDs where !merged.recordIDs.contains(id) {
                        merged.recordIDs.append(id)
                    }
                }
                result.removeAll { suggestion.covers($0) }
                result.append(merged)
            }
        }
        return result
    }

    /// Records containing `wrong`, for "历史里出现 N 次".
    static func occurrences(of wrong: String, in records: [DictationRecord]) -> Int {
        records.filter { $0.finalText.contains(wrong) || $0.rawText.contains(wrong) }.count
    }

    /// Up to `radius` characters either side of the first `word`, with "…" where cut.
    static func snippet(_ text: String, around word: String, radius: Int = 18) -> String {
        guard let range = text.range(of: word) else { return String(text.prefix(radius * 2)) }
        let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        return (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
    }
}
