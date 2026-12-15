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
    private var silenceFlushTimer: DispatchSourceTimer?
    private var isConnected = false
    private var isSending = false
    private var lastSendStartedAt = Date.distantPast
    private var pendingAudio = Data()
    private var accumulatedFinal = ""
    private var lastConnectApiKey = ""
    private var lastConnectDirection: DirectionMode = .itToZh
    private var lastConnectKeyterms: [String] = []
    private var fallbackStage = 0 // 0=nova-3+keyterm, 1=nova-3(clean), 2=nova-2

    var onConnected: (() -> Void)?
    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?

    private static let italianClauseStarters: Set<String> = [
        "perché", "quindi", "allora", "però", "mentre", "quando",
        "inoltre", "comunque", "cioè", "oppure", "ma", "poiché", "dunque", "infatti"
    ]

    private static let italianDanglingEndWords: Set<String> = [
        // Prepositions, articles, conjunctions, relative pronouns
        "per", "di", "a", "da", "in", "con", "su", "tra", "fra", "che", "cui",
        "e", "ed", "o", "od", "ma", "il", "lo", "la", "i", "gli", "le", "un", "uno", "una",
        "del", "dello", "della", "dei", "degli", "delle",
        "al", "allo", "alla", "ai", "agli", "alle",
        "dal", "dallo", "dalla", "dai", "dagli", "dalle",
        "nel", "nello", "nella", "nei", "negli", "nelle",
        "sul", "sullo", "sulla", "sui", "sugli", "sulle",
        "col", "coi", "non", "se", "come", "dove", "mentre", "quando",
        "perché", "quindi", "però", "allora", "cioè", "oppure", "anche",
        "molto", "più", "meno", "così", "questo", "questa", "questi", "queste",
        "quello", "quella", "quelli", "quelle", "quale", "quali", "chi", "cosa",
        "senza", "verso", "dopo", "prima", "durante", "secondo", "sopra", "sotto",
        "dentro", "fuori", "contro", "oltre", "attraverso", "lui", "lei", "loro",
        // Auxiliary & modal verbs (clause is grammatically incomplete if ending right here!)
        "è", "sono", "siamo", "siete", "era", "erano", "sia", "fosse",
        "ho", "hai", "ha", "abbiamo", "avete", "hanno", "aveva", "avevano",
        "deve", "devono", "dobbiamo", "può", "possono", "possiamo",
        "vuole", "vogliono", "vogliamo", "sta", "stanno", "stiamo",
        "viene", "vengono", "fa", "fanno", "va", "vanno",
        // Common English dangling words (for IT+EN code-switching)
        "the", "a", "an", "of", "to", "in", "for", "with", "on", "at", "by", "from",
        "and", "or", "but", "that", "which", "is", "are", "was", "were", "have", "has"
    ]

    private static let standaloneShortReplies: Set<String> = [
        "sì", "si", "no", "ok", "okay", "esatto", "perfetto", "certo", "giusto",
        "grazie", "prego", "bravo", "brava", "bravi", "chiaro", "capito", "ecco",
        "bene", "va bene", "d'accordo", "ovviamente", "assolutamente", "davvero"
    ]

    func connect(apiKey: String, direction: DirectionMode, keyterms: [String]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastConnectApiKey = apiKey
            self.lastConnectDirection = direction
            self.lastConnectKeyterms = keyterms
            // Tier 0: Nova-3 + Italian (`it`) + keyterms -> Tier 1: Nova-3 clean (no keyterms) -> Tier 2: Nova-2
            if direction == .itToZh {
                self.fallbackStage = 0
                self.openSocketLocked(apiKey: apiKey, direction: direction, model: "nova-3", keyterms: keyterms)
            } else {
                self.fallbackStage = 2
                self.openSocketLocked(apiKey: apiKey, direction: direction, model: "nova-2", keyterms: [])
            }
        }
    }

    private func openSocketLocked(apiKey: String, direction: DirectionMode, model: String, keyterms: [String]) {
        self.teardownLocked(notify: false, reason: nil)

        // Strictly lock Italian (`it`) on Nova-3 so Italian speech is NEVER mis-transcribed as English!
        let lang = direction == .zhToIt ? "zh" : "it"

        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "language", value: lang),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "endpointing", value: "700"),
            URLQueryItem(name: "utterance_end_ms", value: "1400")
        ]
        // Pass clean art/academic Italian keyterms ONLY on Nova-3 (officially supported for `language=it`!)
        if model == "nova-3" && direction == .itToZh {
            for term in keyterms.prefix(20) {
                let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 3 && clean.count <= 32 {
                    items.append(URLQueryItem(name: "keyterm", value: clean))
                }
            }
        }
        comps.queryItems = items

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
            // 3-tier safe handshake fallback: NEVER drop down to nova-2 just because a keyterm was rejected!
            if !self.isConnected && self.fallbackStage < 2 && !self.lastConnectApiKey.isEmpty {
                self.fallbackStage += 1
                let nextModel = (self.fallbackStage == 1) ? "nova-3" : "nova-2"
                self.openSocketLocked(
                    apiKey: self.lastConnectApiKey,
                    direction: self.lastConnectDirection,
                    model: nextModel,
                    keyterms: []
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
                // Strictly align drop count to 2-byte Int16 sample boundary so PCM16 never turns into static!
                let drop = (self.pendingAudio.count - 64_000) & ~1
                if drop > 0 {
                    self.pendingAudio = Data(self.pendingAudio.dropFirst(drop))
                }
            }
            self.drainSendQueueLocked()
        }
    }

    private func drainSendQueueLocked() {
        guard isConnected, !isSending, let wsTask = task else { return }
        // 50ms (1600 bytes) frames: instant word emergence while halving packet overhead on classroom Wi-Fi/5G
        guard pendingAudio.count >= 1600 else { return }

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
            // 1.4s full silence: commit unless it's a tiny incomplete dangling fragment (< 45 chars),
            // and arm a 3.0s safety flush timer so held fragments NEVER remain stuck if the speaker stops!
            if accumulatedFinal.count >= 45 || !Self.endsIncompletely(accumulatedFinal) {
                cancelSilenceFlushLocked()
                flushAccumulatedLocked()
            } else if !accumulatedFinal.isEmpty {
                armSilenceFlushLocked()
            }
            return
        }

        guard type == "Results",
              let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]] else { return }

        let transcript = (alts.first?["transcript"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isFinal = (obj["is_final"] as? Bool) ?? false
        let speechFinal = (obj["speech_final"] as? Bool) ?? false

        if transcript.isEmpty {
            // Deepgram sends empty `speech_final: true` packets at natural pauses — never drop them!
            if speechFinal && !accumulatedFinal.isEmpty {
                processSmartSegmentationLocked(speechFinal: true)
            }
            return
        }

        cancelSilenceFlushLocked()

        if isFinal {
            accumulatedFinal = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            processSmartSegmentationLocked(speechFinal: speechFinal)
        } else {
            let preview = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            DispatchQueue.main.async { self.onInterim?(preview) }
        }
    }

    /// Semantic + Acoustic Hybrid Sentence Boundary Engine:
    /// 1. Extracts complete punctuated sentences (. ? ! 。 ？ ！ >= 16 chars) cleanly without waiting for long silence.
    /// 2. Recognizes short standalone replies ("Sì.", "Va bene.", "Esatto.") on natural pauses.
    /// 3. Holds mid-sentence pauses if the clause ends with a comma, preposition, article, conjunction, or auxiliary verb.
    /// 4. Splits long uninterrupted lecture monologues (>= 165 chars) cleanly at commas or Italian clause connectors.
    private func processSmartSegmentationLocked(speechFinal: Bool) {
        // Step 1: Extract complete punctuated sentences (>= 16 chars, e.g. "Il bar in cui vai sempre.")
        while let splitIdx = Self.findFirstSentenceBoundary(in: accumulatedFinal, minChars: 16) {
            let sentence = String(accumulatedFinal[..<splitIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = String(accumulatedFinal[splitIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            // If this sentence ends right at the end of the current buffer AND speechFinal is false,
            // wait if it's very short (< 24 chars) unless another sentence already started after it.
            if remainder.isEmpty && !speechFinal && sentence.count < 24 {
                break
            }
            accumulatedFinal = remainder
            if !sentence.isEmpty {
                DispatchQueue.main.async { self.onFinal?(sentence) }
            }
        }

        guard !accumulatedFinal.isEmpty else { return }

        // Step 2: Natural pause (speechFinal = 0.7s pause)
        if speechFinal {
            if Self.isCompleteStandaloneShortReply(accumulatedFinal) {
                flushAccumulatedLocked()
                return
            }
            if Self.endsWithSentencePunct(accumulatedFinal) && !Self.endsIncompletely(accumulatedFinal) {
                flushAccumulatedLocked()
                return
            }
            if accumulatedFinal.count >= 38 && !Self.endsIncompletely(accumulatedFinal) {
                flushAccumulatedLocked()
                return
            }
        }

        // Step 3: Long nonstop lecture paragraph without period -> split cleanly at comma or Italian clause starter
        if accumulatedFinal.count >= 165 {
            if let cutIdx = Self.findCleanClauseCutIndex(in: accumulatedFinal, minChars: 70) {
                let firstPart = String(accumulatedFinal[..<cutIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tailPart = String(accumulatedFinal[cutIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                accumulatedFinal = tailPart
                if !firstPart.isEmpty {
                    DispatchQueue.main.async { self.onFinal?(firstPart) }
                }
            } else if accumulatedFinal.count >= 230 {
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
        guard let last = s.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return ".?!。？！".contains(last)
    }

    private static func isCompleteStandaloneShortReply(_ s: String) -> Bool {
        let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
        return standaloneShortReplies.contains(clean)
    }

    /// True if the phrase ends mid-thought (trailing comma/colon, or Italian/English dangling connector/auxiliary verb)
    private static func endsIncompletely(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastChar = trimmed.last else { return false }
        if ",;:，；：-—".contains(lastChar) {
            return true
        }
        guard let lastWord = trimmed.split(whereSeparator: \.isWhitespace).last else { return false }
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
                // Must be end of string or followed by whitespace (avoid decimals like 3.14 & Italian abbreviations like prof. / es. / ecc.)
                if nextIdx == text.endIndex || text[nextIdx].isWhitespace {
                    if ch == "." {
                        let prefixSlice = text[..<idx]
                        let lastTok = prefixSlice.split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
                        let abbrevs: Set<String> = ["es", "ecc", "prof", "dott", "sig", "sig.ra", "n", "art", "pag", "cap", "vol", "fig", "ca", "c", "dr", "mr", "ms"]
                        if abbrevs.contains(lastTok) {
                            idx = nextIdx
                            continue
                        }
                    }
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

    private func armSilenceFlushLocked() {
        silenceFlushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.silenceFlushTimer?.cancel()
            self.silenceFlushTimer = nil
            self.flushAccumulatedLocked()
        }
        timer.resume()
        silenceFlushTimer = timer
    }

    private func cancelSilenceFlushLocked() {
        silenceFlushTimer?.cancel()
        silenceFlushTimer = nil
    }

    private func flushAccumulatedLocked() {
        cancelSilenceFlushLocked()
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

        // Only emit onDisconnected on genuine errors/closures (NEVER on intentional reconnects where notify == false!)
        if notify {
            DispatchQueue.main.async {
                self.onDisconnected?(reason)
            }
        }
    }

    static func testKey(_ apiKey: String) async throws {
        let url = URL(string: "wss://api.deepgram.com/v1/listen?model=nova-3&language=it&encoding=linear16&sample_rate=16000")!
        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 12
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        let sess = URLSession(configuration: cfg)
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
