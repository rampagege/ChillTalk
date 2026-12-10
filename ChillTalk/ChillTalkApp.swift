import SwiftUI
import Combine

@main
struct ChillTalkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarExtraContent()
                .environmentObject(appDelegate.appState)
        } label: {
            Image(nsImage: MenuBarIcon.image(for: appDelegate.appState.recordingState,
                                             updateWaiting: AppUpdater.shared.pendingVersion != nil))
        }
    }
}

struct MenuBarExtraContent: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("hotkeyPreset") private var hotkeyPresetRaw = HotkeyPreset.defaultPreset.rawValue
    @ObservedObject private var updater = AppUpdater.shared
    @ObservedObject private var suggestions = SuggestionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if updater.pendingVersion != nil || !suggestions.pending.isEmpty {
                if let version = updater.pendingVersion {
                    Button("更新到 \(version)...") {
                        updater.checkForUpdates()
                    }
                }
                if !suggestions.pending.isEmpty {
                    Button("\(suggestions.pending.count) 条纠错建议...") {
                        SettingsWindowController.shared.show(page: .suggestions)
                    }
                }
                Divider()
            }

            Text("状态: \(appState.recordingState.displayName)")
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

            Text("快捷键: \((HotkeyPreset(rawValue: hotkeyPresetRaw) ?? .defaultPreset).displayName)")
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

            Divider()

            Button("复制上次结果") {
                if let text = appState.lastTranscript {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            .disabled(appState.lastTranscript == nil)

            Button("设置...") {
                SettingsWindowController.shared.show()
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("历史记录...") {
                SettingsWindowController.shared.show(page: .history)
            }

            Button("权限...") {
                SettingsWindowController.shared.show(page: .permissions)
            }

            Button("检查更新...") {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)

            Divider()

            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.vertical, 4)
    }
}

/// Owns the dictation pipeline:
/// idle → recording (audio streams to ASR) → processing (final ASR, polish, paste) → idle.
///
/// Every dictation gets a fresh `dictationID`; async callbacks from a cancelled or older
/// dictation compare their captured ID and drop themselves.
class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let appState = AppState()
    private var hotkeyManager: HotkeyManager!
    private let audioCapture = AudioCapture()
    private let textInserter = TextInserter()
    private let recordingLimits = RecordingLimits()
    private let recordingFeedback = RecordingFeedback()
    private var cancellables = Set<AnyCancellable>()

    private var dictationID = UUID()
    private var asrSession: ASRSession?
    /// Polish or correction request in flight, so Esc can stop it.
    private var llmRequest: LLMPolish?
    /// Frontmost app when recording stopped; text is only pasted if it's still frontmost.
    private var targetAppPID: pid_t?
    /// Recorded in history once the final text is ready.
    private var currentRawText = ""
    private var currentAudioSeconds: TimeInterval = 0
    private var currentProvider: ASRProviderType = .dashScope
    /// The recognition service already returned cleaned-up text for the current dictation.
    private var currentPolishedByASR = false
    private var currentMode: RecognitionMode = .realtime
    /// The current dictation corrects the last insertion instead of inserting new text.
    private var isCorrecting = false
    private var errorResetWork: DispatchWorkItem?

    /// The most recent text this app typed, so the correction hotkey can replace it.
    private struct LastInsertion {
        var text: String
        let target: TextInserter.Target
        /// History record the text came from; corrections are saved onto it.
        let historyID: UUID?
        /// Nothing was typed or clicked in another app since, so the caret should still sit
        /// right after the text.
        var isUntouched = true
    }
    private var lastInsertion: LastInsertion?

    override init() {
        super.init()
        // Nested ObservableObject changes don't propagate on their own; forward them so the
        // menu bar icon (read through appDelegate.appState) updates.
        appState.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Starts the updater; the icon shows a dot while an update waits.
        MainActor.assumeIsolated {
            AppUpdater.shared.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        terminateOtherInstances()
        recordingFeedback.appDidLaunch()
        recordingFeedback.onStartChime = { [audioCapture] seconds in
            audioCapture.silenceInput(for: seconds)
        }
        MainActor.assumeIsolated {
            SettingsWindowController.shared.configure(appState: appState)
            SyncService.shared.start()
        }

        audioCapture.onAudioLevel = { [recordingLimits = self.recordingLimits] level in
            RecordingHUDController.shared.updateAudioLevel(level)
            recordingLimits.add(level: level)
        }
        recordingLimits.onCountdown = { seconds in
            RecordingHUDController.shared.secondsLeft = seconds
        }
        recordingLimits.onLimit = { [weak self] reason in
            self?.handleRecordingLimit(reason)
        }
        audioCapture.onError = { [weak self] error in
            guard let self = self, self.appState.recordingState == .recording else { return }
            self.cancelDictation()
            self.showError(String(localized: "录音中断：\(error.localizedDescription)"))
        }

        hotkeyManager = HotkeyManager()
        hotkeyManager.onHotkeyPressed = { [weak self] action in
            self?.handleHotkey(action)
        }
        hotkeyManager.onEscapePressed = { [weak self] in
            self?.handleEscape()
        }
        hotkeyManager.onUserInput = { [weak self] in
            // The paste and Backspaces this app sends are tagged and don't count.
            self?.lastInsertion?.isUntouched = false
        }

        PermissionManager.shared.checkAllPermissions()

        registerHotkey()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHotkeyConfigChanged),
            name: .hotkeyConfigChanged,
            object: nil
        )
        // Another Mac may have changed the hotkey.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHotkeyConfigChanged),
            name: .settingsSyncedFromCloud,
            object: nil
        )

        appState.$recordingState
            .sink { [weak self] state in
                self?.updateHUD(state: state)
                self?.recordingFeedback.update(isRecording: state == .recording)
                // Esc cancels only while there's something to cancel, and then stays with us.
                self?.hotkeyManager.capturesEscape = state == .recording || state == .processing
            }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        recordingFeedback.appWillTerminate()
    }

    /// Two running copies (e.g. an old build left behind when Xcode relaunches) would both
    /// react to the hotkey and paste every dictation twice. The newest launch wins.
    private func terminateOtherInstances() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else { return }
        print("⚠️ Quitting \(others.count) older ChillTalk instance(s)")
        others.forEach { $0.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        }
    }

    private func registerHotkey() {
        let settings = SettingsManager.shared
        let preset = settings.getHotkeyPreset()
        if !hotkeyManager.register(preset.config, for: .dictate) {
            showError(String(localized: "快捷键 \(preset.displayName) 注册失败，可能已被其他应用占用，请在设置中换一个。"))
        }
        if let correction = settings.getCorrectionHotkeyPreset(), correction != preset {
            if !hotkeyManager.register(correction.config, for: .correct) {
                showError(String(localized: "快捷键 \(correction.displayName) 注册失败，可能已被其他应用占用，请在设置中换一个。"))
            }
        } else {
            hotkeyManager.unregister(.correct)
        }
    }

    @objc private func handleHotkeyConfigChanged() {
        registerHotkey()
    }

    private func updateHUD(state: RecordingState) {
        switch state {
        case .idle:
            RecordingHUDController.shared.hide()
        case .recording, .processing:
            RecordingHUDController.shared.show(state: state)
        case .error:
            RecordingHUDController.shared.flash(appState.lastError ?? String(localized: "出错了"), isError: true)
        }
    }

    // MARK: - Hotkey handling

    private func handleHotkey(_ action: HotkeyManager.Action) {
        switch appState.recordingState {
        case .idle, .error:
            if action == .correct {
                startCorrection()
            } else {
                startRecording(correcting: false)
            }
        case .recording:
            stopRecording()
        case .processing:
            // Don't start a new dictation over one that hasn't been inserted yet.
            print("⏳ Still processing, hotkey ignored (Esc cancels)")
        }
    }

    /// A recording nobody seems to be using ended on its own (see `RecordingLimits`).
    private func handleRecordingLimit(_ reason: RecordingLimits.Reason) {
        guard appState.recordingState == .recording else { return }
        switch reason {
        case .noSpeech:
            cancelDictation()
            appState.recordingState = .idle
            RecordingHUDController.shared.flash(String(localized: "没听到说话，已取消录音"), isError: false)
        case .silence:
            stopRecording(notice: String(localized: "1 分钟没有说话，已自动结束录音"))
        case .maxDuration:
            stopRecording(notice: String(localized: "已达到最长录音时间，已自动结束"))
        }
    }

    private func handleEscape() {
        switch appState.recordingState {
        case .recording, .processing:
            cancelDictation()
            appState.recordingState = .idle
            RecordingHUDController.shared.flash(String(localized: "已取消"), isError: false, duration: 1.0)
        case .idle, .error:
            break
        }
    }

    // MARK: - Pipeline

    private func startCorrection() {
        guard lastInsertion != nil else {
            RecordingHUDController.shared.flash(String(localized: "还没有可以纠正的上一句"), isError: false)
            return
        }
        let settings = SettingsManager.shared
        guard !settings.getPolishAPIKey().isEmpty else {
            showError(String(localized: "纠正上一句需要 \(settings.getPolishProvider().displayName) 密钥，请先在「文字润色」里配置"))
            return
        }
        startRecording(correcting: true)
    }

    private func startRecording(correcting: Bool) {
        guard PermissionManager.shared.hasMicrophonePermission() else {
            PermissionManager.shared.checkMicrophonePermission()
            showError(String(localized: "需要麦克风权限"))
            return
        }

        let settings = SettingsManager.shared
        let provider = settings.getASRProvider()
        let apiKey = settings.getASRAPIKey()
        guard !apiKey.isEmpty else {
            showError(String(localized: "请先在设置中配置 \(provider.shortName) API 密钥"))
            return
        }

        let id = UUID()
        dictationID = id
        currentProvider = provider
        errorResetWork?.cancel()

        let hints = MainActor.assumeIsolated { VocabularyStore.shared.recognitionHints() }
        let mode = provider.effectiveMode(settings.getRecognitionMode())
        currentMode = mode
        let session = provider.makeSession(apiKey: apiKey, hints: hints, mode: mode)
        session.onError = { [weak self] error in
            // Streaming ASR failed mid-recording: stop now instead of after the user finishes.
            guard let self = self, self.dictationID == id else { return }
            self.cancelDictation()
            self.showError(String(localized: "转录失败：\(error.localizedDescription)"))
        }
        // Real-time sessions show their text as the user speaks; batch shows only the waveform.
        if mode == .realtime {
            let language = hints.language
            session.onPartialTranscript = { [weak self] text in
                guard let self = self, self.dictationID == id else { return }
                RecordingHUDController.shared.updateLiveTranscript(language.normalizeScript(text))
            }
        }
        session.start()
        // Open the connection the polish or correction request will use while the user speaks.
        if correcting || (settings.isPolishEnabled() && (!provider.polishesItself || settings.isContextualCorrectionEnabled())) {
            LLMPolish.preconnect(settings.getPolishProvider())
        }

        audioCapture.voiceProcessingEnabled = settings.isVoiceProcessingEnabled()
        do {
            try audioCapture.startRecording { [weak session] pcm in
                session?.append(pcm)
            }
        } catch {
            session.cancel()
            showError(String(localized: "录音失败：\(error.localizedDescription)"))
            return
        }

        asrSession = session
        isCorrecting = correcting
        RecordingHUDController.shared.isCorrecting = correcting
        appState.recordingState = .recording
        recordingLimits.start(maxDuration: min(RecordingLimits.maxDuration, provider.maxRecordingSeconds(mode) ?? .infinity))
    }


    /// `notice` (e.g. why the recording stopped on its own) is shown after insertion.
    private func stopRecording(notice: String? = nil) {
        recordingLimits.stop()
        let duration = audioCapture.stopRecording()

        guard let session = asrSession else {
            appState.recordingState = .idle
            return
        }

        if duration < 0.3 {
            print("⚠️ Recording too short (\(String(format: "%.2f", duration))s), ignoring")
            session.cancel()
            asrSession = nil
            appState.recordingState = .idle
            return
        }

        targetAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        currentAudioSeconds = duration
        appState.recordingState = .processing

        let id = dictationID
        session.finish { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            self.asrSession = nil
            switch result {
            case .success(let transcript):
                let dictation = session as? AssemblyAIDictationASR
                self.handleTranscript(transcript, id: id, notice: notice, verbatim: dictation?.verbatim,
                                      polishedByASR: dictation != nil && dictation?.rewriteFailed == false)
            case .failure(ASRError.incomplete(let partial)) where !self.isCorrecting:
                // The connection dropped near the end: insert what arrived, and say so.
                self.handleTranscript(partial, id: id,
                                      notice: Self.joined(notice, String(localized: "网络中断，识别结果可能不完整")))
            case .failure(let error):
                self.showError(String(localized: "转录失败：\(error.localizedDescription)"))
            }
        }
        // Copy the user's clipboard now, while recognition runs, not right before the paste.
        textInserter.prepare()
    }

    /// `verbatim`: the words as spoken, when the provider cleaned up `transcript` itself
    /// (`polishedByASR`).
    private func handleTranscript(_ transcript: String, id: UUID, notice: String? = nil, verbatim: String? = nil,
                                  polishedByASR: Bool = false) {
        print("📝 Transcript received (\(transcript.count) chars)")
        currentRawText = verbatim ?? transcript
        let language = SettingsManager.shared.getDictationLanguage()
        // A correction needs what was actually said: the cleanup resolves "不是 A，是 B" to "B",
        // losing the word the correction is about.
        currentPolishedByASR = polishedByASR && !isCorrecting
        var transcript = isCorrecting ? (verbatim ?? transcript) : transcript
        if currentPolishedByASR && language.usesPinyin {
            // The provider's cleanup doesn't know the 中英文之间加空格 rule our polish applies.
            transcript = TranscriptJoiner.addingSpacesBetweenCJKAndLatin(transcript)
        }
        // Traditional output first (ASR mostly emits Simplified), then fix known
        // misrecognitions before polish sees the text.
        let scripted = language.normalizeScript(transcript)
        let fixed = MainActor.assumeIsolated { VocabularyStore.shared.applyReplacements(to: scripted) }
        if isCorrecting {
            correctLastInsertion(spoken: fixed, id: id)
        } else {
            polishAndInsert(fixed, id: id, notice: notice)
        }
    }

    /// Stops whatever is in flight. Callbacks from the cancelled dictation are ignored.
    private func cancelDictation() {
        recordingLimits.stop()
        dictationID = UUID()
        audioCapture.stopRecording()
        asrSession?.cancel()
        asrSession = nil
        llmRequest?.cancel()
        llmRequest = nil
    }

    /// `notice` (e.g. about an incomplete transcript) is shown after insertion.
    private func polishAndInsert(_ text: String, id: UUID, notice: String? = nil) {
        let settings = SettingsManager.shared
        // A provider that cleaned up the text itself has done the polish already; if its
        // cleanup failed, ours runs instead.
        guard settings.isPolishEnabled(), !currentPolishedByASR, LLMPolish.needsPolish(text) else {
            if currentProvider.polishesItself && !currentPolishedByASR && !settings.isPolishEnabled() {
                insertText(text, id: id, notice: Self.joined(notice, String(localized: "润色失败，已插入原文")))
                return
            }
            fixMisheardWords(in: text, id: id) { [weak self] fixed in
                self?.insertText(fixed, id: id, notice: notice)
            }
            return
        }

        let provider = settings.getPolishProvider()
        let polishKey = settings.getPolishAPIKey()
        guard !polishKey.isEmpty else {
            insertText(text, id: id, notice: Self.joined(notice, String(localized: "润色已开启但未配置\(provider.displayName)密钥，已插入原文")))
            return
        }
        let language = settings.getDictationLanguage()
        let polish = LLMPolish(provider: provider, apiKey: polishKey, model: settings.getPolishModel(), language: language)
        
        runPolish(text, with: polish, id: id, notice: notice)
    }
    
    /// Our polish isn't rewriting this text (the provider cleaned it up itself), so the
    /// "按上下文纠正" words in it get a check of their own (see `ContextualFix`). Text without
    /// them is inserted at once.
    private func fixMisheardWords(in text: String, id: UUID, then insert: @escaping (String) -> Void) {
        let settings = SettingsManager.shared
        let key = settings.getPolishAPIKey()
        guard settings.isPolishEnabled(), settings.isContextualCorrectionEnabled(), !key.isEmpty else {
            insert(text)
            return
        }
        let pairs = MainActor.assumeIsolated { VocabularyStore.shared.polishHints() }
        let candidates = ContextualFix.candidates(in: text, pairs: pairs)
        guard !candidates.isEmpty else {
            insert(text)
            return
        }
        let check = LLMPolish(provider: settings.getPolishProvider(), apiKey: key, model: settings.getPolishModel(),
                              language: settings.getDictationLanguage())
        llmRequest = check
        check.pickMisheard(in: text, candidates: candidates) { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            self.llmRequest = nil
            switch result {
            case .success(let chosen):
                insert(ContextualFix.apply(chosen, to: text, candidates: candidates))
            case .failure(let error):
                print("⚠️ Misheard-word check failed: \(error.localizedDescription)")
                insert(text)
            }
        }
    }

    private func runPolish(_ text: String, with polish: LLMPolish, id: UUID, notice: String?) {
        let contextual = SettingsManager.shared.isContextualCorrectionEnabled()
        let (glossary, misheard) = MainActor.assumeIsolated {
            (VocabularyStore.shared.glossary(), contextual ? VocabularyStore.shared.polishHints() : [])
        }
        llmRequest = polish
        polish.polish(text: text, glossary: glossary, misheard: misheard) { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            self.llmRequest = nil
            switch result {
            case .success(let polished) where LLMPolish.isPlausibleCleanup(of: text, polished):
                // The model may slip back into Simplified characters.
                let language = SettingsManager.shared.getDictationLanguage()
                self.insertText(language.normalizeScript(polished), id: id, notice: notice, polishedWith: polish.provider)
            case .success:
                // It answered, expanded or translated what was said instead of cleaning it up.
                print("⚠️ Polish output rejected: too different from the transcript")
                self.insertText(text, id: id, notice: Self.joined(notice, String(localized: "润色结果和原话差别太大，已插入原文")))
            case .failure(let error):
                print("⚠️ Polish failed: \(error.localizedDescription)")
                self.insertText(text, id: id, notice: Self.joined(notice, String(localized: "润色失败，已插入原文")))
            }
        }
    }

    private static func joined(_ notices: String?...) -> String? {
        let parts = notices.compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }
    
    private func insertText(_ rawText: String, id: UUID, notice: String? = nil, polishedWith: PolishProvider? = nil) {
        guard dictationID == id else { return }
        let text = SettingsManager.shared.keepsTrailingPeriod() ? rawText : Self.removingTrailingPeriod(rawText)
        appState.lastTranscript = text

        textInserter.insert(text, expectedPID: targetAppPID) { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            // Recorded after the paste so the history write doesn't hold up the text.
            let historyID = self.recordHistory(finalText: text, polishedWith: polishedWith)
            if case .success(.pasted) = result, let target = self.textInserter.lastInsertTarget {
                self.lastInsertion = LastInsertion(text: text, target: target, historyID: historyID)
            } else {
                // The text didn't land in a field (or it's unclear where): nothing to correct.
                self.lastInsertion = nil
            }
            switch result {
            case .success(.pasted):
                self.appState.recordingState = .idle
                if let notice = notice {
                    RecordingHUDController.shared.flash(notice, isError: false)
                }
            case .success(.pastedAndKeptOnClipboard):
                self.appState.recordingState = .idle
                RecordingHUDController.shared.flash(String(localized: "未检测到输入框，文字已复制到剪贴板"), isError: false)
            case .success(.copiedOnly):
                self.appState.recordingState = .idle
                RecordingHUDController.shared.flash(String(localized: "窗口已切换，结果已复制到剪贴板"), isError: false)
            case .failure(let error):
                self.showError(String(localized: "\(error.localizedDescription)，结果已复制到剪贴板"))
            }
        }
    }

    /// Asks the LLM to apply what the user said to the last insertion, then swaps the old
    /// text for the corrected one.
    private func correctLastInsertion(spoken: String, id: UUID) {
        guard let last = lastInsertion else {
            showError(String(localized: "还没有可以纠正的上一句"))
            return
        }
        let settings = SettingsManager.shared
        let provider = settings.getPolishProvider()
        let language = settings.getDictationLanguage()
        let llm = LLMPolish(provider: provider, apiKey: settings.getPolishAPIKey(), model: settings.getPolishModel(), language: language)
        let glossary = MainActor.assumeIsolated { VocabularyStore.shared.glossary() }

        llmRequest = llm
        llm.correct(previous: last.text, spoken: spoken, glossary: glossary) { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            self.llmRequest = nil
            switch result {
            case .success(let correction):
                var text = language.normalizeScript(correction.text)
                if !settings.keepsTrailingPeriod() { text = Self.removingTrailingPeriod(text) }
                guard text != last.text else {
                    self.appState.recordingState = .idle
                    RecordingHUDController.shared.flash(String(localized: "没有需要修改的地方"), isError: false)
                    return
                }
                let note = self.learnFromCorrection(correction.misheard, before: last.text, after: text,
                                                    historyID: last.historyID, language: language)
                self.replaceLastInsertion(last, with: text, id: id, polishedWith: provider, note: note)
            case .failure(let error):
                self.showError(String(localized: "纠正失败：\(error.localizedDescription)"))
            }
        }
    }

    private func replaceLastInsertion(_ last: LastInsertion, with text: String, id: UUID, polishedWith: PolishProvider,
                                      note: String?) {
        appState.lastTranscript = text
        let cost = currentAudioSeconds * currentProvider.estimatedYuanPerSecond(currentMode)
            + polishedWith.estimatedYuan(characters: currentRawText.count + last.text.count)
        let seconds = currentAudioSeconds
        MainActor.assumeIsolated {
            // The corrected text replaces the original rather than adding to it.
            HistoryStore.shared.recordUsage(characters: 0, audioSeconds: seconds, estimatedCostYuan: cost)
            if let historyID = last.historyID { HistoryStore.shared.correct(id: historyID, text: text) }
        }

        textInserter.replace(last.text, with: text, in: last.target, allowBlindDelete: last.isUntouched) { [weak self] result in
            guard let self = self, self.dictationID == id else { return }
            switch result {
            case .success(.replaced):
                // A second correction edits the corrected text.
                self.lastInsertion = LastInsertion(text: text, target: last.target, historyID: last.historyID)
                self.appState.recordingState = .idle
                if let note {
                    RecordingHUDController.shared.flash(note, isError: false, duration: 3.5)
                }
            case .success(.copiedOnly):
                self.lastInsertion = nil
                self.appState.recordingState = .idle
                RecordingHUDController.shared.flash(String(localized: "找不到上一句的位置，修改结果已复制到剪贴板"), isError: false)
            case .failure(let error):
                self.lastInsertion = nil
                self.showError(String(localized: "\(error.localizedDescription)，结果已复制到剪贴板"))
            }
        }
    }

    /// Learns from a spoken correction and returns a note for the HUD, if any.
    /// - Misheard words (per the LLM) become hot words, and are replaced automatically once
    ///   corrected often enough and never used on purpose (see `VocabularyStore.learnMisheard`).
    /// - A correction that undoes an automatic replacement removes that rule.
    private func learnFromCorrection(_ misheard: [CorrectionDiff.Substitution], before: String, after: String,
                                     historyID: UUID?, language: DictationLanguage) -> String? {
        MainActor.assumeIsolated {
            let vocabulary = VocabularyStore.shared
            var notes: [String] = []

            // "Linear" → "Linux" where a rule had turned the user's "Linux" into "Linear".
            var undone = Set<String>()
            let changes = CorrectionDiff.substitutions(from: before, to: after) + misheard
            for change in changes where !undone.contains(change.correct) {
                if let term = vocabulary.forgetMisheard(change.correct, replacedBy: change.wrong) {
                    undone.insert(change.correct)
                    notes.append(String(localized: "以后不再把 \(change.correct) 自动换成 \(term)"))
                }
            }

            for pair in misheard {
                let correct = language.normalizeScript(pair.correct)
                // Only pairs that really appear in the before/after text, and not the reverse of a rule just removed.
                guard before.contains(pair.wrong), !after.contains(pair.wrong), after.contains(correct),
                      pair.wrong.count <= CorrectionDiff.maxWrongLength, correct.count <= CorrectionDiff.maxCorrectLength,
                      pair.wrong.lowercased() != correct.lowercased(), !undone.contains(correct) else { continue }
                let inUse = HistoryStore.shared.keptTextContains(pair.wrong, excluding: historyID)
                guard let (term, result) = vocabulary.learnMisheard(pair.wrong, as: correct, isInUse: inUse) else { continue }
                switch result {
                case .autoReplace:
                    notes.append(String(localized: "已记住：以后 \(pair.wrong) 自动换成 \(term)"))
                case .hotword where inUse:
                    notes.append(String(localized: "已把 \(term) 加入热词（你也会说 \(pair.wrong)，所以不自动替换）"))
                case .hotword:
                    notes.append(String(localized: "已把 \(term) 加入热词，同样的错再纠正一次就自动替换"))
                }
            }
            return notes.isEmpty ? nil : notes.joined(separator: "；")
        }
    }

    /// Drops one final "。" or "." (not "…" / "..."); question and exclamation marks stay.
    static func removingTrailingPeriod(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, last == "。" || last == "." else { return trimmed }
        if trimmed.hasSuffix("..") { return trimmed }
        trimmed.removeLast()
        return trimmed
    }
    
    @discardableResult
    private func recordHistory(finalText: String, polishedWith: PolishProvider?) -> UUID? {
        let cost = currentAudioSeconds * currentProvider.estimatedYuanPerSecond(currentMode)
            + (polishedWith?.estimatedYuan(characters: currentRawText.count) ?? 0)
        let raw = currentRawText, seconds = currentAudioSeconds, provider = currentProvider.shortName
        let polished = polishedWith != nil || currentPolishedByASR
        // The pipeline always runs on the main thread.
        return MainActor.assumeIsolated {
            let id = HistoryStore.shared.record(
                rawText: raw,
                finalText: finalText,
                audioSeconds: seconds,
                asrProvider: provider,
                polished: polished,
                estimatedCostYuan: cost
            )
            // Looks for misheard words in the background once enough new records are waiting.
            SuggestionStore.shared.dictationRecorded()
            return id
        }
    }
    
    /// Shows the error in the HUD (non-blocking) and returns to idle shortly after.
    private func showError(_ message: String) {
        print("❌ Error: \(message)")
        appState.lastError = message
        appState.recordingState = .error

        errorResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.appState.recordingState == .error else { return }
            self.appState.recordingState = .idle
        }
        errorResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }
}
