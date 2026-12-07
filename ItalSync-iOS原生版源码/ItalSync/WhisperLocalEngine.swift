import Foundation
import WhisperKit

/// Independent Local Offline AI Speech Recognition Engine (WhisperKit CoreML)
/// Downloads & runs a standalone Italian-capable Whisper model directly on Apple Silicon!
@MainActor
final class WhisperLocalManager: ObservableObject {
    @Published var isDownloaded = false
    @Published var isDownloading = false
    @Published var downloadStatus = "未下载"
    @Published var loadedModelName: String? = nil

    private var pipe: WhisperKit?
    private let installedKey = "italsync_whisper_installed_model_v1"

    init() {
        if let saved = UserDefaults.standard.string(forKey: installedKey), !saved.isEmpty {
            loadedModelName = saved
            isDownloaded = true
            downloadStatus = "已下载 · 本地就绪"
        }
    }

    var isReadyInMemory: Bool {
        pipe != nil
    }

    func downloadAndLoad(modelVariant: String) async {
        guard !isDownloading else { return }
        isDownloading = true
        downloadStatus = "正在下载并编译 CoreML 本地模型（约 1~2 分钟）…"
        do {
            let config = WhisperKitConfig(model: modelVariant)
            let instance = try await WhisperKit(config)
            self.pipe = instance
            self.loadedModelName = modelVariant
            self.isDownloaded = true
            self.downloadStatus = "已下载 · 断网可用"
            UserDefaults.standard.set(modelVariant, forKey: installedKey)
        } catch {
            self.downloadStatus = "下载失败：\(error.localizedDescription)"
        }
        isDownloading = false
    }

    func preloadIfDownloaded() async {
        guard isDownloaded, pipe == nil, let modelName = loadedModelName else { return }
        await downloadAndLoad(modelVariant: modelName)
    }

    func deleteModel() {
        pipe = nil
        isDownloaded = false
        loadedModelName = nil
        downloadStatus = "已删除，可随时重新下载"
        UserDefaults.standard.removeObject(forKey: installedKey)

        // Clean local HuggingFace/WhisperKit cache directory inside Documents
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let hfDir = docs.appendingPathComponent("huggingface")
            try? FileManager.default.removeItem(at: hfDir)
        }
    }

    func transcribeChunk(samples: [Float], languageCode: String) async -> String? {
        guard let pipe, samples.count >= 8000 else { return nil }
        do {
            let options = DecodingOptions(language: languageCode, wordTimestamps: false)
            let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
            let joined = results
                .map(\.text)
                .joined(separator: " ")
                .replacingOccurrences(of: "\\[.*?\\]", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        } catch {
            return nil
        }
    }
}
