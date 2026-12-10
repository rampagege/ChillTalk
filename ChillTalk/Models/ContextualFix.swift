import Foundation

/// The "按上下文纠正" check for text our polish doesn't rewrite (the provider cleaned it up
/// itself): finds spellings the user's vocabulary says may be misheard (绘画 for 会话, Cloud for
/// Claude), asks the polish model which of them to change, and changes only those. The model
/// answers with numbers, never text, so it can't rewrite anything else.
enum ContextualFix {
    /// One occurrence of a possibly misheard spelling. `number` counts from 1 in text order.
    struct Candidate: Equatable {
        let number: Int
        let range: Range<String.Index>
        let wrong: String
        let term: String
    }

    /// Occurrences of `pairs` in `text`, ignoring case. Longer spellings win where they overlap
    /// (Cloud Code before Cloud). A Latin spelling must be a whole word: Cloud isn't in
    /// Cloudflare or iCloud. Pairs are in priority order; the first wins for a spelling.
    static func candidates(in text: String, pairs: [(wrong: String, term: String)]) -> [Candidate] {
        let ordered = pairs.enumerated()
            .filter { !$0.element.wrong.isEmpty && $0.element.wrong.caseInsensitiveCompare($0.element.term) != .orderedSame }
            .sorted { $0.element.wrong.count != $1.element.wrong.count
                ? $0.element.wrong.count > $1.element.wrong.count : $0.offset < $1.offset }
            .map(\.element)
        var found: [(range: Range<String.Index>, wrong: String, term: String)] = []
        for pair in ordered {
            var searchStart = text.startIndex
            while let range = text.range(of: pair.wrong, options: .caseInsensitive, range: searchStart..<text.endIndex) {
                searchStart = range.upperBound
                guard isWholeWord(range, in: text), !found.contains(where: { $0.range.overlaps(range) }) else { continue }
                found.append((range, String(text[range]), pair.term))
            }
        }
        return found.sorted { $0.range.lowerBound < $1.range.lowerBound }.enumerated().map {
            Candidate(number: $0.offset + 1, range: $0.element.range, wrong: $0.element.wrong, term: $0.element.term)
        }
    }

    /// Latin letters and digits can't continue the match on either side; Chinese has no word
    /// breaks to check.
    private static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        func isWordCharacter(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
        if let first = text[range].first, isWordCharacter(first), range.lowerBound > text.startIndex,
           isWordCharacter(text[text.index(before: range.lowerBound)]) { return false }
        if let last = text[range].last, isWordCharacter(last), range.upperBound < text.endIndex,
           isWordCharacter(text[range.upperBound]) { return false }
        return true
    }

    // MARK: Prompt

    static let systemPrompt = """
    You check a dictated sentence for words the speech recognizer may have misheard. Each \
    marked word [n]…[/n] sounds like a word this person often says, listed below the \
    sentence. Decide from the whole sentence which one they meant.

    - Replace a marked word only when it doesn't fit the sentence and the listed word does.
    - If the marked word makes sense as written, keep it. When unsure, keep it.
    - Judge each mark on its own: the same word can be right in one place and wrong in another.

    Answer with JSON only: {"replace":[the numbers of the marks to replace]}
    """

    static func userMessage(text: String, candidates: [Candidate]) -> String {
        var marked = ""
        var index = text.startIndex
        for candidate in candidates {
            marked += text[index..<candidate.range.lowerBound]
            marked += "[\(candidate.number)]\(text[candidate.range])[/\(candidate.number)]"
            index = candidate.range.upperBound
        }
        marked += text[index...]
        let list = candidates.map { "[\($0.number)] \($0.wrong) → \($0.term)" }
        return "Sentence:\n\(marked)\n\nMarked words:\n" + list.joined(separator: "\n")
    }

    // MARK: Answer

    /// The mark numbers to replace; nil when the answer isn't `{"replace":[…]}`.
    static func parse(_ content: String) -> Set<Int>? {
        guard let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end,
              let data = String(content[start...end]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = json["replace"] as? [Any] else { return nil }
        return Set(items.compactMap { ($0 as? Int) ?? ($0 as? String).flatMap { Int($0) } })
    }

    /// `text` with the chosen candidates replaced by their terms.
    static func apply(_ chosen: Set<Int>, to text: String, candidates: [Candidate]) -> String {
        var result = ""
        var index = text.startIndex
        for candidate in candidates where chosen.contains(candidate.number) {
            result += text[index..<candidate.range.lowerBound] + candidate.term
            index = candidate.range.upperBound
        }
        return result + text[index...]
    }
}
