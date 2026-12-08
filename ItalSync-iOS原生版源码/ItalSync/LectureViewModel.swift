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
    @Published var interimTranslation = ""
    @Published var isGeneratingNotes = false
    @Published var isAskingAI = false
    @Published var isAssigningSpeakers = false
    @Published var errorBanner: String? = nil

    // Independent Local WhisperKit Model Manager
    let whisperManager = WhisperLocalManager()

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
    private var lastInterimPushAt = Date.distantPast

    // Direct real-time Gemini streaming state
    private var lastLiveAiInterimAt = Date.distantPast
    private var lastLiveAiInterimLen = 0
    private var liveAiInterimTask: Task<Void, Never>? = nil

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
                let nextFinal: (UUID, String)? = pendingFinalJobs.isEmpty ? nil : pendingFinalJobs.removeFirst()
                let nextInterim: String? = nextFinal == nil ? pendingInterimText : nil
                if nextFinal == nil {
                    pendingInterimText = nil
                }

                guard let textToTranslate = (nextFinal?.1 ?? nextInterim)?.trimmingCharacters(in: .whitespacesAndNewlines),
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
                    if !interimOriginal.isEmpty {
                        interimTranslation = translated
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
        let key = settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            enqueueOfflineFallback(segmentId: segmentId, text: original)
            return
        }
        let items = activeGlossary?.items ?? []
        let dir = activeSession.direction
        let prevCtx = activeSession.segments.suffix(3).dropLast().map(\.original).joined(separator: " ")

        do {
            let finalPolished = try await GeminiService.streamTranslate(
                apiKey: key,
                model: settings.geminiModel,
                original: original,
                direction: dir,
                glossary: items,
                recentContext: prevCtx
            ) { [weak self] partial in
                self?.updateSegment(segmentId, persist: false) { seg in
                    seg.translation = partial
                    seg.isAiPolished = true
                }
            }
            if !finalPolished.isEmpty {
                updateSegment(segmentId, persist: true) { seg in
                    seg.translation = finalPolished
                    seg.isAiPolished = true
                }
            } else {
                enqueueOfflineFallback(segmentId: segmentId, text: original)
            }
        } catch {
            // Gemini 断网或繁忙时，自动无缝回退到苹果离线翻译兜底
            enqueueOfflineFallback(segmentId: segmentId, text: original)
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
            self.interimOriginal = text
            let now = Date()
            let key = self.settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let useDirectGemini = self.settings.aiAutoPolish && !key.isEmpty

            if useDirectGemini {
                // 开启 AI 精翻时：直接用 Gemini 实时流式直译，不再用苹果离线包覆盖闪烁
                let isFirst = self.interimTranslation.isEmpty && text.count >= 6
                let isDue = now.timeIntervalSince(self.lastLiveAiInterimAt) >= 0.85 && abs(text.count - self.lastLiveAiInterimLen) >= 5
                if isFirst || isDue {
                    self.lastLiveAiInterimAt = now
                    self.lastLiveAiInterimLen = text.count
                    self.liveAiInterimTask?.cancel()
                    let items = self.activeGlossary?.items ?? []
                    let dir = self.activeSession.direction
                    let model = self.settings.geminiModel
                    let prevCtx = self.activeSession.segments.suffix(2).map(\.original).joined(separator: " ")
                    self.liveAiInterimTask = Task { [weak self] in
                        _ = try? await GeminiService.streamTranslate(
                            apiKey: key,
                            model: model,
                            original: text,
                            direction: dir,
                            glossary: items,
                            recentContext: prevCtx
                        ) { [weak self] partial in
                            guard let self, !self.interimOriginal.isEmpty else { return }
                            self.interimTranslation = partial
                        }
                    }
                }
            } else {
                // 未开启 AI 精翻或无 Key 时，走苹果 0.05s 离线翻译
                if now.timeIntervalSince(self.lastInterimPushAt) >= 0.35 {
                    self.lastInterimPushAt = now
                    self.pendingInterimText = text
                    self.wakeContinuation?.yield(())
                }
            }
        }
        hybridSpeech.onFinal = { [weak self] finalText in
            guard let self else { return }
            self.liveAiInterimTask?.cancel()
            self.liveAiInterimTask = nil
            self.lastLiveAiInterimLen = 0

            let sec = Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed
            let items = self.activeGlossary?.items ?? []
            let matchedKw = OfflineGlossary.matchKeywords(in: finalText, items: items)
            let draftTrans = self.interimTranslation.isEmpty ? "AI 翻译中…" : self.interimTranslation

            let seg = TranscriptSegment(
                elapsedSec: sec,
                original: finalText,
                translation: draftTrans,
                keywords: matchedKw
            )
            self.interimOriginal = ""
            self.interimTranslation = ""
            self.pendingInterimText = nil

            self.sessions[self.activeSessionIndex].segments.append(seg)
            self.saveAll()

            let key = self.settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.settings.aiAutoPolish && !key.isEmpty {
                // 0ms 直接启动 Gemini 流式精翻，不再先走离线翻译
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
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording else { return }
                    self.elapsedSec = Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed
                }
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        timer?.invalidate()
        timer = nil
        liveAiInterimTask?.cancel()
        liveAiInterimTask = nil
        hybridSpeech.stop()
        isRecording = false
        interimOriginal = ""
        interimTranslation = ""
        UIApplication.shared.isIdleTimerDisabled = false
        sessions[activeSessionIndex].durationSec = elapsedSec
        saveAll()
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
        let key = settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorBanner = "请先在右上角 ⚙️ 设置中填入 Gemini API Key，即可生成 AI 笔记。"
            return
        }
        guard !activeSession.segments.isEmpty else { return }

        isGeneratingNotes = true
        errorBanner = nil
        do {
            let notes = try await GeminiService.generateLectureNotes(
                apiKey: key,
                model: settings.geminiModel,
                title: activeSession.title,
                segments: activeSession.segments,
                glossary: activeGlossary?.items ?? []
            )
            sessions[activeSessionIndex].notes = notes
            saveAll()
        } catch {
            errorBanner = error.localizedDescription
        }
        isGeneratingNotes = false
    }

    func askAssistant(_ question: String) async {
        let key = settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorBanner = "请先在右上角 ⚙️ 设置中填入 Gemini API Key。"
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
                model: settings.geminiModel,
                title: activeSession.title,
                segments: activeSession.segments,
                history: activeSession.chat.dropLast(),
                question: q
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
        let key = settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorBanner = "请先在 ⚙️ 设置中填入 Gemini API Key。"
            return
        }
        guard !activeSession.segments.isEmpty else { return }

        isAssigningSpeakers = true
        errorBanner = nil
        do {
            let map = try await GeminiService.assignSpeakers(
                apiKey: key,
                model: settings.geminiModel,
                segments: activeSession.segments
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
