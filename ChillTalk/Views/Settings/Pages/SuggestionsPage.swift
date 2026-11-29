import SwiftUI

/// Words the history scan thinks were misheard, grouped by what accepting them does, under
/// the scan settings.
struct SuggestionsPage: View {
    @EnvironmentObject private var suggestions: SuggestionStore

    var body: some View {
        SettingsPageView(title: String(localized: "纠错建议"),
                         subtitle: String(localized: "用大模型从历史里找出可能听错的词，你确认后加进词库。")) {
            HistoryScanCard()
            if suggestions.pending.isEmpty {
                Card {
                    Text("暂时没有纠错建议，扫描后会出现在这里")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
            } else {
                ForEach([CorrectionSuggestion.Action.autoReplace, .termOnly], id: \.self) { action in
                    let items = suggestions.pending.filter { $0.action == action }
                    if !items.isEmpty {
                        SuggestionGroup(action: action, items: items)
                    }
                }
            }
        }
    }
}

private struct SuggestionGroup: View {
    let action: CorrectionSuggestion.Action
    let items: [CorrectionSuggestion]
    @EnvironmentObject private var suggestions: SuggestionStore
    @EnvironmentObject private var history: HistoryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(String(localized: "全部接受")) { suggestions.acceptAll(action: action) }
                    .buttonStyle(BrandButtonStyle(prominent: false))
            }
            .padding(.horizontal, 4)
            Card {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, suggestion in
                    if index > 0 { CardDivider() }
                    SuggestionRow(suggestion: suggestion,
                                  occurrences: CorrectionSuggestions.occurrences(of: suggestion.wrong, in: history.records))
                }
            }
        }
    }

    private var title: String {
        switch action {
        case .autoReplace: return String(localized: "自动替换 · \(items.count)")
        case .termOnly: return String(localized: "按上下文纠正 · \(items.count)")
        }
    }

    private var subtitle: String {
        switch action {
        case .autoReplace: return String(localized: "以后识别出左边的词，会改成右边")
        case .termOnly: return String(localized: "左边是常用词，不直接替换；润色时由大模型看上下文决定改不改")
        }
    }
}

/// `wrong → [correct]  … ✕ ✓`, then the example with the wrong word highlighted. The
/// model's reason is the example's tooltip.
private struct SuggestionRow: View {
    let suggestion: CorrectionSuggestion
    let occurrences: Int
    @EnvironmentObject private var suggestions: SuggestionStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(suggestion.wrong).foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                TextField("", text: Binding(
                    get: { suggestion.correct },
                    set: { var edited = suggestion; edited.correct = $0; suggestions.update(edited) }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
                Spacer(minLength: 8)
                Menu {
                    Button(moveTitle) {
                        var edited = suggestion
                        edited.action = suggestion.action == .autoReplace ? .termOnly : .autoReplace
                        suggestions.update(edited)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                iconButton("xmark", help: String(localized: "忽略"), color: .secondary) {
                    suggestions.ignore(suggestion)
                }
                iconButton("checkmark", help: String(localized: "接受"), color: Brand.mint) {
                    suggestions.accept(suggestion)
                }
                .disabled(suggestion.correct.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .font(.system(size: 13, weight: .medium))

            (Text(highlightedExample) + Text("  ·  " + String(localized: "历史里出现 \(occurrences) 次")).foregroundColor(.secondary))
                .font(.system(size: 12))
                .lineLimit(2)
                .help(suggestion.reason)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var moveTitle: String {
        suggestion.action == .autoReplace ? String(localized: "改为按上下文纠正") : String(localized: "改为自动替换")
    }

    private func iconButton(_ symbol: String, help: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var highlightedExample: AttributedString {
        var text = AttributedString(CorrectionSuggestions.snippet(suggestion.example, around: suggestion.wrong))
        if let range = text.range(of: suggestion.wrong) {
            text[range].foregroundColor = Brand.warning
            text[range].font = .system(size: 12, weight: .semibold)
        }
        return text
    }
}

/// The automatic scan switch, the model, and the manual scan.
struct HistoryScanCard: View {
    @EnvironmentObject private var suggestions: SuggestionStore
    @EnvironmentObject private var model: SettingsModel
    // Read so counts refresh when records are added.
    @EnvironmentObject private var history: HistoryStore

    var body: some View {
        Card(title: String(localized: "从历史找错词")) {
            CardRow(label: String(localized: "自动从历史找错词"),
                    detail: String(localized: "每新增 20 条识别，用大模型找出可能听错的词，交给你确认。待确认的攒到 30 条时暂停"),
                    savedKey: "autoScanHistory") {
                Toggle("", isOn: $model.autoScanHistory)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            CardDivider()
            CardRow(label: String(localized: "扫描模型"), detail: modelDetail, savedKey: "historyScanModel") {
                Picker("", selection: $model.historyScanModel) {
                    Text("跟润色走（\(model.polishProvider.defaultModel)）").tag(HistoryScanModel.polish)
                    Text(verbatim: "OpenAI GPT-6 Luna").tag(HistoryScanModel.openAILuna)
                }
                .labelsHidden()
                .fixedSize()
            }
            CardDivider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary)
                        .font(.system(size: 13, weight: .medium))
                    if let note = suggestions.status ?? suggestions.unavailableReason {
                        Text(note)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                if suggestions.isScanning {
                    ProgressView().controlSize(.small)
                }
                Button(suggestions.isScanning ? String(localized: "正在扫描…") : String(localized: "开始扫描")) {
                    suggestions.scanAll()
                }
                .buttonStyle(BrandButtonStyle(prominent: false))
                .disabled(suggestions.isScanning || suggestions.unavailableReason != nil || suggestions.unscannedCount == 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var summary: String {
        let count = suggestions.unscannedCount
        return count == 0 ? String(localized: "历史都扫描过了") : String(localized: "还有 \(count) 条记录没扫描")
    }

    private var modelDetail: String {
        switch model.historyScanModel {
        case .polish:
            // In the real-history test Qwen flash got about 45% wrong, GPT-6 Luna about 15%.
            return model.polishProvider == .dashScope
                ? String(localized: "用「文字润色」的密钥。润色关闭时不自动扫描。GPT-6 Luna 找得更准、误报更少")
                : String(localized: "用「文字润色」的密钥。润色关闭时不自动扫描")
        case .openAILuna:
            return String(localized: "用「语音识别 → OpenAI」的密钥。历史里的文字会发给 OpenAI（服务在美国）")
        }
    }
}
