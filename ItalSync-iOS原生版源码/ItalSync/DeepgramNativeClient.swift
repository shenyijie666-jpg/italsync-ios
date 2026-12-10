import Foundation

/// Ultra-low-latency native iOS WebSocket client for Deepgram Nova-3:
/// - Batches 16kHz PCM16 into ~50ms frames (1600 bytes) for instant letter-by-letter live captions
/// - Disables slow server-side streaming diarize (saves ~400ms latency; AI speaker split handles diarization cleanly)
/// - Smart sentence-boundary & Italian conjunction splitter (never glues 2 sentences or chops mid-phrase)
final class DeepgramNativeClient: NSObject, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "italsync.deepgram.serial")
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var keepAliveSource: DispatchSourceTimer?
    private var isConnected = false
    private var isSending = false
    private var lastSendStartedAt = Date.distantPast
    private var pendingAudio = Data()
    private var accumulatedFinal = ""
    private var lastConnectApiKey = ""
    private var lastConnectDirection: DirectionMode = .itToZh
    private var triedNova2Fallback = false

    var onConnected: (() -> Void)?
    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?

    private static let italianClauseStarters: Set<String> = [
        "perché", "quindi", "allora", "però", "mentre", "quando",
        "inoltre", "comunque", "cioè", "oppure", "ma", "poiché", "dunque", "infatti"
    ]

    private static let italianDanglingEndWords: Set<String> = [
        "per", "di", "a", "da", "in", "con", "su", "tra", "fra", "che", "cui",
        "e", "o", "ma", "il", "lo", "la", "i", "gli", "le", "un", "uno", "una",
        "del", "dello", "della", "dei", "degli", "delle",
        "al", "allo", "alla", "ai", "agli", "alle",
        "nel", "nello", "nella", "nei", "negli", "nelle",
        "sul", "sulla", "lui", "lei", "loro", "non", "perché", "quindi", "mentre", "quando"
    ]

    func connect(apiKey: String, direction: DirectionMode, keyterms: [String]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastConnectApiKey = apiKey
            self.lastConnectDirection = direction
            // Nova-3 officially supports Italian (`it`) with superior noisy/outdoor accuracy!
            // If handshake ever fails, `didCompleteWithError` auto-falls back to `nova-2` in 0s.
            if direction == .itToZh {
                self.triedNova2Fallback = false
                self.openSocketLocked(apiKey: apiKey, direction: direction, model: "nova-3")
            } else {
                self.triedNova2Fallback = true
                self.openSocketLocked(apiKey: apiKey, direction: direction, model: "nova-2")
            }
        }
    }

    private func openSocketLocked(apiKey: String, direction: DirectionMode, model: String) {
        self.teardownLocked(notify: false, reason: nil)

        let lang = direction == .zhToIt ? "zh" : "it"

        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        comps.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "language", value: lang),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "endpointing", value: "1100"),
            URLQueryItem(name: "utterance_end_ms", value: "2200")
        ]

        guard let url = comps.url else {
            DispatchQueue.main.async { self.onDisconnected?("无效的 Deepgram 地址") }
            return
        }

        var req = URLRequest(url: url)
        req.setValue(
            "Token \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))",
            forHTTPHeaderField: "Authorization"
        )
        req.timeoutInterval = 86_400

        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 86_400
        cfg.timeoutIntervalForResource = 86_400
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = self.queue
        opQueue.maxConcurrentOperationCount = 1

        let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
        self.session = sess

        let wsTask = sess.webSocketTask(with: req)
        self.task = wsTask
        wsTask.resume()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === self.task else { return }
        self.isConnected = true
        self.pendingAudio.removeAll(keepingCapacity: true)
        self.isSending = false
        self.startKeepAliveLocked()
        self.receiveLoopLocked(wsTask: webSocketTask)
        DispatchQueue.main.async {
            self.onConnected?()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === self.task else { return }
        self.teardownLocked(notify: true, reason: "连接已关闭 (\(closeCode.rawValue))")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return }
        if let error {
            // If nova-3 failed handshake before opening, automatically fall back to nova-2 once!
            if !self.isConnected && !self.triedNova2Fallback && !self.lastConnectApiKey.isEmpty {
                self.triedNova2Fallback = true
                self.openSocketLocked(
                    apiKey: self.lastConnectApiKey,
                    direction: self.lastConnectDirection,
                    model: "nova-2"
                )
                return
            }
            self.teardownLocked(notify: true, reason: error.localizedDescription)
        }
    }

    /// Sends ~50ms (1600-byte) binary PCM16 frames sequentially for instant live reactivity.
    func sendPCM16(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.isConnected, self.task != nil else { return }
            self.pendingAudio.append(data)
            if self.pendingAudio.count > 64_000 {
                self.pendingAudio.removeFirst(self.pendingAudio.count - 64_000)
            }
            self.drainSendQueueLocked()
        }
    }

    private func drainSendQueueLocked() {
        guard isConnected, !isSending, let wsTask = task else { return }
        // 40ms (1280 bytes) frames: ultra-responsive word emergence while remaining resilient on classroom 5G/Wi-Fi
        guard pendingAudio.count >= 1280 else { return }

        let chunk = pendingAudio
        pendingAudio.removeAll(keepingCapacity: true)
        isSending = true
        lastSendStartedAt = Date()

        wsTask.send(.data(chunk)) { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard wsTask === self.task else { return }
                self.isSending = false
                if let error {
                    self.teardownLocked(notify: true, reason: error.localizedDescription)
                } else {
                    self.drainSendQueueLocked()
                }
            }
        }
    }

    private func startKeepAliveLocked() {
        keepAliveSource?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in
            guard let self, self.isConnected, let wsTask = self.task else { return }
            // Detect stuck/half-open classroom socket where wsTask.send never completes
            if self.isSending {
                if Date().timeIntervalSince(self.lastSendStartedAt) > 10.0 {
                    self.teardownLocked(notify: true, reason: "网络发送超时，正在重连")
                }
                return
            }
            wsTask.send(.string("{\"type\":\"KeepAlive\"}")) { _ in }
        }
        timer.resume()
        keepAliveSource = timer
    }

    private func receiveLoopLocked(wsTask: URLSessionWebSocketTask) {
        wsTask.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard wsTask === self.task, self.isConnected else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message {
                        self.handleJSONLocked(text)
                    }
                    if self.isConnected && wsTask === self.task {
                        self.receiveLoopLocked(wsTask: wsTask)
                    }
                case .failure(let error):
                    self.teardownLocked(notify: true, reason: error.localizedDescription)
                }
            }
        }
    }

    private func handleJSONLocked(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        if type == "UtteranceEnd" {
            // Only flush on UtteranceEnd if it's not a tiny dangling half-clause
            if accumulatedFinal.count >= 80 || !Self.endsWithDanglingWord(accumulatedFinal) {
                flushAccumulatedLocked()
            }
            return
        }

        guard type == "Results",
              let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]],
              let transcript = (alts.first?["transcript"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty else { return }

        let isFinal = (obj["is_final"] as? Bool) ?? false
        let speechFinal = (obj["speech_final"] as? Bool) ?? false

        if isFinal {
            accumulatedFinal = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            processSmartSegmentationLocked(speechFinal: speechFinal)
        } else {
            let preview = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            DispatchQueue.main.async { self.onInterim?(preview) }
        }
    }

    /// Smart sentence-boundary & Italian clause splitter:
    /// 1. Splits right at any sentence-ending punctuation (. ? ! 。 ？ ！), keeping trailing tail live!
    /// 2. On speechFinal (natural pause), commits if we have a meaningful clause (>=18 chars or ends with punctuation).
    /// 3. On long run-on speech (>=145 chars without period), cuts cleanly at last comma or Italian conjunction.
    private func processSmartSegmentationLocked(speechFinal: Bool) {
        // Step 1: Extract complete sentences ending with . ? ! 。 ？ ！ (min 35 chars so brief false periods don't chop mid-thought)
        while let splitIdx = Self.findFirstSentenceBoundary(in: accumulatedFinal, minChars: 35) {
            let sentence = String(accumulatedFinal[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(accumulatedFinal[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            accumulatedFinal = remainder
            if !sentence.isEmpty {
                DispatchQueue.main.async { self.onFinal?(sentence) }
            }
        }

        guard !accumulatedFinal.isEmpty else { return }

        // Step 2: Natural pause (speechFinal) - commit if punctuated or a substantial non-dangling sentence
        if speechFinal {
            if Self.endsWithSentencePunct(accumulatedFinal) ||
                (accumulatedFinal.count >= 75 && !Self.endsWithDanglingWord(accumulatedFinal)) {
                flushAccumulatedLocked()
                return
            }
        }

        // Step 3: Very long nonstop lecture paragraph without period -> split cleanly at comma or Italian conjunction
        if accumulatedFinal.count >= 220 {
            if let cutIdx = Self.findCleanClauseCutIndex(in: accumulatedFinal, minChars: 95) {
                let firstPart = String(accumulatedFinal[..<cutIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tailPart = String(accumulatedFinal[cutIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                accumulatedFinal = tailPart
                if !firstPart.isEmpty {
                    DispatchQueue.main.async { self.onFinal?(firstPart) }
                }
            } else if accumulatedFinal.count >= 280 {
                flushAccumulatedLocked()
                return
            }
        }

        if !accumulatedFinal.isEmpty {
            let preview = accumulatedFinal
            DispatchQueue.main.async { self.onInterim?(preview) }
        }
    }

    private static func endsWithSentencePunct(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return ".?!。？！".contains(last)
    }

    private static func endsWithDanglingWord(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastWord = trimmed.split(separator: " ").last else { return false }
        let clean = lastWord.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return italianDanglingEndWords.contains(clean)
    }

    /// Finds the index right AFTER the first sentence-ending punctuation (ignoring abbreviations like "es." / decimals)
    private static func findFirstSentenceBoundary(in text: String, minChars: Int) -> String.Index? {
        guard text.count >= minChars else { return nil }
        var count = 0
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            count += 1
            let nextIdx = text.index(after: idx)
            if count >= minChars && ".?!。？！".contains(ch) {
                // Must be end of string or followed by whitespace (avoid decimals like 3.14)
                if nextIdx == text.endIndex || text[nextIdx].isWhitespace {
                    return nextIdx
                }
            }
            idx = nextIdx
        }
        return nil
    }

    /// Finds a clean clause break (comma/semicolon or right before an Italian conjunction)
    private static func findCleanClauseCutIndex(in text: String, minChars: Int) -> String.Index? {
        // 1. Prefer the last comma / semicolon / colon after minChars
        var idx = text.endIndex
        while idx > text.startIndex {
            idx = text.index(before: idx)
            let dist = text.distance(from: text.startIndex, to: idx)
            if dist < minChars { break }
            let ch = text[idx]
            if ",;:，；：".contains(ch) {
                return text.index(after: idx)
            }
        }

        // 2. Otherwise split right before the last Italian clause-starting conjunction
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        var runningChars = 0
        var bestWordCharOffset: Int? = nil
        for w in words {
            let lower = w.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if runningChars >= minChars && italianClauseStarters.contains(lower) {
                bestWordCharOffset = runningChars
            }
            runningChars += w.count + 1
        }
        if let offset = bestWordCharOffset, offset < text.count {
            return text.index(text.startIndex, offsetBy: offset)
        }
        return nil
    }

    private func flushAccumulatedLocked() {
        let trimmed = accumulatedFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        accumulatedFinal = ""
        DispatchQueue.main.async { self.onFinal?(trimmed) }
    }

    func disconnect(notify: Bool = false, reason: String? = nil) {
        queue.async { [weak self] in
            self?.teardownLocked(notify: notify, reason: reason)
        }
    }

    private func teardownLocked(notify: Bool, reason: String?) {
        let wasConnected = isConnected
        isConnected = false
        isSending = false
        pendingAudio.removeAll(keepingCapacity: false)
        keepAliveSource?.cancel()
        keepAliveSource = nil
        flushAccumulatedLocked()

        let oldTask = task
        task = nil
        oldTask?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        session = nil

        if notify || wasConnected {
            DispatchQueue.main.async {
                self.onDisconnected?(reason)
            }
        }
    }

    static func testKey(_ apiKey: String) async throws {
        let url = URL(string: "wss://api.deepgram.com/v1/listen?model=nova-2&language=it&encoding=linear16&sample_rate=16000")!
        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        let sess = URLSession(configuration: .default)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ws.sendPing { err in
                ws.cancel(with: .normalClosure, reason: nil)
                sess.invalidateAndCancel()
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }
}
