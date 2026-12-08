import Foundation

/// Thread-safe, low-latency native iOS WebSocket client for Deepgram Nova-2:
/// - Serializes all state & sends on a single DispatchQueue (zero data races)
/// - Batches 16kHz PCM16 into ~75ms frames (2400 bytes) for LecSync-grade instant captioning
/// - Smart punctuation-aware segmentation
final class DeepgramNativeClient: NSObject, URLSessionWebSocketDelegate {
    private let queue = DispatchQueue(label: "italsync.deepgram.serial")
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var keepAliveSource: DispatchSourceTimer?
    private var isConnected = false
    private var isSending = false
    private var pendingAudio = Data()
    private var accumulatedFinal = ""

    var onConnected: (() -> Void)?
    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?

    func connect(apiKey: String, direction: DirectionMode, keyterms: [String]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked(notify: false, reason: nil)

            let lang = direction == .zhToIt ? "zh" : "it"
            let model = "nova-2"

            var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
            comps.queryItems = [
                URLQueryItem(name: "model", value: model),
                URLQueryItem(name: "language", value: lang),
                URLQueryItem(name: "encoding", value: "linear16"),
                URLQueryItem(name: "sample_rate", value: "16000"),
                URLQueryItem(name: "channels", value: "1"),
                URLQueryItem(name: "interim_results", value: "true"),
                URLQueryItem(name: "punctuate", value: "true"),
                URLQueryItem(name: "smart_format", value: "true"),
                URLQueryItem(name: "endpointing", value: "600"),
                URLQueryItem(name: "utterance_end_ms", value: "1000")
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
            self.teardownLocked(notify: true, reason: error.localizedDescription)
        }
    }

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
        // ~75ms at 16kHz 16-bit mono for ultra-low latency
        guard pendingAudio.count >= 2400 else { return }

        let chunk = pendingAudio
        pendingAudio.removeAll(keepingCapacity: true)
        isSending = true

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
            guard let self, self.isConnected, !self.isSending, let wsTask = self.task else { return }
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
            flushAccumulatedLocked()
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
            let endsWithSentencePunct =
                accumulatedFinal.hasSuffix(".") ||
                accumulatedFinal.hasSuffix("?") ||
                accumulatedFinal.hasSuffix("!") ||
                accumulatedFinal.hasSuffix("。") ||
                accumulatedFinal.hasSuffix("？") ||
                accumulatedFinal.hasSuffix("！")
            let endsWithClausePunct =
                accumulatedFinal.hasSuffix(",") ||
                accumulatedFinal.hasSuffix(";") ||
                accumulatedFinal.hasSuffix("，")

            if endsWithSentencePunct || speechFinal || (endsWithClausePunct && accumulatedFinal.count >= 90) || accumulatedFinal.count >= 160 {
                flushAccumulatedLocked()
            } else {
                let preview = accumulatedFinal
                DispatchQueue.main.async { self.onInterim?(preview) }
            }
        } else {
            let preview = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            DispatchQueue.main.async { self.onInterim?(preview) }
        }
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
