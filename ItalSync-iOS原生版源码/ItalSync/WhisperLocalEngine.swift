import Foundation
import WhisperKit

/// Off-MainActor serialized CoreML runner so WhisperKit NEVER blocks the UI
/// and NEVER gets called re-entrantly (which causes freezes after 1-2 sentences!)
actor WhisperRunner {
    private var pipe: WhisperKit?

    func setPipe(_ newPipe: WhisperKit?) {
        self.pipe = newPipe
    }

    func isLoaded() -> Bool {
        pipe != nil
    }

    func transcribe(samples: [Float], languageCode: String) async -> String? {
        guard let pipe, samples.count >= 8000 else { return nil }
        do {
            let options = DecodingOptions(language: languageCode, wordTimestamps: false)
            let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
            let joined = results
                .map(\.text)
                .joined(separator: " ")
                .replacingOccurrences(of: "\\[.*?\\]", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\(.*?\\)", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = joined.lowercased()
            // Filter common Whisper silence hallucination boilerplate
            if joined.isEmpty
                || lower.contains("amara.org")
                || lower.contains("sottotitoli")
                || lower == "..."
                || lower == "." {
                return nil
            }
            return joined
        } catch {
            return nil
        }
    }
}

/// Independent Local Offline AI Speech Recognition Manager (WhisperKit CoreML)
@MainActor
final class WhisperLocalManager: ObservableObject {
    @Published var isDownloaded = false
    @Published var isDownloading = false
    @Published var downloadStatus = "未下载"
    @Published var loadedModelName: String? = nil

    private let runner = WhisperRunner()
    private var readyFlag = false
    private let installedKey = "italsync_whisper_installed_model_v1"

    init() {
        if let saved = UserDefaults.standard.string(forKey: installedKey), !saved.isEmpty {
            loadedModelName = saved
            isDownloaded = true
            downloadStatus = "已下载 · 正在加载…"
        }
    }

    var isReadyInMemory: Bool {
        readyFlag
    }

    func downloadAndLoad(modelVariant: String) async {
        guard !isDownloading else { return }
        isDownloading = true
        downloadStatus = "正在下载并编译 CoreML 本地模型（约 1~2 分钟）…"
        do {
            let config = WhisperKitConfig(model: modelVariant)
            let instance = try await WhisperKit(config)
            await runner.setPipe(instance)
            self.readyFlag = true
            self.loadedModelName = modelVariant
            self.isDownloaded = true
            self.downloadStatus = "已下载 · 断网可用"
            UserDefaults.standard.set(modelVariant, forKey: installedKey)
        } catch {
            self.readyFlag = false
            self.downloadStatus = "下载失败：\(error.localizedDescription)"
        }
        isDownloading = false
    }

    func preloadIfDownloaded() async {
        guard isDownloaded, !readyFlag, let modelName = loadedModelName else { return }
        await downloadAndLoad(modelVariant: modelName)
    }

    func deleteModel() {
        readyFlag = false
        isDownloaded = false
        loadedModelName = nil
        downloadStatus = "已删除，可随时重新下载"
        UserDefaults.standard.removeObject(forKey: installedKey)
        Task { await runner.setPipe(nil) }

        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let hfDir = docs.appendingPathComponent("huggingface")
            try? FileManager.default.removeItem(at: hfDir)
        }
    }

    /// Runs strictly serialized on background actor — never blocks MainActor!
    nonisolated func transcribeChunk(samples: [Float], languageCode: String) async -> String? {
        await runner.transcribe(samples: samples, languageCode: languageCode)
    }
}
