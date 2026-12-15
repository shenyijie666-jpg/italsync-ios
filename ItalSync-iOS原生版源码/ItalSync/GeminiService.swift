import Foundation

/// Unified AI Engine supporting BOTH Google Gemini & DeepSeek (OpenAI-compatible)
/// 1. Real-time SSE Streaming Translation (fastPreview & context-aware polish)
/// 2. Structured Lecture Notes (Summary, Outline, Key Terms, Review Questions)
/// 3. AI Classroom Q&A Tutor & Speaker Diarization
enum GeminiService {
    private static let geminiBase = "https://generativelanguage.googleapis.com/v1beta/models"
    private static let defaultDeepSeekBase = "https://api.deepseek.com/v1"

    /// Thread-safe cache of working `thinkingModeAttempt` per (baseUrl, model) so HTTP 400 fallback
    /// NEVER repeats on every live translation call (saves 300-600ms per utterance!).
    private static let thinkingCacheLock = NSLock()
    private static var thinkingAttemptCache: [String: Int] = [:]

    private static func initialThinkingAttempt(baseUrl: String, model: String) -> Int {
        let lowerModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Official DeepSeek `deepseek-chat` is natively non-thinking: skip extra thinking params immediately!
        if lowerModel == "deepseek-chat" && (lowerBase.isEmpty || lowerBase.contains("api.deepseek.com")) {
            return 3
        }
        let cacheKey = "\(lowerBase)|\(lowerModel)"
        thinkingCacheLock.lock()
        let cached = thinkingAttemptCache[cacheKey]
        thinkingCacheLock.unlock()
        return cached ?? 0
    }

    private static func rememberThinkingAttempt(_ attempt: Int, baseUrl: String, model: String) {
        let cacheKey = "\(baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        thinkingCacheLock.lock()
        thinkingAttemptCache[cacheKey] = attempt
        thinkingCacheLock.unlock()
    }

    /// Dedicated HTTP/2 keep-alive session for minimum Time-To-First-Token
    private static let fastAISession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 7
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    private static func resolveChatCompletionsURL(_ baseUrl: String) -> URL? {
        var trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { trimmed = defaultDeepSeekBase }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed.hasSuffix("/chat/completions") {
            return URL(string: trimmed)
        }
        return URL(string: "\(trimmed)/chat/completions")
    }

    static func testConnection(
        apiKey: String,
        model: String,
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1"
    ) async throws -> String {
        if provider == .deepseek {
            let text = try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: [["role": "user", "content": "Say Ciao! in 2 words."]],
                temperature: 0.1,
                maxTokens: 20,
                jsonMode: false
            )
            return text.isEmpty ? "OK" : text
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": "Say Ciao! in 2 words."]]]],
            "generationConfig": ["maxOutputTokens": 20]
        ]
        let text = try await requestGeminiText(apiKey: apiKey, model: model, body: body)
        return text.isEmpty ? "OK" : text
    }

    /// True Incremental Suffix Append: streams ONLY the new Chinese characters to append
    /// onto an already-displayed translation prefix (0ms wasted re-typing old text, 80% fewer output tokens!).
    static func streamAppendTranslate(
        apiKey: String,
        model: String,
        fullOriginal: String,
        alreadyTranslatedOriginal: String,
        alreadyDisplayedTranslation: String,
        direction: DirectionMode,
        glossary: [GlossaryItem],
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1",
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let sysPrompt = direction == .zhToIt
            ? "你是实时同传续译引擎。对比完整原文与已译部分，只输出紧接在已有意大利语译文后面的新增部分，绝对不要重复已有译文，不要引号或解释；若无需新增则输出空。"
            : "你是实时同传续译引擎。对比完整意大利语原文与屏幕已显示的简体中文，只输出紧接在已显示中文后面的新增中文译文，绝对不要重复已显示的中文，不要加引号、省略号或解释；若语义已覆盖无需新增则只输出空。"

        let lowerOrig = fullOriginal.lowercased()
        let matchedGloss = glossary.filter { lowerOrig.contains($0.italian.lowercased()) }.prefix(5)
        let glossLine = matchedGloss.isEmpty
            ? ""
            : "术语：" + matchedGloss.map { "\($0.italian)=\($0.chinese)" }.joined(separator: ";") + "\n"

        let userPayload = """
        \(glossLine)已译原文：\(alreadyTranslatedOriginal)
        完整原文：\(fullOriginal)
        已显示译文：\(alreadyDisplayedTranslation)
        仅输出追加的新增译文：
        """

        if provider == .deepseek {
            return try await streamDeepSeek(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                systemPrompt: sysPrompt,
                userText: userPayload,
                maxTokens: 64,
                temperature: 0.0,
                onToken: onToken
            )
        }

        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        guard let url = URL(string: "\(geminiBase)/\(encodedModel):streamGenerateContent?alt=sse&key=\(encodedKey)") else {
            throw NSError(domain: "AI", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效地址"])
        }

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sysPrompt]]],
            "contents": [["role": "user", "parts": [["text": userPayload]]]],
            "generationConfig": ["temperature": 0.0, "maxOutputTokens": 64]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 8

        let (bytes, response) = try await fastAISession.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw NSError(domain: "AI", code: code, userInfo: [NSLocalizedDescriptionKey: "Gemini 续译错误 (\(code))"])
        }

        var full = ""
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                  let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let delta = parts.first?["text"] as? String,
                  !delta.isEmpty else { continue }

            full += delta
            let snapshot = full.trimmingCharacters(in: .whitespacesAndNewlines)
            if !snapshot.isEmpty {
                await onToken(snapshot)
            }
        }
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Real-time SSE Streaming Translation (works identically on Gemini & DeepSeek!)
    static func streamTranslate(
        apiKey: String,
        model: String,
        original: String,
        direction: DirectionMode,
        glossary: [GlossaryItem],
        recentContext: String,
        fastPreview: Bool = false,
        lockedPrefix: String = "",
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1",
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let sysPrompt: String
        if fastPreview {
            // Static byte-identical system prompt maximizes DeepSeek automatic 90%-off Prefix Cache hits!
            sysPrompt = direction == .zhToIt
                ? "中译意，完整译出每个词与细节，禁止遗漏、思考或解释，只输出纯意大利语。"
                : "将意大利语（含夹杂英语与术语）忠实完整地口译为自然简体中文。必须译出每个实词与细节，严禁省略或概括；若提供已有译文开头请尽量沿用向后接续。只输出纯简体中文，禁止思考或解释。"
        } else {
            sysPrompt = buildLivePrompt(direction: direction, glossary: glossary, recentContext: recentContext)
        }

        let lowerOrig = original.lowercased()
        let matchedGloss = glossary.filter { lowerOrig.contains($0.italian.lowercased()) }.prefix(6)
        let glossLine = matchedGloss.isEmpty
            ? ""
            : "术语：" + matchedGloss.map { "\($0.italian)=\($0.chinese)" }.joined(separator: ";") + "\n"

        let userPayload: String
        if fastPreview {
            if !lockedPrefix.isEmpty {
                userPayload = "\(glossLine)原文：\(original)\n已有译文开头：\(lockedPrefix)\n完整译文："
            } else if !glossLine.isEmpty {
                userPayload = "\(glossLine)原文：\(original)"
            } else {
                userPayload = original
            }
        } else if !recentContext.isEmpty {
            userPayload = "\(glossLine)<context>\(String(recentContext.suffix(90)))</context>\n<translate>\(original)</translate>"
        } else if !glossLine.isEmpty {
            userPayload = "\(glossLine)<translate>\(original)</translate>"
        } else {
            userPayload = "<translate>\(original)</translate>"
        }

        if provider == .deepseek {
            return try await streamDeepSeek(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                systemPrompt: sysPrompt,
                userText: userPayload,
                maxTokens: fastPreview ? 220 : 512,
                temperature: fastPreview ? 0.0 : 0.15,
                onToken: onToken
            )
        }

        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        guard let url = URL(string: "\(geminiBase)/\(encodedModel):streamGenerateContent?alt=sse&key=\(encodedKey)") else {
            throw NSError(domain: "AI", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效地址"])
        }

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sysPrompt]]],
            "contents": [["role": "user", "parts": [["text": userPayload]]]],
            "generationConfig": ["temperature": fastPreview ? 0.0 : 0.15, "maxOutputTokens": fastPreview ? 220 : 512]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 12

        let (bytes, response) = try await fastAISession.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw NSError(domain: "AI", code: code, userInfo: [NSLocalizedDescriptionKey: "Gemini 流式翻译错误 (\(code))"])
        }

        var full = ""
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                  let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let delta = parts.first?["text"] as? String,
                  !delta.isEmpty else { continue }

            full += delta
            let snapshot = full.trimmingCharacters(in: .whitespacesAndNewlines)
            if !snapshot.isEmpty {
                await onToken(snapshot)
            }
        }
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripThinkingTags(_ text: String) -> String {
        var result = text
        while let startRange = result.range(of: "<think>") {
            if let endRange = result.range(of: "</think>", range: startRange.upperBound..<result.endIndex) {
                result.removeSubrange(startRange.lowerBound..<endRange.upperBound)
            } else {
                // Still inside an unclosed <think> block during streaming -> hide it
                result.removeSubrange(startRange.lowerBound..<result.endIndex)
                break
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func streamDeepSeek(
        apiKey: String,
        model: String,
        baseUrl: String,
        systemPrompt: String,
        userText: String,
        maxTokens: Int,
        temperature: Double = 0.1,
        thinkingModeAttempt: Int? = nil,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        guard let url = resolveChatCompletionsURL(baseUrl) else {
            throw NSError(domain: "DeepSeek", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效接口地址"])
        }

        let attempt = thinkingModeAttempt ?? initialThinkingAttempt(baseUrl: baseUrl, model: model)
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userText]
            ]
        ]
        // Send BOTH DeepSeek official `thinking` AND OpenAI-standard `reasoning_effort`
        // so gateways that silently drop non-OpenAI fields still disable thinking!
        if attempt == 0 {
            body["thinking"] = ["type": "disabled"]
            body["reasoning_effort"] = "none"
        } else if attempt == 1 {
            body["reasoning_effort"] = "none"
        } else if attempt == 2 {
            body["thinking"] = ["type": "disabled"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 12

        let (bytes, response) = try await fastAISession.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 400 && attempt < 3 {
            return try await streamDeepSeek(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                systemPrompt: systemPrompt,
                userText: userText,
                maxTokens: maxTokens,
                temperature: temperature,
                thinkingModeAttempt: attempt + 1,
                onToken: onToken
            )
        }
        guard (200...299).contains(code) else {
            throw NSError(domain: "DeepSeek", code: code, userInfo: [NSLocalizedDescriptionKey: "DeepSeek 流式翻译错误 (\(code))"])
        }
        rememberThinkingAttempt(attempt, baseUrl: baseUrl, model: model)

        var full = ""
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                  let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let deltaObj = choices.first?["delta"] as? [String: Any],
                  let delta = deltaObj["content"] as? String,
                  !delta.isEmpty else { continue }

            full += delta
            let snapshot = stripThinkingTags(full)
            if !snapshot.isEmpty {
                await onToken(snapshot)
            }
        }
        return stripThinkingTags(full)
    }

    private static func buildLivePrompt(
        direction: DirectionMode,
        glossary: [GlossaryItem],
        recentContext: String
    ) -> String {
        // Static byte-identical system prompt so finalized polish ALSO hits DeepSeek's 90%-off Prefix Cache!
        if direction == .zhToIt {
            return "将<translate>中的中文忠实完整地口译为自然地道的意大利语，严禁省略或漏翻。若有<context>仅供理解前文，绝不翻译<context>。只输出纯译文，禁止思考或引号。"
        }
        return "将<translate>中的意大利语（含夹杂英语与术语）忠实完整地口译为自然简体中文，必须译出每个实词、数字与细节，严禁省略或概括。若有<context>仅供理解前文指代，绝不翻译<context>。只输出纯简体中文，禁止思考或引号。"
    }

    static func generateLectureNotes(
        apiKey: String,
        model: String,
        title: String,
        segments: [TranscriptSegment],
        glossary: [GlossaryItem],
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1"
    ) async throws -> LectureNotes {
        // Safely represent ultra-long 2-3 hour lectures (up to 1000+ segments) without context/JSON overflow:
        // evenly sample up to 260 segments across the whole timeline and cap at ~24,000 chars.
        let selected: [(Int, TranscriptSegment)]
        if segments.count <= 260 {
            selected = segments.enumerated().map { ($0.offset, $0.element) }
        } else {
            let maxCount = 260
            let strideStep = Double(segments.count - 1) / Double(maxCount - 1)
            selected = (0..<maxCount).map { k in
                let i = min(segments.count - 1, Int(round(Double(k) * strideStep)))
                return (i, segments[i])
            }
        }
        var lines: [String] = []
        var totalChars = 0
        for (idx, s) in selected {
            let line = "\(idx + 1). [原文] \(s.original)\n   [译文] \(s.translation)"
            if totalChars + line.count > 24_000 { break }
            lines.append(line)
            totalChars += line.count + 1
        }
        let transcript = lines.joined(separator: "\n")

        let gloss = glossary.prefix(30).map { "\($0.italian)=\($0.chinese)" }.joined(separator: "; ")
        let prompt = """
        你是服务于意大利中国留学生的智能学习助手。
        请根据课程《\(title)》的双语实录，生成高质量中文结构化笔记。
        \(gloss.isEmpty ? "" : "参考词表：\(gloss)")

        课堂实录：
        \(transcript)

        请严格输出 JSON 对象，包含：
        - summary: 2~4句中文核心总结
        - outline: 数组，每项含 title 和 bullets(字符串数组)
        - keyTerms: 数组，每项含 italian, chinese, explanation
        - reviewQuestions: 字符串数组（3~5道复习思考题）
        """

        let raw: String
        if provider == .deepseek {
            raw = try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: [
                    ["role": "system", "content": "你只输出合法的 JSON 对象，不要输出 Markdown 代码块。"],
                    ["role": "user", "content": prompt]
                ],
                temperature: 0.3,
                maxTokens: 4096,
                jsonMode: true
            )
        } else {
            let body: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": [
                    "temperature": 0.3,
                    "maxOutputTokens": 4096,
                    "responseMimeType": "application/json"
                ]
            ]
            raw = try await requestGeminiText(apiKey: apiKey, model: model, body: body)
        }

        let cleaned = stripMarkdownCodeFences(raw)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "AI", code: -1, userInfo: [NSLocalizedDescriptionKey: "解析笔记 JSON 失败"])
        }

        let summary = (json["summary"] as? String) ?? "暂无总结"
        let outlineRaw = (json["outline"] as? [[String: Any]]) ?? []
        let outline = outlineRaw.map { item in
            OutlineSection(
                title: (item["title"] as? String) ?? "重点",
                bullets: (item["bullets"] as? [String]) ?? []
            )
        }
        let termsRaw = (json["keyTerms"] as? [[String: Any]]) ?? []
        let keyTerms = termsRaw.map { item in
            KeyTerm(
                italian: (item["italian"] as? String) ?? "",
                chinese: (item["chinese"] as? String) ?? "",
                explanation: (item["explanation"] as? String) ?? ""
            )
        }
        let questions = (json["reviewQuestions"] as? [String]) ?? []

        return LectureNotes(summary: summary, outline: outline, keyTerms: keyTerms, reviewQuestions: questions)
    }

    static func askAssistant(
        apiKey: String,
        model: String,
        title: String,
        segments: [TranscriptSegment],
        history: [ChatMessage],
        question: String,
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1"
    ) async throws -> String {
        let transcript = segments.suffix(60).map { "原文: \($0.original) | 译文: \($0.translation)" }.joined(separator: "\n")
        let sys = """
        你是 ItalSync 的 AI 意大利语课堂助教。
        当前课程：《\(title)》
        请结合以下双语实录，用清晰的简体中文回答学生提问，必要时附上意大利语原词。

        【课堂实录】
        \(transcript.isEmpty ? "（当前暂无实录，请直接作为意大利语助教回答）" : transcript)
        """

        if provider == .deepseek {
            var msgs: [[String: Any]] = [["role": "system", "content": sys]]
            for m in history.suffix(8) {
                msgs.append(["role": m.isUser ? "user" : "assistant", "content": m.content])
            }
            msgs.append(["role": "user", "content": question])
            return try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: msgs,
                temperature: 0.4,
                maxTokens: 1024,
                jsonMode: false
            )
        }

        var contents: [[String: Any]] = history.suffix(8).map { msg in
            [
                "role": msg.isUser ? "user" : "model",
                "parts": [["text": msg.content]]
            ]
        }
        contents.append(["role": "user", "parts": [["text": question]]])

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sys]]],
            "contents": contents,
            "generationConfig": ["temperature": 0.4]
        ]
        return try await requestGeminiText(apiKey: apiKey, model: model, body: body)
    }

    static func assignSpeakers(
        apiKey: String,
        model: String,
        segments: [TranscriptSegment],
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1"
    ) async throws -> [UUID: Int] {
        guard !segments.isEmpty else { return [:] }

        // Batch into chunks of 80 segments so 2-3 hour lectures (600+ segments) never truncate JSON output!
        let batchSize = 80
        var allMap: [UUID: Int] = [:]

        for start in stride(from: 0, to: segments.count, by: batchSize) {
            let end = min(start + batchSize, segments.count)
            let chunk = Array(segments[start..<end])
            let numbered = chunk.enumerated().map { i, s in
                "[\(i)] \(s.original) (\(s.translation))"
            }.joined(separator: "\n")
            let prompt = """
            请根据以下意大利语与中文对照实录的对话语气和问答关系，判断每条发言分别属于哪位说话人（从 0 开始编号：0=发言人1，1=发言人2，2=发言人3）。
            严格返回 JSON：{"assignments": [{"index": 0, "speaker": 0}]}

            \(numbered)
            """

            let raw: String
            if provider == .deepseek {
                raw = try await requestDeepSeekText(
                    apiKey: apiKey,
                    model: model,
                    baseUrl: baseUrl,
                    messages: [
                        ["role": "system", "content": "你只输出合法的 JSON 对象。"],
                        ["role": "user", "content": prompt]
                    ],
                    temperature: 0.1,
                    maxTokens: 2048,
                    jsonMode: true
                )
            } else {
                let body: [String: Any] = [
                    "contents": [["role": "user", "parts": [["text": prompt]]]],
                    "generationConfig": [
                        "temperature": 0.1,
                        "maxOutputTokens": 2048,
                        "responseMimeType": "application/json"
                    ]
                ]
                raw = try await requestGeminiText(apiKey: apiKey, model: model, body: body)
            }

            let cleaned = stripMarkdownCodeFences(raw)
            if let data = cleaned.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["assignments"] as? [[String: Any]] {
                for item in list {
                    if let idx = item["index"] as? Int,
                       let spk = item["speaker"] as? Int,
                       idx >= 0 && idx < chunk.count && spk >= 0 {
                        allMap[chunk[idx].id] = spk
                    }
                }
            }
        }
        return allMap
    }

    /// Smart AI naming & folder auto-classification (runs live after a few sentences or on demand).
    static func suggestTitleAndFolder(
        apiKey: String,
        model: String,
        segments: [TranscriptSegment],
        folderNames: [String],
        provider: AIProvider = .gemini,
        baseUrl: String = "https://api.deepseek.com/v1"
    ) async throws -> (title: String?, folderName: String?) {
        guard !segments.isEmpty else { return (nil, nil) }
        let sample = segments.prefix(18).map { "\($0.original) => \($0.translation)" }.joined(separator: "\n")
        let foldersDesc = folderNames.isEmpty ? "（暂无自定义文件夹）" : folderNames.joined(separator: "、")
        let prompt = """
        根据以下课堂双语实录片段，完成两件事：
        1. 起一个简短精准的中文课程标题（6~14个字，例如“雕塑技法与大理石选材”、“住宅设计评图”）。
        2. 从已有文件夹列表【\(foldersDesc)】中，判断这节课最适合归类到哪一个文件夹；如果都不明显匹配则返回空字符串 ""。

        严格输出 JSON：{"title": "标题", "folderName": "匹配的文件夹名或空字符串"}

        【实录片段】
        \(sample)
        """

        let raw: String
        if provider == .deepseek {
            raw = try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: [
                    ["role": "system", "content": "你只输出合法的 JSON 对象，禁止思考或解释。"],
                    ["role": "user", "content": prompt]
                ],
                temperature: 0.2,
                maxTokens: 160,
                jsonMode: true
            )
        } else {
            let body: [String: Any] = [
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": [
                    "temperature": 0.2,
                    "responseMimeType": "application/json"
                ]
            ]
            raw = try await requestGeminiText(apiKey: apiKey, model: model, body: body)
        }

        let cleaned = stripMarkdownCodeFences(raw)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let rawTitle = (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawFolder = (json["folderName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTitle = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let validFolder = (rawFolder?.isEmpty == false) ? rawFolder : nil
        return (validTitle, validFolder)
    }

    private static func stripMarkdownCodeFences(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let nl = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: nl)...])
            }
            if s.hasSuffix("```") {
                s = String(s.dropLast(3))
            }
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstBrace = s.firstIndex(of: "{"),
           let lastBrace = s.lastIndex(of: "}"),
           firstBrace <= lastBrace {
            return String(s[firstBrace...lastBrace])
        }
        return s
    }

    private static func requestDeepSeekText(
        apiKey: String,
        model: String,
        baseUrl: String,
        messages: [[String: Any]],
        temperature: Double,
        maxTokens: Int,
        jsonMode: Bool,
        thinkingModeAttempt: Int? = nil
    ) async throws -> String {
        guard let url = resolveChatCompletionsURL(baseUrl) else {
            throw NSError(domain: "DeepSeek", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效接口地址"])
        }

        let attempt = thinkingModeAttempt ?? initialThinkingAttempt(baseUrl: baseUrl, model: model)
        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": temperature,
            "max_tokens": maxTokens,
            "stream": false
        ]
        if attempt == 0 {
            body["thinking"] = ["type": "disabled"]
            body["reasoning_effort"] = "none"
        } else if attempt == 1 {
            body["reasoning_effort"] = "none"
        } else if attempt == 2 {
            body["thinking"] = ["type": "disabled"]
        }
        if jsonMode {
            body["response_format"] = ["type": "json_object"]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = maxTokens >= 2000 ? 90 : (maxTokens > 500 ? 60 : 15)

        let sessionToUse = maxTokens > 500 ? URLSession.shared : fastAISession
        let (data, resp) = try await sessionToUse.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 400 && attempt < 3 {
            return try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                jsonMode: jsonMode,
                thinkingModeAttempt: attempt + 1
            )
        }
        if code == 400 && jsonMode {
            return try await requestDeepSeekText(
                apiKey: apiKey,
                model: model,
                baseUrl: baseUrl,
                messages: messages,
                temperature: temperature,
                maxTokens: maxTokens,
                jsonMode: false,
                thinkingModeAttempt: attempt
            )
        }
        guard (200...299).contains(code) else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "DeepSeek", code: code, userInfo: [NSLocalizedDescriptionKey: "DeepSeek 错误 (\(code)): \(String(errBody.prefix(160)))"])
        }
        rememberThinkingAttempt(attempt, baseUrl: baseUrl, model: model)

        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let choices = obj["choices"] as? [[String: Any]],
           let msg = choices.first?["message"] as? [String: Any],
           let text = msg["content"] as? String {
            return stripThinkingTags(text)
        }
        return ""
    }

    private static func requestGeminiText(apiKey: String, model: String, body: [String: Any]) async throws -> String {
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        guard let url = URL(string: "\(geminiBase)/\(encodedModel):generateContent?key=\(encodedKey)") else {
            throw NSError(domain: "Gemini", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 API 地址"])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var lastError: Error?
        for attempt in 0...2 {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let candidates = obj["candidates"] as? [[String: Any]],
                   let content = candidates.first?["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]],
                   let text = parts.first?["text"] as? String {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return ""
            }
            let errBody = String(data: data, encoding: .utf8) ?? ""
            lastError = NSError(
                domain: "Gemini",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Gemini API 错误 (\(code)): \(String(errBody.prefix(160)))"]
            )
            if code == 503 || code == 429 || code == 500, attempt < 2 {
                try await Task.sleep(nanoseconds: UInt64(1_000_000_000 * (attempt + 1)))
                continue
            }
            throw lastError!
        }
        throw lastError!
    }
}
