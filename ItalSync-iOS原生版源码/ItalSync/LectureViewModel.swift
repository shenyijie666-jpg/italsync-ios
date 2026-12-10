import Foundation
import SwiftUI
import Translation
import UIKit

struct TranslationJob: Sendable {
    let segmentId: UUID? // nil means live interim preview
    let text: String
}

@MainActor
final class LectureViewModel: ObservableObject {
    @Published var sessions: [LectureSession] = []
    @Published var activeSessionId: UUID = UUID()
    @Published var settings: AppSettings = AppSettings()
    @Published var glossaries: [GlossaryPack] = OfflineGlossary.defaultPacks

    // Live Recording & Native Translation States
    @Published var isRecording = false
    @Published var elapsedSec = 0
    @Published var audioLevel: Float = 0
    @Published var activeEngineBadge: ActiveEngineBadge = .idle
    @Published var interimOriginal = ""
    @Published var interimStableOriginal = ""
    @Published var interimUnstableTail = ""
    @Published var interimTranslation = ""
    @Published var isGeneratingNotes = false
    @Published var isAskingAI = false
    @Published var isAssigningSpeakers = false
    @Published var errorBanner: String? = nil

    // Independent Local WhisperKit Model Manager & Floating PiP Subtitle Window
    let whisperManager = WhisperLocalManager()
    let pipManager = FloatingSubtitlePiPManager()

    // Apple Native iOS 18 Offline Translation Configuration & Pack Status
    @Published var translationConfig: TranslationSession.Configuration? = nil
    @Published var offlinePackStatusText: String = "检测中…"
    @Published var isOfflinePackInstalled: Bool = false
    @Published var isOnDeviceSpeechReady: Bool = false

    private let hybridSpeech = HybridSpeechCoordinator()
    private var timer: Timer?
    private var startTime = Date()
    private var baseElapsed = 0

    // Zero-backlog latest-wins channel for Apple's native TranslationSession
    private var pendingInterimText: String? = nil
    private var pendingFinalJobs: [(UUID, String)] = []
    private var wakeContinuation: AsyncStream<Void>.Continuation?
    private var isTranslationLoopActive = false

    // Route A: Non-blocking Turbo Deepgram -> LocalAgreement Stability -> Real-time AI Pipeline
    private var activeUtteranceId: UUID? = nil
    private var activeUtteranceStartSec: Int? = nil
    private var interimRevision: Int = 0
    private var interimGeminiAppliedRevision: Int = 0
    private var interimGeminiTask: Task<Void, Never>? = nil
    private var isInterimAiInFlight: Bool = false
    private var lastInterimAiStartedAt: Date = .distantPast
    private var lastSentInterimText: String = ""
    private var latestInterimTextForGemini: String = ""
    private var previousInterimWords: [String] = []
    private var stabilityFlushTimer: Timer? = nil

    private let sessionsKey = "italsync_native_sessions_v1"
    private let settingsKey = "italsync_native_settings_v1"
    private let glossariesKey = "italsync_native_glossaries_v1"

    init() {
        loadAll()
        if sessions.isEmpty {
            let first = Self.makeNewSession(direction: .itToZh)
            sessions = [first]
            activeSessionId = first.id
        } else {
            activeSessionId = sessions[0].id
        }
        hybridSpeech.whisperManager = whisperManager
        refreshTranslationConfig()
        wireSpeechCallbacks()
        Task {
            await checkOfflinePacksStatus()
            await whisperManager.preloadIfDownloaded()
        }
    }

    var activeSessionIndex: Int {
        sessions.firstIndex(where: { $0.id == activeSessionId }) ?? 0
    }

    var activeSession: LectureSession {
        sessions[activeSessionIndex]
    }

    var activeGlossary: GlossaryPack? {
        guard let gid = activeSession.glossaryPackId else { return nil }
        return glossaries.first(where: { $0.id == gid })
    }

    static func makeNewSession(direction: DirectionMode) -> LectureSession {
        let fmt = DateFormatter()
        fmt.dateFormat = "M月d日 HH:mm"
        return LectureSession(
            title: "意大利语课堂 · \(fmt.string(from: Date()))",
            direction: direction,
            glossaryPackId: "preset-academic"
        )
    }

    func refreshTranslationConfig() {
        let dir = activeSession.direction
        translationConfig = TranslationSession.Configuration(
            source: Locale.Language(identifier: dir.sourceLangId),
            target: Locale.Language(identifier: dir.targetLangId)
        )
    }

    /// Checks whether Apple's Italian <-> Chinese offline translation pack & on-device speech are installed
    func checkOfflinePacksStatus() async {
        let availability = LanguageAvailability()
        let status = await availability.status(
            from: Locale.Language(identifier: "it-IT"),
            to: Locale.Language(identifier: "zh-Hans")
        )
        switch status {
        case .installed:
            isOfflinePackInstalled = true
            offlinePackStatusText = "已下载到本地（0.05秒极速离线）"
        case .supported:
            isOfflinePackInstalled = false
            offlinePackStatusText = "未下载 · 点下方按钮一键下载"
        case .unsupported:
            isOfflinePackInstalled = false
            offlinePackStatusText = "当前系统不支持离线包"
        @unknown default:
            isOfflinePackInstalled = false
            offlinePackStatusText = "点击下方按钮检测并下载"
        }

        isOnDeviceSpeechReady = NativeSpeechEngine.supportsOnDevice(localeId: "it-IT")
    }

    /// Triggers Apple's native in-app offline language pack download sheet directly
    func triggerOfflinePackDownload() {
        let dir = activeSession.direction
        translationConfig = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            self.translationConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: dir.sourceLangId),
                target: Locale.Language(identifier: dir.targetLangId)
            )
        }
    }

    /// Zero-backlog translation loop inside SwiftUI's `.translationTask(vm.translationConfig)`
    func runNativeTranslationLoop(session: TranslationSession) async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        self.wakeContinuation?.finish()
        self.wakeContinuation = continuation
        self.isTranslationLoopActive = true
        defer { self.isTranslationLoopActive = false }

        do {
            try await session.prepareTranslation()
            await checkOfflinePacksStatus()
        } catch {
            await checkOfflinePacksStatus()
        }

        if pendingInterimText != nil || !pendingFinalJobs.isEmpty {
            continuation.yield(())
        }

        for await _ in stream {
            if Task.isCancelled { break }
            while !Task.isCancelled {
                // 实时预览最高优先级：永远先翻译当前正在说的每个新词，不被后台定稿排队挡住！
                let nextInterim: String? = pendingInterimText
                if nextInterim != nil {
                    pendingInterimText = nil
                }
                let nextFinal: (UUID, String)? = (nextInterim == nil && !pendingFinalJobs.isEmpty)
                    ? pendingFinalJobs.removeFirst()
                    : nil

                guard let textToTranslate = (nextInterim ?? nextFinal?.1)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !textToTranslate.isEmpty else {
                    break
                }

                let items = activeGlossary?.items ?? []
                let dir = activeSession.direction

                let translated: String
                if let exact = OfflineGlossary.exactOfflineHit(for: textToTranslate, direction: dir, items: items) {
                    translated = exact
                } else {
                    do {
                        let response = try await session.translate(textToTranslate)
                        translated = response.targetText
                    } catch {
                        translated = (await Self.fallbackFastTranslate(text: textToTranslate, direction: dir)) ?? textToTranslate
                    }
                }

                if let (segId, _) = nextFinal {
                    updateSegment(segId, persist: true) { seg in
                        if !seg.isAiPolished {
                            seg.translation = translated
                        }
                    }
                } else {
                    // Dual-engine racing:
                    // - When instantLocalPreview is ON: Apple 0.05s immediately paints every new word
                    //   whenever DeepSeek hasn't caught up to the latest revision yet (and never shortens text).
                    // - When OFF: Apple only fills the initial empty preview before AI arrives.
                    if !interimOriginal.isEmpty {
                        if settings.instantLocalPreview {
                            if interimGeminiAppliedRevision < interimRevision &&
                                (interimTranslation.isEmpty || translated.count >= max(1, interimTranslation.count - 2)) {
                                interimTranslation = translated
                                refreshFloatingSubtitle()
                            }
                        } else if interimGeminiAppliedRevision == 0 {
                            interimTranslation = translated
                            refreshFloatingSubtitle()
                        }
                    }
                }
            }
        }
    }

    private static func fallbackFastTranslate(text: String, direction: DirectionMode) async -> String? {
        let sl = direction == .zhToIt ? "zh-CN" : "it"
        let tl = direction == .zhToIt ? "it" : "zh-CN"
        guard let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sl)&tl=\(tl)&dt=t&q=\(q)") else {
            return nil
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let root = try JSONSerialization.jsonObject(with: data) as? [Any],
               let arr = root.first as? [Any] {
                let joined = arr.compactMap { ($0 as? [Any])?.first as? String }.joined()
                return joined.isEmpty ? nil : joined
            }
        } catch {
            return nil
        }
        return nil
    }

    private func enqueueOfflineFallback(segmentId: UUID, text: String) {
        self.pendingFinalJobs.append((segmentId, text))
        if self.isTranslationLoopActive {
            self.wakeContinuation?.yield(())
        } else {
            let dir = self.activeSession.direction
            Task {
                if let fallback = await Self.fallbackFastTranslate(text: text, direction: dir) {
                    self.updateSegment(segmentId, persist: true) { seg in
                        if !seg.isAiPolished { seg.translation = fallback }
                    }
                }
                self.refreshTranslationConfig()
            }
        }
    }

    private func runStreamingGeminiPolish(segmentId: UUID, original: String) async {
        let key = settings.activeAiKey
        let provider = settings.aiProvider
        let model = settings.activeAiModel
        let baseUrl = settings.deepseekBaseUrl
        guard !key.isEmpty else {
            enqueueOfflineFallback(segmentId: segmentId, text: original)
            return
        }
        let items = activeGlossary?.items ?? []
        let dir = activeSession.direction
        let prevCtx = activeSession.segments.suffix(2).dropLast().map(\.original).joined(separator: " ")
        let existingDraftLen: Int = {
            if let seg = activeSession.segments.first(where: { $0.id == segmentId }),
               seg.translation != "…" {
                return seg.translation.count
            }
            return 0
        }()

        do {
            let finalPolished = try await GeminiService.streamTranslate(
                apiKey: key,
                model: model,
                original: original,
                direction: dir,
                glossary: items,
                recentContext: prevCtx,
                provider: provider,
                baseUrl: baseUrl
            ) { [weak self] partial in
                guard existingDraftLen == 0 || partial.count >= max(1, existingDraftLen - 2) else { return }
                self?.updateSegment(segmentId, persist: false) { seg in
                    seg.translation = partial
                    seg.isAiPolished = true
                }
                self?.refreshFloatingSubtitle()
            }
            if !finalPolished.isEmpty {
                updateSegment(segmentId, persist: true) { seg in
                    seg.translation = finalPolished
                    seg.isAiPolished = true
                }
                refreshFloatingSubtitle()
            } else {
                enqueueOfflineFallback(segmentId: segmentId, text: original)
            }
        } catch {
            enqueueOfflineFallback(segmentId: segmentId, text: original)
        }
    }

    private func dispatchInterimTranslation(text: String, utteranceId: UUID, revision: Int) {
        self.scheduleRealtimeGeminiInterim(text: text, utteranceId: utteranceId, revision: revision)
        self.pendingInterimText = text
        self.wakeContinuation?.yield(())
    }

    private func scheduleRealtimeGeminiInterim(text: String, utteranceId: UUID, revision: Int) {
        let key = settings.activeAiKey
        guard settings.aiAutoPolish, !key.isEmpty, text.count >= 2 else { return }

        latestInterimTextForGemini = text
        if text == lastSentInterimText { return }

        // Turbo non-starving pipeline:
        // - If no AI interim call is running -> launch IMMEDIATELY (0ms wait!)
        // - If one is running -> let it finish painting live Chinese tokens; it will immediately chain the newest text on exit.
        // - Safety valve: if an in-flight call has been stuck > 1.2s, cancel and restart with newest text.
        if !isInterimAiInFlight {
            launchGeminiInterimTask(text: text, utteranceId: utteranceId, revision: revision)
        } else if Date().timeIntervalSince(lastInterimAiStartedAt) > 1.2 {
            interimGeminiTask?.cancel()
            isInterimAiInFlight = false
            launchGeminiInterimTask(text: text, utteranceId: utteranceId, revision: revision)
        }
    }

    private func launchGeminiInterimTask(text: String, utteranceId: UUID, revision: Int) {
        let key = settings.activeAiKey
        guard !key.isEmpty else { return }

        isInterimAiInFlight = true
        lastInterimAiStartedAt = Date()
        lastSentInterimText = text

        let provider = settings.aiProvider
        let model = settings.activeAiModel
        let baseUrl = settings.deepseekBaseUrl
        let dir = activeSession.direction
        let items = activeGlossary?.items ?? []
        let existingLen = interimTranslation.count

        interimGeminiTask = Task { [weak self] in
            guard let self else { return }
            do {
                let completed = try await GeminiService.streamTranslate(
                    apiKey: key,
                    model: model,
                    original: text,
                    direction: dir,
                    glossary: items,
                    recentContext: "",
                    fastPreview: true,
                    provider: provider,
                    baseUrl: baseUrl
                ) { [weak self] partial in
                    guard let self else { return }
                    guard self.activeUtteranceId == utteranceId,
                          revision >= self.interimGeminiAppliedRevision,
                          !self.interimOriginal.isEmpty else { return }
                    // Anti-flicker guard: never collapse an already-visible sentence back to 1-2 chars
                    // while the next streaming pass is still catching up!
                    if existingLen == 0 || partial.count >= max(1, existingLen - 2) {
                        self.interimGeminiAppliedRevision = revision
                        self.interimTranslation = partial
                        self.refreshFloatingSubtitle()
                    }
                }
                if !completed.isEmpty,
                   self.activeUtteranceId == utteranceId,
                   revision >= self.interimGeminiAppliedRevision,
                   !self.interimOriginal.isEmpty {
                    self.interimGeminiAppliedRevision = revision
                    self.interimTranslation = completed
                    self.refreshFloatingSubtitle()
                }
            } catch {
                // Silent fallback: keep local offline translation cleanly if AI is busy or offline
            }

            // Immediately chain the latest Italian text if Deepgram updated while we were streaming (0ms gap!)
            self.isInterimAiInFlight = false
            if self.activeUtteranceId == utteranceId,
               !self.latestInterimTextForGemini.isEmpty,
               self.latestInterimTextForGemini != self.lastSentInterimText {
                self.launchGeminiInterimTask(
                    text: self.latestInterimTextForGemini,
                    utteranceId: utteranceId,
                    revision: self.interimRevision
                )
            }
        }
    }

    private func wireSpeechCallbacks() {
        hybridSpeech.onLevel = { [weak self] rms in
            self?.audioLevel = rms
        }
        hybridSpeech.onBackendChange = { [weak self] badge in
            self?.activeEngineBadge = badge
        }
        hybridSpeech.onError = { [weak self] msg in
            self?.errorBanner = msg
        }
        hybridSpeech.onInterim = { [weak self] text in
            guard let self else { return }
            // 1. Non-blocking: immediately display Deepgram's Italian text (0ms wait!)
            if self.activeUtteranceId == nil {
                self.activeUtteranceId = UUID()
                self.activeUtteranceStartSec = Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed
                self.interimGeminiAppliedRevision = 0
                self.previousInterimWords = []
            }
            self.interimRevision += 1
            self.interimOriginal = text

            // 2. LocalAgreement Stability Detection (增量解码 + 稳定性检测):
            //    Words identical across 2 consecutive frames are promoted to `stable`;
            //    the trailing 1-2 still-forming words wait so half-words never cause wild mistranslations.
            let currentWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var commonCount = 0
            let limit = min(self.previousInterimWords.count, currentWords.count)
            while commonCount < limit &&
                  self.previousInterimWords[commonCount].caseInsensitiveCompare(currentWords[commonCount]) == .orderedSame {
                commonCount += 1
            }
            self.previousInterimWords = currentWords

            // Keep at least a 1-word lookahead unless we only have 1 word or text ends with punctuation
            let endsWithPunct = text.last.map { ".?!,;。？！，；".contains($0) } ?? false
            let stableCount = endsWithPunct ? currentWords.count : commonCount
            let stableText = currentWords.prefix(stableCount).joined(separator: " ")
            let tailText = currentWords.dropFirst(stableCount).joined(separator: " ")

            self.interimStableOriginal = stableText
            self.interimUnstableTail = tailText
            self.refreshFloatingSubtitle()

            // 3. Immediately translate whenever the stable semantic prefix has meaningful content
            if !stableText.isEmpty, let uid = self.activeUtteranceId {
                self.dispatchInterimTranslation(text: stableText, utteranceId: uid, revision: self.interimRevision)
            }

            // 4. Short 0.40s stability flush: if speaker pauses mid-clause, promote the trailing words so nothing stalls
            self.stabilityFlushTimer?.invalidate()
            let curUid = self.activeUtteranceId
            let curRev = self.interimRevision
            self.stabilityFlushTimer = Timer.scheduledTimer(withTimeInterval: 0.40, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          let uid = curUid,
                          self.activeUtteranceId == uid,
                          self.interimRevision == curRev,
                          !self.interimOriginal.isEmpty else { return }
                    self.interimStableOriginal = self.interimOriginal
                    self.interimUnstableTail = ""
                    self.dispatchInterimTranslation(text: self.interimOriginal, utteranceId: uid, revision: curRev)
                }
            }
        }
        hybridSpeech.onFinal = { [weak self] finalText in
            guard let self else { return }

            // Cancel any in-flight interim AI task & stability timer for this utterance
            self.stabilityFlushTimer?.invalidate()
            self.stabilityFlushTimer = nil
            self.previousInterimWords = []
            self.interimGeminiTask?.cancel()
            self.interimGeminiTask = nil
            self.isInterimAiInFlight = false
            self.lastSentInterimText = ""
            self.latestInterimTextForGemini = ""

            let utteranceId = self.activeUtteranceId ?? UUID()
            let startSec = self.activeUtteranceStartSec ?? (Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed)
            let items = self.activeGlossary?.items ?? []
            let matchedKw = OfflineGlossary.matchKeywords(in: finalText, items: items)
            let draftTrans = self.interimTranslation.isEmpty ? "…" : self.interimTranslation

            // Reset active interim slot immediately so next utterance starts cleanly
            self.activeUtteranceId = nil
            self.activeUtteranceStartSec = nil
            self.interimOriginal = ""
            self.interimStableOriginal = ""
            self.interimUnstableTail = ""
            self.interimTranslation = ""
            self.pendingInterimText = nil

            // Deduplication guard: never create a duplicate row for the exact same utterance
            let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = self.sessions[self.activeSessionIndex].segments.last,
               last.original.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmedFinal) == .orderedSame {
                return
            }

            let seg = TranscriptSegment(
                id: utteranceId,
                elapsedSec: startSec,
                original: finalText,
                translation: draftTrans,
                keywords: matchedKw
            )

            self.sessions[self.activeSessionIndex].segments.append(seg)
            self.saveAll()
            self.refreshFloatingSubtitle()

            let key = self.settings.activeAiKey
            if self.settings.aiAutoPolish && !key.isEmpty {
                // Final context-aware Gemini streaming polish, updating this exact segment ID in place
                Task {
                    await self.runStreamingGeminiPolish(segmentId: seg.id, original: finalText)
                }
            } else {
                self.enqueueOfflineFallback(segmentId: seg.id, text: finalText)
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        errorBanner = nil
        hybridSpeech.requestPermissions { [weak self] ok, err in
            guard let self else { return }
            guard ok else {
                self.errorBanner = err
                return
            }
            self.baseElapsed = self.activeSession.durationSec
            self.startTime = Date()
            self.elapsedSec = self.baseElapsed
            self.isRecording = true
            UIApplication.shared.isIdleTimerDisabled = true

            let terms = self.activeGlossary?.items.map(\.italian) ?? []
            self.hybridSpeech.start(
                mode: self.settings.speechEngineMode,
                direction: self.activeSession.direction,
                deepgramKey: self.settings.deepgramApiKey,
                keyterms: terms,
                preferOnDeviceApple: self.settings.preferOnDeviceSpeech
            )
            self.pipManager.startSession()
            self.refreshFloatingSubtitle()
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording else { return }
                    self.elapsedSec = Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed
                    self.refreshFloatingSubtitle()
                }
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        timer?.invalidate()
        timer = nil
        stabilityFlushTimer?.invalidate()
        stabilityFlushTimer = nil
        previousInterimWords = []
        interimGeminiTask?.cancel()
        interimGeminiTask = nil
        isInterimAiInFlight = false
        lastSentInterimText = ""
        latestInterimTextForGemini = ""
        activeUtteranceId = nil
        activeUtteranceStartSec = nil
        hybridSpeech.stop()
        pipManager.stopSession()
        isRecording = false
        interimOriginal = ""
        interimStableOriginal = ""
        interimUnstableTail = ""
        interimTranslation = ""
        UIApplication.shared.isIdleTimerDisabled = false
        sessions[activeSessionIndex].durationSec = elapsedSec
        saveAll()
    }

    func refreshFloatingSubtitle() {
        let itText: String
        let zhText: String
        if !interimOriginal.isEmpty {
            itText = interimOriginal
            zhText = interimTranslation
        } else if let last = activeSession.segments.last {
            itText = last.original
            zhText = last.translation
        } else {
            itText = ""
            zhText = ""
        }
        pipManager.update(italian: itText, chinese: zhText, elapsedSec: elapsedSec)
    }

    func toggleDirection() {
        let wasRecording = isRecording
        if wasRecording { stopRecording() }
        let next: DirectionMode = activeSession.direction == .itToZh ? .zhToIt : .itToZh
        sessions[activeSessionIndex].direction = next
        saveAll()
        refreshTranslationConfig()
        if wasRecording { startRecording() }
    }

    func createAndSelectSession(direction: DirectionMode) {
        if isRecording { stopRecording() }
        let s = Self.makeNewSession(direction: direction)
        sessions.insert(s, at: 0)
        activeSessionId = s.id
        elapsedSec = 0
        saveAll()
        refreshTranslationConfig()
    }

    func selectSession(_ id: UUID) {
        if isRecording { stopRecording() }
        activeSessionId = id
        elapsedSec = activeSession.durationSec
        refreshTranslationConfig()
    }

    func deleteSession(_ id: UUID) {
        if sessions.count <= 1 { return }
        sessions.removeAll(where: { $0.id == id })
        if activeSessionId == id {
            activeSessionId = sessions[0].id
        }
        saveAll()
    }

    func updateTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sessions[activeSessionIndex].title = trimmed
        saveAll()
    }

    func toggleBookmark(_ segmentId: UUID) {
        updateSegment(segmentId) { $0.bookmarked.toggle() }
    }

    func renameSpeaker(_ speakerId: Int, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sessions[activeSessionIndex].speakerNames[speakerId] = trimmed
        saveAll()
    }

    func selectGlossary(_ packId: String?) {
        sessions[activeSessionIndex].glossaryPackId = packId
        saveAll()
    }

    func addGlossaryTerm(packId: String, italian: String, chinese: String) {
        guard let idx = glossaries.firstIndex(where: { $0.id == packId }) else { return }
        glossaries[idx].items.insert(GlossaryItem(italian: italian, chinese: chinese), at: 0)
        saveAll()
    }

    func deleteGlossaryTerm(packId: String, itemId: UUID) {
        guard let idx = glossaries.firstIndex(where: { $0.id == packId }) else { return }
        glossaries[idx].items.removeAll(where: { $0.id == itemId })
        saveAll()
    }

    func generateNotes() async {
        let key = settings.activeAiKey
        guard !key.isEmpty else {
            errorBanner = "请先在右上角 ⚙️ 设置中填入 \(settings.aiProvider.label) API Key，即可生成 AI 笔记。"
            return
        }
        guard !activeSession.segments.isEmpty else { return }

        isGeneratingNotes = true
        errorBanner = nil
        do {
            let notes = try await GeminiService.generateLectureNotes(
                apiKey: key,
                model: settings.activeAiModel,
                title: activeSession.title,
                segments: activeSession.segments,
                glossary: activeGlossary?.items ?? [],
                provider: settings.aiProvider,
                baseUrl: settings.deepseekBaseUrl
            )
            sessions[activeSessionIndex].notes = notes
            saveAll()
        } catch {
            errorBanner = error.localizedDescription
        }
        isGeneratingNotes = false
    }

    func askAssistant(_ question: String) async {
        let key = settings.activeAiKey
        guard !key.isEmpty else {
            errorBanner = "请先在右上角 ⚙️ 设置中填入 \(settings.aiProvider.label) API Key。"
            return
        }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        let userMsg = ChatMessage(isUser: true, content: q)
        sessions[activeSessionIndex].chat.append(userMsg)
        saveAll()

        isAskingAI = true
        do {
            let reply = try await GeminiService.askAssistant(
                apiKey: key,
                model: settings.activeAiModel,
                title: activeSession.title,
                segments: activeSession.segments,
                history: activeSession.chat.dropLast(),
                question: q,
                provider: settings.aiProvider,
                baseUrl: settings.deepseekBaseUrl
            )
            sessions[activeSessionIndex].chat.append(ChatMessage(isUser: false, content: reply))
            saveAll()
        } catch {
            sessions[activeSessionIndex].chat.append(
                ChatMessage(isUser: false, content: "请求失败：\(error.localizedDescription)")
            )
        }
        isAskingAI = false
    }

    func assignSpeakersAI() async {
        let key = settings.activeAiKey
        guard !key.isEmpty else {
            errorBanner = "请先在 ⚙️ 设置中填入 \(settings.aiProvider.label) API Key。"
            return
        }
        guard !activeSession.segments.isEmpty else { return }

        isAssigningSpeakers = true
        errorBanner = nil
        do {
            let map = try await GeminiService.assignSpeakers(
                apiKey: key,
                model: settings.activeAiModel,
                segments: activeSession.segments,
                provider: settings.aiProvider,
                baseUrl: settings.deepseekBaseUrl
            )
            for idx in sessions[activeSessionIndex].segments.indices {
                let id = sessions[activeSessionIndex].segments[idx].id
                if let spk = map[id] {
                    sessions[activeSessionIndex].segments[idx].speakerId = spk
                }
            }
            saveAll()
        } catch {
            errorBanner = error.localizedDescription
        }
        isAssigningSpeakers = false
    }

    private func updateSegment(_ id: UUID, persist: Bool = true, mutate: (inout TranscriptSegment) -> Void) {
        for sessIdx in sessions.indices {
            if let segIdx = sessions[sessIdx].segments.firstIndex(where: { $0.id == id }) {
                mutate(&sessions[sessIdx].segments[segIdx])
                if persist {
                    saveAll()
                }
                return
            }
        }
    }

    func saveAll() {
        if let d = try? JSONEncoder().encode(sessions) { UserDefaults.standard.set(d, forKey: sessionsKey) }
        if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: settingsKey) }
        if let d = try? JSONEncoder().encode(glossaries) { UserDefaults.standard.set(d, forKey: glossariesKey) }
    }

    private func loadAll() {
        if let d = UserDefaults.standard.data(forKey: sessionsKey),
           let decoded = try? JSONDecoder().decode([LectureSession].self, from: d) {
            sessions = decoded
        }
        if let d = UserDefaults.standard.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: d) {
            settings = decoded
        }
        if let d = UserDefaults.standard.data(forKey: glossariesKey),
           let decoded = try? JSONDecoder().decode([GlossaryPack].self, from: d),
           !decoded.isEmpty {
            glossaries = decoded
        }
    }
}
