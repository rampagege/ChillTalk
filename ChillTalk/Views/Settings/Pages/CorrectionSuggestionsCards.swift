import SwiftUI

/// 词库 page: words the history scan thinks were misheard, waiting for review.
struct SuggestionsReviewCard: View {
    @EnvironmentObject private var suggestions: SuggestionStore
    @EnvironmentObject private var history: HistoryStore

    var body: some View {
        Card(title: String(localized: "待确认的纠错建议")) {
            ForEach(Array(suggestions.pending.enumerated()), id: \.element.id) { index, suggestion in
                if index > 0 { CardDivider() }
                SuggestionRow(suggestion: suggestion,
                              occurrences: CorrectionSuggestions.occurrences(of: suggestion.wrong, in: history.records))
            }
            CardDivider()
            HStack {
                Spacer()
                Button(String(localized: "全部接受")) { suggestions.acceptAll() }
                    .buttonStyle(BrandButtonStyle(prominent: false))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

private struct SuggestionRow: View {
    let suggestion: CorrectionSuggestion
    let occurrences: Int
    @EnvironmentObject private var suggestions: SuggestionStore

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(suggestion.wrong).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                    TextField("", text: Binding(
                        get: { suggestion.correct },
                        set: { var edited = suggestion; edited.correct = $0; suggestions.update(edited) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
                }
                .font(.system(size: 13, weight: .medium))

                Text(highlightedExample)
                    .font(.system(size: 12))
                    .lineLimit(2)

                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if suggestion.wrongIsWord {
                    Label(String(localized: "「\(suggestion.wrong)」是常用词，自动替换可能误改"),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Brand.warning)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 8) {
                Picker("", selection: Binding(
                    get: { suggestion.action },
                    set: { var edited = suggestion; edited.action = $0; suggestions.update(edited) }
                )) {
                    Text("自动替换").tag(CorrectionSuggestion.Action.autoReplace)
                    Text("只加词库").tag(CorrectionSuggestion.Action.termOnly)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                HStack(spacing: 8) {
                    Button(String(localized: "忽略")) { suggestions.ignore(suggestion) }
                        .buttonStyle(BrandButtonStyle(prominent: false))
                    Button(String(localized: "接受")) { suggestions.accept(suggestion) }
                        .buttonStyle(BrandButtonStyle())
                        .disabled(suggestion.correct.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var highlightedExample: AttributedString {
        var text = AttributedString(CorrectionSuggestions.snippet(suggestion.example, around: suggestion.wrong))
        if let range = text.range(of: suggestion.wrong) {
            text[range].foregroundColor = Brand.warning
            text[range].font = .system(size: 12, weight: .semibold)
        }
        return text
    }

    private var detail: String {
        let count = String(localized: "历史里出现 \(occurrences) 次")
        return suggestion.reason.isEmpty ? count : count + " · " + suggestion.reason
    }
}

/// 词库 page: the automatic scan switch, the model, and the manual scan.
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
