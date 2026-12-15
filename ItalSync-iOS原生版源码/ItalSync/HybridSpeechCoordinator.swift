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
    private var isDeepgramSocketConnected = false
    private var reconnectTimer: Timer?
    private var watchdogTimer: Timer?
    private var lastTranscriptAt: Date = Date()
    private var lastConnectedAt: Date = Date()
    private let statsLock = NSLock()
    private var lastAudioTapAt: CFAbsoluteTime = 0
    private var silentBuffersInRow: Int = 0
    private var voiceBuffersSinceTranscript: Int = 0
    private let audioWriter = LectureAudioWriter()
    private var isRecordingAudioToFile: Bool = false

    // Studio-Grade Lecture Hall DSP (120Hz De-Boom HPF + Consonant Clarity Pre-Emphasis + Anti-Reverb-Pumping Leveler)
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0
    private var preEmphPrev: Float = 0
    private var ambientNoiseFloor: Float = 0.0025
    private var agcGain: Float = 5.0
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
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

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard isRunning,
              let info = notification.userInfo,
              let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable, .override, .wakeFromSleep:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.isRunning else { return }
                if self.activeBackend == .cloudDeepgram || self.activeBackend == .localWhisper {
                    self.startSharedAudioEngine()
                }
            }
        default:
            break
        }
    }

    private func resetSpeechStats(touchTapTime: Bool = false) {
        statsLock.lock()
        voiceBuffersSinceTranscript = 0
        silentBuffersInRow = 0
        if touchTapTime {
            lastAudioTapAt = CFAbsoluteTimeGetCurrent()
        }
        statsLock.unlock()
    }

    private func wireCallbacks() {
        deepgram.onConnected = { [weak self] in
            guard let self, self.isRunning else { return }
            self.isDeepgramSocketConnected = true
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = nil
            self.lastConnectedAt = Date()
            self.lastTranscriptAt = Date()
            self.resetSpeechStats()
            self.stopAppleFallbackIfNeeded(deactivateSession: false)
            self.clearWhisperBuffer()
            self.ensureSharedAudioEngineRunning()
            self.setBackend(.cloudDeepgram)
        }
        deepgram.onInterim = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.lastTranscriptAt = Date()
            self.statsLock.lock()
            self.voiceBuffersSinceTranscript = 0
            self.statsLock.unlock()
            self.onInterim?(text)
        }
        deepgram.onFinal = { [weak self] text in
            guard let self, self.activeBackend == .cloudDeepgram else { return }
            self.lastTranscriptAt = Date()
            self.statsLock.lock()
            self.voiceBuffersSinceTranscript = 0
            self.statsLock.unlock()
            self.onFinal?(text)
        }
        deepgram.onDisconnected = { [weak self] reason in
            guard let self, self.isRunning else { return }
            self.isDeepgramSocketConnected = false
            if self.currentMode == .autoHybrid {
                self.onError?("Deepgram 不可用(\(reason ?? "网络波动"))，已切本地，正在自动重连…")
                self.switchToLocalOffline()
                self.scheduleDeepgramReconnect()
            } else if self.currentMode == .cloudDeepgram {
                let detail = reason.map { " (\($0))" } ?? ""
                self.onError?("Deepgram 连接中断\(detail)，正在自动重连…")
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
        appleFallback.onAudio16k = { [weak self] samples in
            guard let self, self.activeBackend == .localApple, self.isRecordingAudioToFile else { return }
            self.audioWriter.append(samples: samples)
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
        self.isDeepgramSocketConnected = false
        self.lastTranscriptAt = Date()
        self.lastConnectedAt = Date()
        self.resetSpeechStats(touchTapTime: true)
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
                self.stopAppleFallbackIfNeeded(deactivateSession: false)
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
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, self.isNetworkOnline, !self.isDeepgramSocketConnected else { return }
            self.deepgram.connect(apiKey: self.deepgramKey, direction: self.currentDirection, keyterms: self.activeKeyterms)
        }
    }

    private func setBackend(_ badge: ActiveEngineBadge) {
        activeBackend = badge
        DispatchQueue.main.async {
            self.onBackendChange?(badge)
        }
    }

    private func stopAppleFallbackIfNeeded(deactivateSession: Bool = true) {
        if activeBackend == .localApple {
            appleFallback.stop(deactivateSession: deactivateSession)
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

            self.statsLock.lock()
            let lastTap = self.lastAudioTapAt
            let voiceBufs = self.voiceBuffersSinceTranscript
            let silentBufs = self.silentBuffersInRow
            self.statsLock.unlock()

            // 1. Detect silent iOS AVAudioEngine stall (even if `audioEngine.isRunning` still claims true!)
            if self.activeBackend == .cloudDeepgram || self.activeBackend == .localWhisper {
                if !self.audioEngine.isRunning || (nowMono - lastTap) > 4.5 {
                    self.startSharedAudioEngine()
                }
            }

            // 2. Accurate Zombie WebSocket Recovery:
            //    Only triggers after genuine sustained foreground speech (>1.3s above ambient noise floor)
            //    with 25s of zero Deepgram responses — NEVER false-triggers on quiet classroom pauses!
            if self.activeBackend == .cloudDeepgram &&
                self.isDeepgramSocketConnected &&
                self.isNetworkOnline &&
                !self.deepgramKey.isEmpty {
                let stalledDuringSpeech = voiceBufs >= 120 &&
                    nowDate.timeIntervalSince(self.lastTranscriptAt) > 25.0
                // 3. Proactive seamless NAT refresh after 28 minutes ONLY during a quiet pause (>1.5s silence)
                let proactiveSilentRefresh = nowDate.timeIntervalSince(self.lastConnectedAt) > 1680.0 &&
                    silentBufs >= 120

                if stalledDuringSpeech || proactiveSilentRefresh {
                    self.lastTranscriptAt = nowDate
                    self.lastConnectedAt = nowDate
                    self.resetSpeechStats()
                    if stalledDuringSpeech {
                        self.startSharedAudioEngine()
                    }
                    self.deepgram.connect(
                        apiKey: self.deepgramKey,
                        direction: self.currentDirection,
                        keyterms: self.activeKeyterms
                    )
                }
            }
        }
    }

    private func configureFarFieldLectureMic(session: AVAudioSession) {
        // Respect wired external / USB-C / headset mics if plugged in; otherwise select built-in omnidirectional mic
        // (avoids `.front + .cardioid` pointing straight at the ceiling when iPhone lies flat on a classroom desk).
        let inputs = session.availableInputs ?? []
        let hasExternalWiredMic = inputs.contains {
            $0.portType == .usbAudio || $0.portType == .lineIn || $0.portType == .headsetMic
        }
        guard !hasExternalWiredMic,
              let builtInMic = inputs.first(where: { $0.portType == .builtInMic }) else { return }
        try? session.setPreferredInput(builtInMic)
        if let sources = builtInMic.dataSources, !sources.isEmpty {
            let omniSource = sources.first(where: { $0.supportedPolarPatterns?.contains(.omnidirectional) == true })
                ?? sources.first(where: { $0.orientation == .bottom })
                ?? sources.first
            if let src = omniSource {
                if src.supportedPolarPatterns?.contains(.omnidirectional) == true {
                    try? src.setPreferredPolarPattern(.omnidirectional)
                }
                try? builtInMic.setPreferredDataSource(src)
            }
        }
    }

    private func startSharedAudioEngine() {
        stopSharedAudioEngine()
        hpPrevIn = 0
        hpPrevOut = 0
        preEmphPrev = 0
        ambientNoiseFloor = 0.0025
        agcGain = 5.0
        do {
            let session = AVAudioSession.sharedInstance()
            // Default: `.measurement` bypasses Apple's aggressive near-field voice gating so distant voices
            // in reverberant Italian stone lecture halls are NEVER muted or swallowed!
            // Optional: `.voiceChat` + VPIO for close-range noisy cafés (< 1m).
            let audioMode: AVAudioSession.Mode = useStrongVoiceIsolation ? .voiceChat : .measurement
            try session.setCategory(
                .playAndRecord,
                mode: audioMode,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
            )
            if !useStrongVoiceIsolation {
                configureFarFieldLectureMic(session: session)
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            // MUST set hardware input gain AFTER `setActive(true)` so iOS doesn't reset it on activation!
            if !useStrongVoiceIsolation && session.isInputGainSettable {
                try? session.setInputGain(1.0)
            }
        } catch {
            onError?("音频会话启动失败：\(error.localizedDescription)")
            return
        }

        installSharedAudioTap()
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            // Cleanly reset CoreAudio graph once on hardware sample-rate / route mismatch errors
            audioEngine.stop()
            audioEngine.reset()
            installSharedAudioTap()
            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                onError?("麦克风启动失败：\(error.localizedDescription)")
            }
        }
    }

    private func installSharedAudioTap() {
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
            let nowTime = CFAbsoluteTimeGetCurrent()

            let inCount = Int(buffer.frameLength)
            let outCount = max(1, Int(Double(inCount) / step))
            var cleanFloats = [Float](repeating: 0, count: outCount)
            var rawSumSq: Float = 0

            // Stage 1: Anti-Aliased 5-Tap FIR Low-Pass Downsampler (48kHz -> 16kHz)
            //        + 120Hz De-Boom High-Pass Filter (preserves male/female Italian voices while cutting hall bass boom)
            //        + Gentle Consonant Presence Pre-Emphasis (lifts 2-5kHz consonants above muddy stone-hall reverb!)
            var prevIn = self.hpPrevIn
            var prevOut = self.hpPrevOut
            var prevPre = self.preEmphPrev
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

                // 120Hz HPF at 16kHz (a = 0.955) removes room rumble & desk thumps without thinning vocal pitch
                let y = 0.955 * (prevOut + x - prevIn)
                prevIn = x
                prevOut = y

                // Gentle presence tilt (0.35): boosts distant Italian consonants cleanly above low-mid room reverb
                let z = y - 0.35 * prevPre
                prevPre = y

                cleanFloats[i] = z
                rawSumSq += z * z
            }
            self.hpPrevIn = prevIn
            self.hpPrevOut = prevOut
            self.preEmphPrev = prevPre

            let rawRms = sqrt(rawSumSq / Float(outCount))

            // Track slow ambient noise floor (drops fast in quiet moments, rises very slowly so speech doesn't raise it)
            if rawRms < self.ambientNoiseFloor {
                self.ambientNoiseFloor = self.ambientNoiseFloor * 0.92 + rawRms * 0.08
            } else {
                self.ambientNoiseFloor = min(0.03, self.ambientNoiseFloor * 0.997 + rawRms * 0.003)
            }
            let isClearSpeechBurst = rawRms > max(0.0055, self.ambientNoiseFloor * 2.2)

            self.statsLock.lock()
            self.lastAudioTapAt = nowTime
            if isClearSpeechBurst {
                self.voiceBuffersSinceTranscript += 1
                self.silentBuffersInRow = 0
            } else if rawRms < max(0.0025, self.ambientNoiseFloor * 1.4) {
                self.silentBuffersInRow += 1
            }
            self.statsLock.unlock()

            // Stage 2: Anti-Reverb-Pumping Broadcast Speech Leveler (up to +27 dB / 24x clean gain)
            // Fast attack (0.28, ~35ms) prevents clipping on loud coughs/desk knocks;
            // SLOW release (0.012, ~0.9s) tracks distant professor volume WITHOUT pumping up reverb tails between words!
            let targetRms: Float = 0.16
            if rawRms > 0.0008 {
                let desiredGain = min(24.0, max(1.0, targetRms / rawRms))
                let alpha: Float = desiredGain < self.agcGain ? 0.28 : 0.012
                self.agcGain = self.agcGain + alpha * (desiredGain - self.agcGain)
            } else {
                self.agcGain = self.agcGain + 0.008 * (4.0 - self.agcGain)
            }

            let gain = self.agcGain
            var pcm16 = [Int16](repeating: 0, count: outCount)
            var floats = [Float](repeating: 0, count: outCount)
            var outSumSq: Float = 0

            for i in 0..<outCount {
                let linear = cleanFloats[i] * gain
                // Clean linear region [-0.88, 0.88] with gentle peak protection only above 0.88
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
        isDeepgramSocketConnected = false
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        deepgram.disconnect(notify: false)
        appleFallback.stop(deactivateSession: false)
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
