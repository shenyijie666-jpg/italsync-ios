import AVFoundation
import Foundation
import Network

/// Unified Smart Hybrid Speech Coordinator for ItalSync:
/// - Single AVAudioEngine microphone stream (16kHz mono Float32 + Int16 PCM)
/// - Monitors network live via NWPathMonitor + Deepgram WebSocket health
/// - Automatically & seamlessly fails over between:
///     1. Cloud Deepgram Nova-3 (when online + key configured)
///     2. Local Independent WhisperKit CoreML (when offline or network fluctuates)
///     3. Local Apple On-Device Speech (fallback if WhisperKit not yet downloaded)
final class HybridSpeechCoordinator: NSObject {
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
    private var useStrongVoiceIsolation = false

    private var activeBackend: ActiveEngineBadge = .idle
    private var reconnectTimer: Timer?
    private var watchdogTimer: Timer?
    private var lastTranscriptAt: Date = Date()
    private var lastConnectedAt: Date = Date()
    private var lastAudioTapAt: CFAbsoluteTime = 0
    private var silentBuffersInRow: Int = 0
    private var voiceBuffersSinceTranscript: Int = 0
    private let audioWriter = LectureAudioWriter()
    private var isRecordingAudioToFile: Bool = false

    // Studio-Grade Classroom DSP (100Hz High-Pass + Noise-Floor-Aware Linear AGC)
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0
    private var agcGain: Float = 1.6
    private var noiseFloorRms: Float = 0.004
    private var lastLevelDispatchAt: CFAbsoluteTime = 0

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

    override init() {
        super.init()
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        pathMonitor.cancel()
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard isRunning,
              let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
        if type == .ended {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.isRunning else { return }
                if self.activeBackend == .cloudDeepgram || self.activeBackend == .localWhisper {
                    self.startSharedAudioEngine()
                }
            }
        }
    }

    private func wireCallbacks() {
        deepgram.onConnected = { [weak self] in
            guard let self, self.isRunning else { return }
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = nil
            self.lastConnectedAt = Date()
            self.lastTranscriptAt = Date()
            self.voiceBuffersSinceTranscript = 0
            self.stopAppleFallbackIfNeeded()
            self.clearWhisperBuffer()
            self.ensureSharedAudioEngineRunning()
            self.setBackend(.cloudDeepgram)
        }
        deepgram.onInterim = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.lastTranscriptAt = Date()
            self.voiceBuffersSinceTranscript = 0
            self.onInterim?(text)
        }
        deepgram.onFinal = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.lastTranscriptAt = Date()
            self.voiceBuffersSinceTranscript = 0
            self.onFinal?(text)
        }
        deepgram.onDisconnected = { [weak self] reason in
            guard let self, self.isRunning else { return }
            if self.currentMode == .autoHybrid {
                self.onError?("Deepgram 不可用(\(reason ?? "未知原因"))，已切本地")
                self.switchToLocalOffline()
                self.scheduleDeepgramReconnect()
            } else if self.currentMode == .cloudDeepgram {
                let detail = reason.map { " (\($0))" } ?? ""
                self.onError?("Deepgram 连接中断\(detail)，正在尝试重连…")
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
        preferOnDeviceApple: Bool,
        strongVoiceIsolation: Bool = false,
        recordingFileName: String? = nil
    ) {
        stop()
        self.currentMode = mode
        self.currentDirection = direction
        self.deepgramKey = deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.activeKeyterms = keyterms
        self.preferOnDeviceApple = preferOnDeviceApple
        self.useStrongVoiceIsolation = strongVoiceIsolation
        self.isRunning = true
        self.lastTranscriptAt = Date()
        self.lastConnectedAt = Date()
        self.lastAudioTapAt = CFAbsoluteTimeGetCurrent()
        self.silentBuffersInRow = 0
        self.voiceBuffersSinceTranscript = 0
        if let recName = recordingFileName {
            self.audioWriter.start(fileName: recName)
            self.isRecordingAudioToFile = true
        } else {
            self.isRecordingAudioToFile = false
        }
        self.startClassroomWatchdog()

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

    private func startClassroomWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning else { return }
            let nowMono = CFAbsoluteTimeGetCurrent()
            let nowDate = Date()

            // 1. Detect silent iOS AVAudioEngine stall (even if `audioEngine.isRunning` still claims true!)
            if self.activeBackend == .cloudDeepgram || self.activeBackend == .localWhisper {
                if !self.audioEngine.isRunning || (nowMono - self.lastAudioTapAt) > 4.5 {
                    self.startSharedAudioEngine()
                }
            }

            // 2. Fast Zombie WebSocket Recovery (12s instead of waiting 1-2 minutes for carrier NAT timeout!)
            if self.activeBackend == .cloudDeepgram &&
                self.isNetworkOnline &&
                !self.deepgramKey.isEmpty {
                let stalledDuringSpeech = self.voiceBuffersSinceTranscript >= 35 &&
                    nowDate.timeIntervalSince(self.lastTranscriptAt) > 12.0
                // 3. Proactive seamless NAT refresh after 28 minutes ONLY during a quiet pause (>1.5s silence)
                let proactiveSilentRefresh = nowDate.timeIntervalSince(self.lastConnectedAt) > 1680.0 &&
                    self.silentBuffersInRow >= 45

                if stalledDuringSpeech || proactiveSilentRefresh {
                    self.lastTranscriptAt = nowDate
                    self.lastConnectedAt = nowDate
                    self.voiceBuffersSinceTranscript = 0
                    self.silentBuffersInRow = 0
                    self.startSharedAudioEngine()
                    self.deepgram.connect(
                        apiKey: self.deepgramKey,
                        direction: self.currentDirection,
                        keyterms: self.activeKeyterms
                    )
                }
            }
        }
    }

    private func configureDirectionalFarFieldMic(session: AVAudioSession) {
        // Select built-in high-sensitivity mic with directional cardioid/subcardioid polar pattern
        // so distant professor voices are captured clearly while rejecting side/rear room chatter.
        guard let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
        try? session.setPreferredInput(builtInMic)
        guard let sources = builtInMic.dataSources, !sources.isEmpty else { return }

        // Prefer front/top mic with cardioid or subcardioid polar pattern
        let preferredSource = sources.first(where: { $0.orientation == .front })
            ?? sources.first(where: { $0.orientation == .top })
            ?? sources.first

        if let src = preferredSource {
            if let patterns = src.supportedPolarPatterns {
                if patterns.contains(.cardioid) {
                    try? src.setPreferredPolarPattern(.cardioid)
                } else if patterns.contains(.subcardioid) {
                    try? src.setPreferredPolarPattern(.subcardioid)
                }
            }
            try? builtInMic.setPreferredDataSource(src)
        }
    }

    private func startSharedAudioEngine() {
        stopSharedAudioEngine()
        hpPrevIn = 0
        hpPrevOut = 0
        agcGain = 1.6
        noiseFloorRms = 0.004
        do {
            let session = AVAudioSession.sharedInstance()
            // Default: `.videoRecording` preserves wideband far-field clarity without near-field VoIP voice gating!
            // Optional: `.voiceChat` + VPIO for close-range noisy cafés/streets.
            let audioMode: AVAudioSession.Mode = useStrongVoiceIsolation ? .voiceChat : .videoRecording
            try session.setCategory(
                .playAndRecord,
                mode: audioMode,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            if !useStrongVoiceIsolation {
                configureDirectionalFarFieldMic(session: session)
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            onError?("音频会话启动失败：\(error.localizedDescription)")
            return
        }

        let inputNode = audioEngine.inputNode
        if useStrongVoiceIsolation {
            if !inputNode.isVoiceProcessingEnabled {
                try? inputNode.setVoiceProcessingEnabled(true)
            }
        } else {
            if inputNode.isVoiceProcessingEnabled {
                try? inputNode.setVoiceProcessingEnabled(false)
            }
        }
        let hwFormat = inputNode.outputFormat(forBus: 0)
        let inputRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48000.0
        let step = inputRate / 16000.0

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 512, format: hwFormat) { [weak self] buffer, _ in
            guard let self, self.isRunning else { return }
            guard let floatPtr = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            self.lastAudioTapAt = CFAbsoluteTimeGetCurrent()

            let inCount = Int(buffer.frameLength)
            let outCount = max(1, Int(Double(inCount) / step))
            var hpFloats = [Float](repeating: 0, count: outCount)
            var rawSumSq: Float = 0

            // Stage 1: Anti-Aliased 5-Tap FIR Low-Pass Downsampler (48kHz -> 16kHz) + 100Hz High-Pass Filter
            // Eliminates 8-24kHz aliasing distortion that previously garbled Italian consonants in noisy rooms!
            var prevIn = self.hpPrevIn
            var prevOut = self.hpPrevOut
            let lastValid = inCount - 1
            for i in 0..<outCount {
                let center = Int(Double(i) * step)
                let i_m2 = max(0, min(lastValid, center - 2))
                let i_m1 = max(0, min(lastValid, center - 1))
                let i_0  = max(0, min(lastValid, center))
                let i_p1 = max(0, min(lastValid, center + 1))
                let i_p2 = max(0, min(lastValid, center + 2))
                let x = 0.10 * floatPtr[i_m2]
                    + 0.20 * floatPtr[i_m1]
                    + 0.40 * floatPtr[i_0]
                    + 0.20 * floatPtr[i_p1]
                    + 0.10 * floatPtr[i_p2]

                let y = 0.96 * (prevOut + x - prevIn)
                prevIn = x
                prevOut = y
                hpFloats[i] = y
                rawSumSq += y * y
            }
            self.hpPrevIn = prevIn
            self.hpPrevOut = prevOut

            let rawRms = sqrt(rawSumSq / Float(outCount))

            // Stage 2: Noise-Floor-Aware Clean Linear AGC (ZERO nonlinear tanh distortion!)
            // Tracks ambient room noise floor so steady street/classroom chatter is NEVER pumped up,
            // while distant voices above the noise floor receive clean, crisp linear gain up to 5.5x.
            if rawRms < self.noiseFloorRms {
                self.noiseFloorRms = self.noiseFloorRms * 0.92 + rawRms * 0.08
            } else {
                self.noiseFloorRms = self.noiseFloorRms * 0.996 + rawRms * 0.004
            }
            self.noiseFloorRms = max(0.0008, min(0.035, self.noiseFloorRms))

            let isSpeechAboveNoise = rawRms > max(0.0018, self.noiseFloorRms * 1.45)
            let targetRms: Float = 0.10
            if isSpeechAboveNoise {
                let desiredGain = min(5.5, max(1.0, targetRms / rawRms))
                let alpha: Float = desiredGain < self.agcGain ? 0.35 : 0.06
                self.agcGain = self.agcGain + alpha * (desiredGain - self.agcGain)
                self.voiceBuffersSinceTranscript += 1
                self.silentBuffersInRow = 0
            } else {
                // Gently relax gain during noise/silence so background noise stays quiet
                self.agcGain = self.agcGain + 0.03 * (1.2 - self.agcGain)
                self.silentBuffersInRow += 1
            }

            let gain = self.agcGain
            var pcm16 = [Int16](repeating: 0, count: outCount)
            var floats = [Float](repeating: 0, count: outCount)
            var outSumSq: Float = 0

            for i in 0..<outCount {
                let linear = hpFloats[i] * gain
                // Clean linear region [-0.88, 0.88] with gentle peak protection only above 0.88 (preserves neural ASR fidelity!)
                let sample: Float
                if linear > 0.88 {
                    sample = 0.88 + 0.12 * tanhf((linear - 0.88) / 0.12)
                } else if linear < -0.88 {
                    sample = -0.88 - 0.12 * tanhf((-linear - 0.88) / 0.12)
                } else {
                    sample = linear
                }
                floats[i] = sample
                outSumSq += sample * sample
                pcm16[i] = Int16(max(-1.0, min(1.0, sample)) * 32767.0)
            }
            let outRms = sqrt(outSumSq / Float(outCount))
            // Throttle UI audio meter updates to ~12fps so SwiftUI never lags during 2-hour lectures!
            let nowTime = CFAbsoluteTimeGetCurrent()
            if nowTime - self.lastLevelDispatchAt >= 0.08 {
                self.lastLevelDispatchAt = nowTime
                DispatchQueue.main.async { self.onLevel?(outRms) }
            }

            if self.isRecordingAudioToFile {
                self.audioWriter.append(samples: floats)
            }

            if self.activeBackend == .cloudDeepgram {
                let data = pcm16.withUnsafeBufferPointer { Data(buffer: $0) }
                self.deepgram.sendPCM16(data)
            } else if self.activeBackend == .localWhisper {
                self.ingestWhisperSamples(floats, rms: outRms)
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
        whisperDecodingBusy = false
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
            let manager = self.whisperManager
            Task.detached(priority: .userInitiated) { [weak self] in
                let text = await manager?.transcribeChunk(samples: audioChunk, languageCode: langCode)
                guard let self else { return }
                if !isFinalDecode {
                    self.bufferLock.lock()
                    self.whisperDecodingBusy = false
                    self.bufferLock.unlock()
                }
                guard let text, !text.isEmpty, self.isRunning, self.activeBackend == .localWhisper else { return }
                DispatchQueue.main.async {
                    if isFinalDecode {
                        self.onFinal?(text)
                    } else {
                        self.onInterim?(text)
                    }
                }
            }
        }
    }

    func stop(onRecordingFinished: ((String?) -> Void)? = nil) {
        isRunning = false
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        deepgram.disconnect(notify: false)
        appleFallback.stop()
        stopSharedAudioEngine()
        clearWhisperBuffer()
        setBackend(.idle)
        if isRecordingAudioToFile {
            isRecordingAudioToFile = false
            audioWriter.finish { savedName in
                onRecordingFinished?(savedName)
            }
        } else {
            onRecordingFinished?(nil)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        DispatchQueue.main.async { self.onLevel?(0) }
    }
}
