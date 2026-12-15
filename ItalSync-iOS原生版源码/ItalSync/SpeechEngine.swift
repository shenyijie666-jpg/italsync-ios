import AVFoundation
import Foundation
import Speech

/// Native Apple On-Device Speech Recognition Engine (0.1s latency, $0 cost, 2-hour nonstop lecture safe)
/// Upgraded with smart punctuation-aware segmentation for Italian lectures
final class NativeSpeechEngine {
    private let audioEngine = AVAudioEngine()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var isRunning = false
    private var currentLocaleId = "it-IT"
    private var preferOnDevice = true

    private var committedWordCount = 0
    private var anchorWords: [String] = []
    private var latestWords: [String] = []
    private var pauseTimer: Timer?
    private var sessionResetTimer: Timer?
    private var lastLevelDispatchAt: CFAbsoluteTime = 0

    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onAudio16k: (([Float]) -> Void)?
    var onError: ((String) -> Void)?

    static func supportsOnDevice(localeId: String) -> Bool {
        SFSpeechRecognizer(locale: Locale(identifier: localeId))?.supportsOnDeviceRecognition ?? false
    }

    func requestPermissions(completion: @escaping (Bool, String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { authStatus in
            DispatchQueue.main.async {
                guard authStatus == .authorized else {
                    completion(false, "请在 iPhone/iPad「设置 → ItalSync」中开启语音识别权限。")
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        if granted {
                            completion(true, nil)
                        } else {
                            completion(false, "请在「设置 → ItalSync」中开启麦克风权限。")
                        }
                    }
                }
            }
        }
    }

    func start(localeId: String, preferOnDevice: Bool) {
        stop(deactivateSession: false)
        self.currentLocaleId = localeId
        self.preferOnDevice = preferOnDevice
        self.isRunning = true

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            if session.isInputGainSettable {
                try? session.setInputGain(1.0)
            }
        } catch {
            onError?("无法启动音频会话：\(error.localizedDescription)")
            return
        }

        beginRecognitionTurn()
        startAudioTap()
    }

    private func startAudioTap() {
        installTapOnInputNode()
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            audioEngine.stop()
            audioEngine.reset()
            installTapOnInputNode()
            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                onError?("麦克风启动失败：\(error.localizedDescription)")
            }
        }
    }

    private func installTapOnInputNode() {
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        let inputRate = format.sampleRate > 0 ? format.sampleRate : 48000.0
        let step = inputRate / 16000.0
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 512, format: format) { [weak self] buffer, _ in
            guard let self, self.isRunning else { return }
            self.recognitionRequest?.append(buffer)

            // Compute throttled RMS level (~12Hz) + optional 16kHz audio feed for offline .m4a recording
            if let channelData = buffer.floatChannelData?[0] {
                let frames = Int(buffer.frameLength)
                guard frames > 0 else { return }
                var sum: Float = 0
                for i in 0..<frames {
                    sum += channelData[i] * channelData[i]
                }
                let rms = sqrt(sum / Float(frames))
                let now = CFAbsoluteTimeGetCurrent()
                if now - self.lastLevelDispatchAt >= 0.08 {
                    self.lastLevelDispatchAt = now
                    DispatchQueue.main.async {
                        self.onLevel?(rms)
                    }
                }
                if let audioCb = self.onAudio16k {
                    let outCount = max(1, Int(Double(frames) / step))
                    var out = [Float](repeating: 0, count: outCount)
                    for i in 0..<outCount {
                        let idx = min(frames - 1, Int(Double(i) * step))
                        out[i] = max(-1.0, min(1.0, channelData[idx] * 2.5))
                    }
                    audioCb(out)
                }
            }
        }
    }

    private func beginRecognitionTurn() {
        guard isRunning else { return }

        pauseTimer?.invalidate()
        sessionResetTimer?.invalidate()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        committedWordCount = 0
        anchorWords = []
        latestWords = []

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: currentLocaleId))
        self.speechRecognizer = recognizer

        guard let recognizer, recognizer.isAvailable else {
            onError?("苹果语音识别引擎暂不可用，请检查是否已下载意大利语离线语音包。")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if preferOnDevice && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        // Apple SFSpeechRecognizer has a ~55s per-task limit; rotate seamlessly every 50s
        sessionResetTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: false) { [weak self] _ in
            guard let self, self.isRunning else { return }
            self.commitCurrentSlice()
            self.beginRecognitionTurn()
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self, self.isRunning else { return }

            if let result {
                let text = result.bestTranscription.formattedString
                let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if !words.isEmpty {
                    self.latestWords = words
                    let startIdx = self.resolveStartIndex(words: words)
                    guard startIdx < words.count else { return }
                    let activeWords = Array(words[startIdx...])
                    let activeText = activeWords.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

                    if !activeText.isEmpty {
                        if result.isFinal {
                            self.commitCurrentSlice()
                        } else if let sentCut = Self.findFirstSentencePunctIndex(in: activeWords, minIndex: 3) {
                            // 句中出现句号/问号/感叹号时，立刻在句号处精准切分，后面半句留给下一条实时续接！
                            let cutEnd = startIdx + sentCut + 1
                            self.commitSlice(upTo: cutEnd)
                            let tail = Array(words[cutEnd...]).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                            if !tail.isEmpty {
                                DispatchQueue.main.async { self.onInterim?(tail) }
                                self.armPauseCommit()
                            }
                        } else if activeWords.count >= 20 {
                            // 超长无句号句：优先在逗号或意大利语从句连词处优雅断句
                            if let cutOffset = Self.findLastClauseCutIndex(in: activeWords, minIndex: 8) {
                                let cutEnd = startIdx + cutOffset
                                self.commitSlice(upTo: cutEnd)
                                let tail = Array(words[cutEnd...]).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                                if !tail.isEmpty {
                                    DispatchQueue.main.async { self.onInterim?(tail) }
                                    self.armPauseCommit()
                                }
                            } else if activeWords.count >= 30 {
                                self.commitCurrentSlice()
                            } else {
                                DispatchQueue.main.async { self.onInterim?(activeText) }
                                self.armPauseCommit()
                            }
                        } else {
                            DispatchQueue.main.async { self.onInterim?(activeText) }
                            self.armPauseCommit()
                        }
                    }
                }
            }

            if error != nil && self.isRunning {
                // Auto-recover seamlessly if Apple speech task ends
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.commitCurrentSlice()
                    self.beginRecognitionTurn()
                }
            }
        }
    }

    private static func endsWithSentencePunct(_ text: String) -> Bool {
        text.hasSuffix(".") || text.hasSuffix("?") || text.hasSuffix("!") ||
        text.hasSuffix("。") || text.hasSuffix("？") || text.hasSuffix("！")
    }

    private static func endsWithClausePunct(_ text: String) -> Bool {
        text.hasSuffix(",") || text.hasSuffix(";") || text.hasSuffix(":") || text.hasSuffix("，")
    }

    private static let italianConjunctions: Set<String> = [
        "perché", "quindi", "allora", "però", "mentre", "quando",
        "inoltre", "comunque", "cioè", "oppure", "ma", "poiché", "dunque"
    ]

    private static func findFirstSentencePunctIndex(in words: [String], minIndex: Int) -> Int? {
        guard words.count > minIndex else { return nil }
        for i in minIndex..<words.count {
            if endsWithSentencePunct(words[i]) {
                return i
            }
        }
        return nil
    }

    /// Returns exclusive end index (cut before conjunction, or right after comma/semicolon)
    private static func findLastClauseCutIndex(in words: [String], minIndex: Int) -> Int? {
        guard words.count > minIndex else { return nil }
        for i in stride(from: words.count - 1, through: minIndex, by: -1) {
            if endsWithClausePunct(words[i]) {
                return i + 1
            }
        }
        for i in stride(from: words.count - 1, through: minIndex, by: -1) {
            let lower = words[i].lowercased().trimmingCharacters(in: .punctuationCharacters)
            if italianConjunctions.contains(lower) {
                return i
            }
        }
        return nil
    }

    private func resolveStartIndex(words: [String]) -> Int {
        if committedWordCount == 0 { return 0 }
        if anchorWords.count >= 2 {
            let k = anchorWords.count
            let start = max(0, committedWordCount - k - 8)
            let end = min(words.count - k, committedWordCount + 8)
            if start <= end {
                for i in stride(from: end, through: start, by: -1) {
                    var matched = true
                    for j in 0..<k {
                        if words[i + j].lowercased() != anchorWords[j] {
                            matched = false
                            break
                        }
                    }
                    if matched { return i + k }
                }
            }
        }
        return min(committedWordCount, words.count)
    }

    private func armPauseCommit() {
        DispatchQueue.main.async {
            self.pauseTimer?.invalidate()
            self.pauseTimer = Timer.scheduledTimer(withTimeInterval: 1.25, repeats: false) { [weak self] _ in
                self?.commitCurrentSlice()
            }
        }
    }

    private func commitCurrentSlice() {
        commitSlice(upTo: latestWords.count)
    }

    private func commitSlice(upTo endIdx: Int) {
        pauseTimer?.invalidate()
        guard !latestWords.isEmpty else { return }
        let startIdx = resolveStartIndex(words: latestWords)
        let safeEnd = min(endIdx, latestWords.count)
        guard startIdx < safeEnd else { return }
        let sliceText = latestWords[startIdx..<safeEnd].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sliceText.isEmpty else { return }

        committedWordCount = safeEnd
        let anchorStart = max(0, safeEnd - 4)
        anchorWords = Array(latestWords[anchorStart..<safeEnd]).map { $0.lowercased() }

        DispatchQueue.main.async {
            self.onFinal?(sliceText)
        }
    }

    func stop(deactivateSession: Bool = true) {
        isRunning = false
        pauseTimer?.invalidate()
        pauseTimer = nil
        sessionResetTimer?.invalidate()
        sessionResetTimer = nil

        commitCurrentSlice()

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil

        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        DispatchQueue.main.async {
            self.onLevel?(0)
        }
    }
}
