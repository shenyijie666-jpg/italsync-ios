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
    @Published var folders: [CourseFolder] = CourseFolder.defaultFolders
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

    // Independent Local WhisperKit Model Manager, Floating PiP Window & Audio Player
    let whisperManager = WhisperLocalManager()
    let pipManager = FloatingSubtitlePiPManager()
    let audioPlayer = LectureAudioPlayer()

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

    // Route A: Non-blocking 2-Slot Pipelined Deepgram -> Real-time AI Pipeline
    private var activeUtteranceId: UUID? = nil
    private var activeUtteranceStartSec: Int? = nil
    private var interimRevision: Int = 0
    private var interimGeminiAppliedRevision: Int = 0
    private var interimAiTasks: [UUID: Task<Void, Never>] = [:]
    private var lastInterimAiStartedAt: Date = .distantPast
    private var lastSentInterimText: String = ""
    private var lastAiTranslatedItalian: String = ""
    private var latestInterimTextForGemini: String = ""
    private var previousInterimWords: [String] = []
    private var stabilityFlushTimer: Timer? = nil

    private let sessionsKey = "italsync_native_sessions_v1"
    private let foldersKey = "italsync_native_folders_v1"
    private let settingsKey = "italsync_native_settings_v1"
    private let glossariesKey = "italsync_native_glossaries_v1"
    private var saveDebounceTask: Task<Void, Never>? = nil
    private var autoOrganizedSessionIds: Set<UUID> = []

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
        audioPlayer.load(fileNames: activeSession.audioFileNames)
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
                    // Zero tug-of-war rule:
                    // Apple 0.05s local translation ONLY fills the initial instant preview before AI has spoken
                    // (or when AI key is empty / offline). Once AI owns the utterance, Apple NEVER overwrites it!
                    if !interimOriginal.isEmpty && interimGeminiAppliedRevision == 0 {
                        if settings.instantLocalPreview || settings.activeAiKey.isEmpty || interimTranslation.isEmpty {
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
        if self.pendingFinalJobs.count > 15 {
            self.pendingFinalJobs.removeFirst(self.pendingFinalJobs.count - 15)
        }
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
        let prevCtx: String = {
            if let idx = activeSession.segments.firstIndex(where: { $0.id == segmentId }), idx > 0 {
                return activeSession.segments[idx - 1].original
            }
            return activeSession.segments.suffix(2).dropLast().map(\.original).joined(separator: " ")
        }()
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
            } else if existingDraftLen == 0 {
                enqueueOfflineFallback(segmentId: segmentId, text: original)
            }
        } catch {
            // Only overwrite with Apple offline translation if we don't already have a usable live AI draft!
            if existingDraftLen == 0 {
                enqueueOfflineFallback(segmentId: segmentId, text: original)
            }
        }
    }

    private func dispatchInterimTranslation(text: String, utteranceId: UUID, revision: Int) {
        self.scheduleRealtimeGeminiInterim(text: text, utteranceId: utteranceId, revision: revision)
        // Once live AI owns this utterance, skip waking Apple's local engine to save CPU/battery!
        let aiActive = settings.aiAutoPolish && !settings.activeAiKey.isEmpty
        if !aiActive || interimGeminiAppliedRevision == 0 {
            self.pendingInterimText = text
            self.wakeContinuation?.yield(())
        }
    }

    private func scheduleRealtimeGeminiInterim(text: String, utteranceId: UUID, revision: Int) {
        let key = settings.activeAiKey
        guard settings.aiAutoPolish, !key.isEmpty, text.count >= 2 else { return }

        latestInterimTextForGemini = text
        if text == lastSentInterimText { return }

        // 2-Slot Overlapped HTTP/2 Pipelining:
        // - Slot 1 launches IMMEDIATELY (0ms wait)
        // - Slot 2 overlaps 0.18s later WITHOUT cancelling Slot 1 -> 1 word at a time cadence!
        // - Safety valve: 3.5s so Italy->China DeepSeek calls are never killed prematurely
        let elapsed = Date().timeIntervalSince(lastInterimAiStartedAt)
        let charDelta = abs(text.count - lastSentInterimText.count)
        let inFlight = interimAiTasks.count
        if inFlight == 0 {
            launchGeminiInterimTask(text: text, utteranceId: utteranceId, revision: revision)
        } else if inFlight == 1 && elapsed >= 0.18 && charDelta >= 2 {
            // Ultra-responsive 0.18s overlapped slot: incremental suffix calls only output 2-5 tokens (fast & cheap!)
            launchGeminiInterimTask(text: text, utteranceId: utteranceId, revision: revision)
        } else if elapsed > 3.5 {
            cancelAllInterimAiTasks()
            launchGeminiInterimTask(text: text, utteranceId: utteranceId, revision: revision)
        }
    }

    private func cancelAllInterimAiTasks() {
        for t in interimAiTasks.values { t.cancel() }
        interimAiTasks.removeAll()
    }

    private func launchGeminiInterimTask(text: String, utteranceId: UUID, revision: Int) {
        let key = settings.activeAiKey
        guard !key.isEmpty else { return }

        let taskId = UUID()
        lastInterimAiStartedAt = Date()
        lastSentInterimText = text

        let provider = settings.aiProvider
        let model = settings.activeAiModel
        let baseUrl = settings.deepseekBaseUrl
        let dir = activeSession.direction
        let items = activeGlossary?.items ?? []
        let existingPrefix = interimTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingLen = existingPrefix.count
        let prevIt = lastAiTranslatedItalian

        // True Incremental Suffix Append:
        // If we already translated the earlier Italian prefix AND Deepgram simply added new words at the end,
        // ask AI to output ONLY the new suffix tokens (0ms wasted re-typing old chars, 1 word at a time!).
        let normPrevIt = prevIt.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        let normCurrIt = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        let canIncrementalAppend = interimGeminiAppliedRevision > 0
            && existingLen >= 4
            && !normPrevIt.isEmpty
            && normCurrIt.count > normPrevIt.count + 1
            && normCurrIt.hasPrefix(normPrevIt)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.interimAiTasks.removeValue(forKey: taskId)
                if self.interimAiTasks.isEmpty,
                   self.activeUtteranceId == utteranceId,
                   !self.latestInterimTextForGemini.isEmpty,
                   self.latestInterimTextForGemini != self.lastSentInterimText {
                    self.launchGeminiInterimTask(
                        text: self.latestInterimTextForGemini,
                        utteranceId: utteranceId,
                        revision: self.interimRevision
                    )
                }
            }
            do {
                if canIncrementalAppend {
                    let appended = try await GeminiService.streamAppendTranslate(
                        apiKey: key,
                        model: model,
                        fullOriginal: text,
                        alreadyTranslatedOriginal: prevIt,
                        alreadyDisplayedTranslation: existingPrefix,
                        direction: dir,
                        glossary: items,
                        provider: provider,
                        baseUrl: baseUrl
                    ) { [weak self] deltaPartial in
                        guard let self else { return }
                        guard self.activeUtteranceId == utteranceId,
                              revision >= self.interimGeminiAppliedRevision,
                              !self.interimOriginal.isEmpty else { return }
                        let merged = Self.mergeIncrementalAppend(base: existingPrefix, delta: deltaPartial)
                        if merged.count > self.interimTranslation.count {
                            self.interimGeminiAppliedRevision = revision
                            self.interimTranslation = merged
                            self.refreshFloatingSubtitle()
                        }
                    }
                    if self.activeUtteranceId == utteranceId,
                       revision >= self.interimGeminiAppliedRevision,
                       !self.interimOriginal.isEmpty {
                        let merged = Self.mergeIncrementalAppend(base: existingPrefix, delta: appended)
                        self.lastAiTranslatedItalian = text
                        if merged.count >= self.interimTranslation.count {
                            self.interimGeminiAppliedRevision = revision
                            self.interimTranslation = merged
                            self.refreshFloatingSubtitle()
                        }
                    }
                } else {
                    let safeLockedPrefix = (existingLen > 0 && existingLen <= 50 && text.count >= 8) ? existingPrefix : ""
                    let completed = try await GeminiService.streamTranslate(
                        apiKey: key,
                        model: model,
                        original: text,
                        direction: dir,
                        glossary: items,
                        recentContext: "",
                        fastPreview: true,
                        lockedPrefix: safeLockedPrefix,
                        provider: provider,
                        baseUrl: baseUrl
                    ) { [weak self] partial in
                        guard let self else { return }
                        guard self.activeUtteranceId == utteranceId,
                              revision >= self.interimGeminiAppliedRevision,
                              !self.interimOriginal.isEmpty else { return }
                        let curLen = self.interimTranslation.count
                        if curLen == 0 || partial.count >= max(1, curLen - 2) {
                            self.interimGeminiAppliedRevision = revision
                            self.interimTranslation = partial
                            self.refreshFloatingSubtitle()
                        }
                    }
                    if !completed.isEmpty,
                       self.activeUtteranceId == utteranceId,
                       revision >= self.interimGeminiAppliedRevision,
                       !self.interimOriginal.isEmpty {
                        let curLen = self.interimTranslation.count
                        if curLen == 0 || completed.count >= max(1, min(existingLen, curLen) - 4) {
                            self.lastAiTranslatedItalian = text
                            self.interimGeminiAppliedRevision = revision
                            self.interimTranslation = completed
                            self.refreshFloatingSubtitle()
                        }
                    }
                }
            } catch {
                // Silent fallback: keep existing preview cleanly if AI is busy or offline
            }
        }
        interimAiTasks[taskId] = task
    }

    /// Cleanly appends newly streamed suffix onto `base`, stripping any accidental duplicate prefix/overlap.
    private static func mergeIncrementalAppend(base: String, delta: String) -> String {
        var clean = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'"))
        if clean.isEmpty || clean == "无" || clean == "空" || clean == "无需新增" || clean == "…" {
            return base
        }
        // If model accidentally echoed the entire base at the beginning, strip it cleanly
        if clean.hasPrefix(base) {
            clean = String(clean.dropFirst(base.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? base : (base + clean)
        }
        // Strip small 1..6 char boundary overlap (e.g. base ends with "雕塑", delta starts with "雕塑的")
        let maxOverlap = min(6, min(base.count, clean.count))
        if maxOverlap > 0 {
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                if base.suffix(k) == clean.prefix(k) {
                    clean = String(clean.dropFirst(k))
                    break
                }
            }
        }
        return base + clean
    }

    private func wireSpeechCallbacks() {
        hybridSpeech.onLevel = { [weak self] rms in
            self?.audioLevel = rms
        }
        hybridSpeech.onBackendChange = { [weak self] badge in
            self?.activeEngineBadge = badge
            // Auto-clear red disconnect warning banner as soon as Deepgram reconnects!
            if badge == .cloudDeepgram {
                self?.errorBanner = nil
            }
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
                self.lastSentInterimText = ""
                self.lastAiTranslatedItalian = ""
                self.latestInterimTextForGemini = ""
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

            // 3. Zero-holdback live translation: dispatch full `text` immediately so words NEVER clump 2-3 at a time!
            if let uid = self.activeUtteranceId {
                self.dispatchInterimTranslation(text: text, utteranceId: uid, revision: self.interimRevision)
            }

            // 4. Short 0.35s stability flush: promote trailing gray words to dark stable text when speaker pauses
            self.stabilityFlushTimer?.invalidate()
            let curUid = self.activeUtteranceId
            let curRev = self.interimRevision
            self.stabilityFlushTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          let uid = curUid,
                          self.activeUtteranceId == uid,
                          self.interimRevision == curRev,
                          !self.interimOriginal.isEmpty else { return }
                    self.interimStableOriginal = self.interimOriginal
                    self.interimUnstableTail = ""
                }
            }
        }
        hybridSpeech.onFinal = { [weak self] finalText in
            guard let self else { return }

            let prevSentText = self.lastSentInterimText
            // Cancel any in-flight interim AI tasks & stability timer for this utterance
            self.stabilityFlushTimer?.invalidate()
            self.stabilityFlushTimer = nil
            self.previousInterimWords = []
            self.cancelAllInterimAiTasks()
            self.lastSentInterimText = ""
            self.lastAiTranslatedItalian = ""
            self.latestInterimTextForGemini = ""

            let utteranceId = self.activeUtteranceId ?? UUID()
            let startSec = self.activeUtteranceStartSec ?? (Int(Date().timeIntervalSince(self.startTime)) + self.baseElapsed)
            let items = self.activeGlossary?.items ?? []
            let matchedKw = OfflineGlossary.matchKeywords(in: finalText, items: items)
            let draftTrans = self.interimTranslation.isEmpty ? "…" : self.interimTranslation
            let alreadyAiTranslatedExactShort: Bool = {
                guard self.interimGeminiAppliedRevision > 0,
                      draftTrans != "…",
                      finalText.count < 45 else { return false }
                let a = prevSentText.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                let b = finalText.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                return !a.isEmpty && a.caseInsensitiveCompare(b) == .orderedSame
            }()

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
                isAiPolished: alreadyAiTranslatedExactShort,
                keywords: matchedKw
            )

            self.sessions[self.activeSessionIndex].segments.append(seg)
            self.scheduleDebouncedSave()
            self.refreshFloatingSubtitle()

            // Live Smart Auto-Organize: once a new lecture has ~6 sentences, automatically suggest a clear Chinese title & folder!
            let curSess = self.sessions[self.activeSessionIndex]
            if curSess.segments.count == 6,
               curSess.title.hasPrefix("意大利语课堂"),
               !self.autoOrganizedSessionIds.contains(curSess.id),
               !self.settings.activeAiKey.isEmpty {
                self.autoOrganizedSessionIds.insert(curSess.id)
                let sid = curSess.id
                Task { await self.autoOrganizeSessionAI(sid, force: false) }
            }

            let key = self.settings.activeAiKey
            if alreadyAiTranslatedExactShort {
                // Save redundant API call: live AI already translated this exact short sentence!
                return
            } else if self.settings.aiAutoPolish && !key.isEmpty {
                // Final context-aware AI streaming polish, updating this exact segment ID in place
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
            self.audioPlayer.stop()
            self.baseElapsed = self.activeSession.durationSec
            self.startTime = Date()
            self.elapsedSec = self.baseElapsed
            self.isRecording = true
            UIApplication.shared.isIdleTimerDisabled = true

            let terms = self.activeGlossary?.items.map(\.italian) ?? []
            let recFileName: String? = self.settings.saveAudioRecording
                ? AudioRecordingStore.makeFileName(sessionId: self.activeSessionId)
                : nil
            self.hybridSpeech.start(
                mode: self.settings.speechEngineMode,
                direction: self.activeSession.direction,
                deepgramKey: self.settings.deepgramApiKey,
                keyterms: terms,
                preferOnDeviceApple: self.settings.preferOnDeviceSpeech,
                strongVoiceIsolation: self.settings.strongVoiceIsolation,
                recordingFileName: recFileName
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
        cancelAllInterimAiTasks()
        lastSentInterimText = ""
        lastAiTranslatedItalian = ""
        latestInterimTextForGemini = ""
        activeUtteranceId = nil
        activeUtteranceStartSec = nil
        let targetSessionId = activeSessionId
        hybridSpeech.stop { [weak self] savedFileName in
            Task { @MainActor [weak self] in
                guard let self, let fileName = savedFileName else { return }
                if let idx = self.sessions.firstIndex(where: { $0.id == targetSessionId }) {
                    self.sessions[idx].audioFileNames.append(fileName)
                    self.saveAll()
                    if self.activeSessionId == targetSessionId {
                        self.audioPlayer.load(fileNames: self.sessions[idx].audioFileNames)
                    }
                }
            }
        }
        pipManager.stopSession()
        isRecording = false
        interimOriginal = ""
        interimStableOriginal = ""
        interimUnstableTail = ""
        interimTranslation = ""
        UIApplication.shared.isIdleTimerDisabled = false
        sessions[activeSessionIndex].durationSec = elapsedSec
        saveAll()

        // If stopped early (3+ segments) and still has default timestamp title, smart-name & classify automatically
        let stoppedSess = sessions[activeSessionIndex]
        if stoppedSess.segments.count >= 3,
           stoppedSess.title.hasPrefix("意大利语课堂"),
           !autoOrganizedSessionIds.contains(stoppedSess.id),
           !settings.activeAiKey.isEmpty {
            autoOrganizedSessionIds.insert(stoppedSess.id)
            let sid = stoppedSess.id
            Task { await self.autoOrganizeSessionAI(sid, force: false) }
        }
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

    func createAndSelectSession(direction: DirectionMode, folderId: String? = nil) {
        if isRecording { stopRecording() }
        audioPlayer.stop()
        var s = Self.makeNewSession(direction: direction)
        s.folderId = folderId
        sessions.insert(s, at: 0)
        activeSessionId = s.id
        elapsedSec = 0
        audioPlayer.load(fileNames: [])
        saveAll()
        refreshTranslationConfig()
    }

    func selectSession(_ id: UUID) {
        if isRecording { stopRecording() }
        audioPlayer.stop()
        activeSessionId = id
        elapsedSec = activeSession.durationSec
        audioPlayer.load(fileNames: activeSession.audioFileNames)
        refreshTranslationConfig()
    }

    func deleteSession(_ id: UUID) {
        if sessions.count <= 1 { return }
        if let doomed = sessions.first(where: { $0.id == id }) {
            AudioRecordingStore.deleteFiles(doomed.audioFileNames)
        }
        sessions.removeAll(where: { $0.id == id })
        if activeSessionId == id {
            audioPlayer.stop()
            activeSessionId = sessions[0].id
            audioPlayer.load(fileNames: activeSession.audioFileNames)
        }
        saveAll()
    }

    // MARK: - Course Folder Management
    func folder(for session: LectureSession) -> CourseFolder? {
        guard let fid = session.folderId else { return nil }
        return folders.first(where: { $0.id == fid })
    }

    func createFolder(name: String, colorIndex: Int? = nil) -> CourseFolder? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folder = CourseFolder(name: trimmed, colorIndex: colorIndex ?? (folders.count % 5))
        folders.append(folder)
        saveAll()
        return folder
    }

    func renameFolder(_ id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].name = trimmed
        saveAll()
    }

    func deleteFolder(_ id: String) {
        folders.removeAll(where: { $0.id == id })
        for idx in sessions.indices where sessions[idx].folderId == id {
            sessions[idx].folderId = nil
        }
        saveAll()
    }

    func moveSession(_ sessionId: UUID, toFolder folderId: String?) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[idx].folderId = folderId
        saveAll()
    }

    func updateTitle(_ newTitle: String) {
        renameSession(activeSessionId, title: newTitle)
    }

    func renameSession(_ sessionId: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[idx].title = trimmed
        saveAll()
    }

    func updateFolderColor(_ id: String, colorIndex: Int) {
        guard let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].colorIndex = colorIndex
        saveAll()
    }

    /// AI smartly generates a concise Chinese lecture title and auto-classifies into the best matching folder.
    func autoOrganizeSessionAI(_ sessionId: UUID, force: Bool = true) async {
        let key = settings.activeAiKey
        guard !key.isEmpty,
              let idx = sessions.firstIndex(where: { $0.id == sessionId }),
              !sessions[idx].segments.isEmpty else { return }

        let segs = sessions[idx].segments
        let folderNames = folders.map(\.name)
        do {
            let result = try await GeminiService.suggestTitleAndFolder(
                apiKey: key,
                model: settings.activeAiModel,
                segments: segs,
                folderNames: folderNames,
                provider: settings.aiProvider,
                baseUrl: settings.deepseekBaseUrl
            )
            guard let curIdx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
            if let suggestedTitle = result.title,
               force || sessions[curIdx].title.hasPrefix("意大利语课堂") {
                sessions[curIdx].title = suggestedTitle
            }
            if let suggestedFolder = result.folderName,
               force || sessions[curIdx].folderId == nil {
                if let matched = folders.first(where: { $0.name.caseInsensitiveCompare(suggestedFolder) == .orderedSame }) {
                    sessions[curIdx].folderId = matched.id
                }
            }
            saveAll()
        } catch {
            if force {
                errorBanner = "AI 智能归类失败：\(error.localizedDescription)"
            }
        }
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
        var contextSegments = activeSession.segments
        let liveOrig = interimOriginal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !liveOrig.isEmpty {
            let liveTrans = interimTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
            contextSegments.append(
                TranscriptSegment(
                    elapsedSec: elapsedSec,
                    original: liveOrig,
                    translation: liveTrans.isEmpty ? "（正在实时翻译）" : liveTrans
                )
            )
        }
        do {
            let reply = try await GeminiService.askAssistant(
                apiKey: key,
                model: settings.activeAiModel,
                title: activeSession.title,
                segments: contextSegments,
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
                    scheduleDebouncedSave()
                }
                return
            }
        }
    }

    private static var sessionsFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("italsync_sessions_v1.json")
    }

    /// Coalesces disk writes to at most once every 3s on a background thread so 2-hour lectures NEVER freeze the UI,
    /// and stores large sessions in Documents JSON (avoids iOS 4MB UserDefaults ceiling over an entire semester!).
    private func scheduleDebouncedSave() {
        saveDebounceTask?.cancel()
        let sessionsSnap = sessions
        let foldersSnap = folders
        let settingsSnap = settings
        let glossariesSnap = glossaries
        let fileURL = Self.sessionsFileURL
        let fKey = foldersKey
        let setKey = settingsKey
        let gKey = glossariesKey
        saveDebounceTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { return }
            if let d = try? JSONEncoder().encode(sessionsSnap) {
                try? d.write(to: fileURL, options: .atomic)
            }
            if let d = try? JSONEncoder().encode(foldersSnap) { UserDefaults.standard.set(d, forKey: fKey) }
            if let d = try? JSONEncoder().encode(settingsSnap) { UserDefaults.standard.set(d, forKey: setKey) }
            if let d = try? JSONEncoder().encode(glossariesSnap) { UserDefaults.standard.set(d, forKey: gKey) }
        }
    }

    func saveAll() {
        saveDebounceTask?.cancel()
        if let d = try? JSONEncoder().encode(sessions) {
            do {
                try d.write(to: Self.sessionsFileURL, options: .atomic)
                UserDefaults.standard.removeObject(forKey: sessionsKey)
            } catch {
                UserDefaults.standard.set(d, forKey: sessionsKey)
            }
        }
        if let d = try? JSONEncoder().encode(folders) { UserDefaults.standard.set(d, forKey: foldersKey) }
        if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: settingsKey) }
        if let d = try? JSONEncoder().encode(glossaries) { UserDefaults.standard.set(d, forKey: glossariesKey) }
    }

    private func loadAll() {
        if let d = try? Data(contentsOf: Self.sessionsFileURL),
           let decoded = try? JSONDecoder().decode([LectureSession].self, from: d) {
            sessions = decoded
        } else if let d = UserDefaults.standard.data(forKey: sessionsKey),
                  let decoded = try? JSONDecoder().decode([LectureSession].self, from: d) {
            sessions = decoded
            // Seamlessly migrate legacy UserDefaults sessions to Documents file
            try? d.write(to: Self.sessionsFileURL, options: .atomic)
        }
        if let d = UserDefaults.standard.data(forKey: foldersKey),
           let decoded = try? JSONDecoder().decode([CourseFolder].self, from: d) {
            folders = decoded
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
