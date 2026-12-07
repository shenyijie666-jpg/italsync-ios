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
    /// Creates a FRESH AsyncStream every time `.translationTask` starts so restarts never break!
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

        // Immediately wake if any text arrived while prepareTranslation was running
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
                        // Fallback to fast online translation if Apple offline pack isn't downloaded yet
                        translated = (await Self.fallbackFastTranslate(text: textToTranslate, direction: dir)) ?? textToTranslate
                    }
                }

                if let (segId, _) = nextFinal {
                    // Only overwrite with offline translation if Gemini hasn't already started polishing this segment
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

    private func runStreamingGeminiPolish(segmentId: UUID, original: String) async {
        let key = settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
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
                // 流式吐字过程中只刷新界面，不写入硬盘（彻底消除卡顿）
                self?.updateSegment(segmentId, persist: false) { seg in
                    seg.translation = partial
                    seg.isAiPolished = true
                }
            }
            if !finalPolished.isEmpty {
                // 整句翻译彻底完成后，只存盘一次
                updateSegment(segmentId, persist: true) { seg in
                    seg.translation = finalPolished
                    seg.isAiPolished = true
                }
            }
        } catch {
            // Keep fast Apple offline translation cleanly if Gemini is offline/busy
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
            if now.timeIntervalSince(self.lastInterimPushAt) >= 0.35 {
                self.lastInterimPushAt = now
                self.pendingInterimText = text
                self.wakeContinuation?.yield(())
            }
        }
