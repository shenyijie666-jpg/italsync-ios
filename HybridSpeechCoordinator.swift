import AVFoundation
import Foundation
import Network

/// Unified LecSync-style Smart Hybrid Speech Coordinator:
/// - Single AVAudioEngine microphone stream (16kHz mono Float32 + Int16 PCM)
/// - Monitors network live via NWPathMonitor + Deepgram WebSocket health
/// - Automatically & seamlessly fails over between:
///     1. Cloud Deepgram Nova-3 (when online + key configured)
///     2. Local Independent WhisperKit CoreML (when offline or network fluctuates)
///     3. Local Apple On-Device Speech (fallback if WhisperKit not yet downloaded)
final class HybridSpeechCoordinator {
    private let audioEngine = AVAudioEngine()
    private let deepgram = DeepgramNativeClient()
    private let appleFallback = NativeSpeechEngine()
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "italsync.netmonitor")

    private var isRunning = false
    private var isNetworkOnline = true
    private var currentMode: SpeechEngineMode = .autoHybrid
    private var currentDirection: DirectionMode = .itToZh
    private var deepgramKey = ""
    private var activeKeyterms: [String] = []
    private var preferOnDeviceApple = true

    private var activeBackend: ActiveEngineBadge = .idle
    private var reconnectTimer: Timer?

    // Local WhisperKit rolling VAD buffer (16kHz Float32)
    private let bufferLock = NSLock()
    private var whisperSamples: [Float] = []
    private var whisperHasSpeech = false
    private var whisperLastSpeechAt = Date.distantPast
    private var whisperBufferStartedAt = Date()
    private var whisperLastInterimAt = Date.distantPast
    private var whisperDecodingBusy = false

    weak var whisperManager: WhisperLocalManager?

    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onBackendChange: ((ActiveEngineBadge) -> Void)?
    var onError: ((String) -> Void)?

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let online = (path.status == .satisfied)
            let changed = (online != self.isNetworkOnline)
            self.isNetworkOnline = online
            if changed && self.isRunning && self.currentMode == .autoHybrid {
                DispatchQueue.main.async {
                    self.evaluateFailover()
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
        wireCallbacks()
    }

    deinit {
        pathMonitor.cancel()
    }

    private func wireCallbacks() {
        deepgram.onConnected = { [weak self] in
            guard let self, self.isRunning else { return }
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = nil
            self.stopAppleFallbackIfNeeded()
            self.clearWhisperBuffer()
            self.setBackend(.cloudDeepgram)
        }
        deepgram.onInterim = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.onInterim?(text)
        }
        deepgram.onFinal = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.onFinal?(text)
        }
        deepgram.onDisconnected = { [weak self] _ in
            guard let self, self.isRunning else { return }
            // Network dropped or Deepgram failed -> seamlessly switch to local offline model!
            if self.currentMode == .autoHybrid {
                self.switchToLocalOffline()
                self.scheduleDeepgramReconnect()
            } else if self.currentMode == .cloudDeepgram {
                self.onError?("Deepgram 连接中断，正在尝试重连…")
                self.scheduleDeepgramReconnect()
            }
        }

        appleFallback.onInterim = { [weak self] text in
            guard let self, self.activeBackend == .localApple else { return }
            self.onInterim?(text)
        }
        appleFallback.onFinal = { [weak self] text in
            guard let self, self.activeBackend == .localApple else { return }
            self.onFinal?(text)
        }
        appleFallback.onLevel = { [weak self] rms in
            guard let self, self.activeBackend == .localApple else { return }
            self.onLevel?(rms)
        }
    }

    func requestPermissions(completion: @escaping (Bool, String?) -> Void) {
        appleFallback.requestPermissions(completion: completion)
    }

    func start(
        mode: SpeechEngineMode,
        direction: DirectionMode,
        deepgramKey: String,
        keyterms: [String],
        preferOnDeviceApple: Bool
    ) {
        stop()
        self.currentMode = mode
        self.currentDirection = direction
        self.deepgramKey = deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.activeKeyterms = keyterms
        self.preferOnDeviceApple = preferOnDeviceApple
        self.isRunning = true

        let wantsCloud = (mode == .cloudDeepgram || mode == .autoHybrid) && !self.deepgramKey.isEmpty && isNetworkOnline

        if wantsCloud {
            startSharedAudioEngine()
            setBackend(.cloudDeepgram)
            deepgram.connect(apiKey: self.deepgramKey, direction: direction, keyterms: keyterms)
        } else {
            switchToLocalOffline()
            if mode == .autoHybrid && !self.deepgramKey.isEmpty {
                scheduleDeepgramReconnect()
            }
        }
    }

    private func evaluateFailover() {
        guard isRunning, currentMode == .autoHybrid else { return }
        if isNetworkOnline && !deepgramKey.isEmpty {
            if activeBackend != .cloudDeepgram {
                // Network came back! Try reconnecting Deepgram silently in background
                ensureSharedAudioEngineRunning()
                deepgram.connect(apiKey: deepgramKey, direction: currentDirection, keyterms: activeKeyterms)
            }
        } else if !isNetworkOnline && activeBackend == .cloudDeepgram {
            deepgram.disconnect(notify: false)
            switchToLocalOffline()
        }
    }

    private func switchToLocalOffline() {
        guard isRunning else { return }
        if activeBackend == .localWhisper || activeBackend == .localApple { return }
        Task { @MainActor in
            let whisperReady = self.whisperManager?.isReadyInMemory ?? false
            if whisperReady {
                self.stopAppleFallbackIfNeeded()
                self.ensureSharedAudioEngineRunning()
                self.clearWhisperBuffer()
                self.setBackend(.localWhisper)
            } else {
                self.stopSharedAudioEngine()
                self.setBackend(.localApple)
                self.appleFallback.start(
                    localeId: self.currentDirection.speechLocaleId,
                    preferOnDevice: self.preferOnDeviceApple
                )
            }
        }
    }

    private func scheduleDeepgramReconnect() {
        guard isRunning, !deepgramKey.isEmpty, reconnectTimer == nil else { return }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 12.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, self.isNetworkOnline, self.activeBackend != .cloudDeepgram else { return }
            self.deepgram.connect(apiKey: self.deepgramKey, direction: self.currentDirection, keyterms: self.activeKeyterms)
        }
    }

    private func setBackend(_ badge: ActiveEngineBadge) {
        activeBackend = badge
        DispatchQueue.main.async {
            self.onBackendChange?(badge)
        }
    }

    private func stopAppleFallbackIfNeeded() {
        if activeBackend == .localApple {
            appleFallback.stop()
        }
    }

    private func ensureSharedAudioEngineRunning() {
        if !audioEngine.isRunning {
            startSharedAudioEngine()
        }
    }

    private func startSharedAudioEngine() {
        stopSharedAudioEngine()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            onError?("音频会话启动失败：\(error.localizedDescription)")
            return
        }

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            onError?("无法初始化 16kHz 音频转换器")
            return
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self, self.isRunning else { return }

            let ratio = 16000.0 / hwFormat.sampleRate
            let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

            var consumed = false
            var convErr: NSError?
            converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard convErr == nil,
                  let floatPtr = outBuf.floatChannelData?[0],
                  outBuf.frameLength > 0 else { return }

            let count = Int(outBuf.frameLength)
            var sumSq: Float = 0
            var pcm16 = [Int16](repeating: 0, count: count)
            var floats = [Float](repeating: 0, count: count)

            for i in 0..<count {
                let s = max(-1.0, min(1.0, floatPtr[i]))
                floats[i] = s
                sumSq += s * s
                pcm16[i] = Int16(s * 32767.0)
            }
            let rms = sqrt(sumSq / Float(count))
            DispatchQueue.main.async { self.onLevel?(rms) }

            if self.activeBackend == .cloudDeepgram {
                let data = pcm16.withUnsafeBufferPointer { Data(buffer: $0) }
                self.deepgram.sendPCM16(data)
            } else if self.activeBackend == .localWhisper {
                self.ingestWhisperSamples(floats, rms: rms)
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            onError?("麦克风启动失败：\(error.localizedDescription)")
        }
    }

    private func stopSharedAudioEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func clearWhisperBuffer() {
        bufferLock.lock()
        whisperSamples.removeAll(keepingCapacity: true)
        whisperHasSpeech = false
        whisperBufferStartedAt = Date()
        whisperLastInterimAt = Date.distantPast
        bufferLock.unlock()
    }

    private func ingestWhisperSamples(_ samples: [Float], rms: Float) {
        let now = Date()
        let isSpeech = rms >= 0.008

        bufferLock.lock()
        if isSpeech {
            if !whisperHasSpeech {
                whisperHasSpeech = true
                whisperBufferStartedAt = now
                whisperLastInterimAt = now
            }
            whisperLastSpeechAt = now
        }

        whisperSamples.append(contentsOf: samples)

        if !whisperHasSpeech {
            // Keep 0.5s pre-roll
            if whisperSamples.count > 8000 {
                whisperSamples.removeFirst(whisperSamples.count - 8000)
            }
            bufferLock.unlock()
            return
        }

        let speechDur = now.timeIntervalSince(whisperBufferStartedAt)
        let silenceDur = now.timeIntervalSince(whisperLastSpeechAt)
        let shouldCommit = (silenceDur >= 0.85 && speechDur >= 1.0) || speechDur >= 5.5
        let shouldInterim = !shouldCommit && speechDur >= 1.2 && now.timeIntervalSince(whisperLastInterimAt) >= 1.5 && !whisperDecodingBusy

        var snapshotToDecode: [Float]? = nil
        var isFinalDecode = false

        if shouldCommit {
            snapshotToDecode = whisperSamples
            isFinalDecode = true
            // Keep 0.2s overlap
            if whisperSamples.count > 3200 {
                whisperSamples = Array(whisperSamples.suffix(3200))
            } else {
                whisperSamples.removeAll(keepingCapacity: true)
            }
            whisperHasSpeech = false
            whisperBufferStartedAt = now
            whisperLastInterimAt = now
        } else if shouldInterim {
            snapshotToDecode = whisperSamples
            isFinalDecode = false
            whisperLastInterimAt = now
            whisperDecodingBusy = true
        }
        bufferLock.unlock()

        if let audioChunk = snapshotToDecode {
            let langCode = currentDirection == .zhToIt ? "zh" : "it"
            Task { @MainActor in
                let text = await self.whisperManager?.transcribeChunk(samples: audioChunk, languageCode: langCode)
                if !isFinalDecode {
                    self.bufferLock.lock()
                    self.whisperDecodingBusy = false
                    self.bufferLock.unlock()
                }
                guard let text, !text.isEmpty, self.isRunning, self.activeBackend == .localWhisper else { return }
                if isFinalDecode {
                    self.onFinal?(text)
                } else {
                    self.onInterim?(text)
                }
            }
        }
    }

    func stop() {
        isRunning = false
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        deepgram.disconnect(notify: false)
        appleFallback.stop()
        stopSharedAudioEngine()
        clearWhisperBuffer()
        setBackend(.idle)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        DispatchQueue.main.async { self.onLevel?(0) }
    }
}
