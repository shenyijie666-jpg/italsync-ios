import Foundation

enum DirectionMode: String, Codable, CaseIterable, Identifiable {
    case itToZh = "it-to-zh"
    case zhToIt = "zh-to-it"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .itToZh: return "意大利语 → 中文"
        case .zhToIt: return "中文 → 意大利语"
        }
    }

    var speechLocaleId: String {
        switch self {
        case .itToZh: return "it-IT"
        case .zhToIt: return "zh-CN"
        }
    }

    var sourceLangId: String {
        switch self {
        case .itToZh: return "it-IT"
        case .zhToIt: return "zh-Hans"
        }
    }

    var targetLangId: String {
        switch self {
        case .itToZh: return "zh-Hans"
        case .zhToIt: return "it-IT"
        }
    }
}

enum DisplayMode: String, CaseIterable {
    case bilingual = "双语"
    case zhOnly = "仅中文"
    case itOnly = "仅原文"
}

struct TranscriptSegment: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var elapsedSec: Int
    var original: String
    var translation: String
    var isAiPolished: Bool = false
    var speakerId: Int? = nil
    var keywords: [String] = []
    var bookmarked: Bool = false
}

struct OutlineSection: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var bullets: [String]
}

struct KeyTerm: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var italian: String
    var chinese: String
    var explanation: String
}

struct LectureNotes: Codable, Equatable {
    var generatedAt: Date = Date()
    var summary: String
    var outline: [OutlineSection]
    var keyTerms: [KeyTerm]
    var reviewQuestions: [String]
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var isUser: Bool
    var content: String
    var timestamp: Date = Date()
}

struct GlossaryItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var italian: String
    var chinese: String
}

struct GlossaryPack: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var items: [GlossaryItem]
}

struct CourseFolder: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var colorIndex: Int = 0
    var createdAt: Date = Date()

    static let defaultFolders: [CourseFolder] = [
        CourseFolder(id: "folder-major", name: "专业课", colorIndex: 0),
        CourseFolder(id: "folder-arthistory", name: "艺术史", colorIndex: 1),
        CourseFolder(id: "folder-italian", name: "语言课", colorIndex: 2)
    ]
}

struct LectureSession: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var durationSec: Int = 0
    var direction: DirectionMode = .itToZh
    var glossaryPackId: String? = "preset-academic"
    var folderId: String? = nil // nil = 未分类
    var audioFileNames: [String] = []
    var segments: [TranscriptSegment] = []
    var speakerNames: [Int: String] = [:]
    var notes: LectureNotes? = nil
    var chat: [ChatMessage] = []

    init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        durationSec: Int = 0,
        direction: DirectionMode = .itToZh,
        glossaryPackId: String? = "preset-academic",
        folderId: String? = nil,
        audioFileNames: [String] = [],
        segments: [TranscriptSegment] = [],
        speakerNames: [Int: String] = [:],
        notes: LectureNotes? = nil,
        chat: [ChatMessage] = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.durationSec = durationSec
        self.direction = direction
        self.glossaryPackId = glossaryPackId
        self.folderId = folderId
        self.audioFileNames = audioFileNames
        self.segments = segments
        self.speakerNames = speakerNames
        self.notes = notes
        self.chat = chat
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名课程"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        direction = try c.decodeIfPresent(DirectionMode.self, forKey: .direction) ?? .itToZh
        glossaryPackId = try c.decodeIfPresent(String.self, forKey: .glossaryPackId)
        folderId = try c.decodeIfPresent(String.self, forKey: .folderId)
        audioFileNames = try c.decodeIfPresent([String].self, forKey: .audioFileNames) ?? []
        segments = try c.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        speakerNames = try c.decodeIfPresent([Int: String].self, forKey: .speakerNames) ?? [:]
        notes = try c.decodeIfPresent(LectureNotes.self, forKey: .notes)
        chat = try c.decodeIfPresent([ChatMessage].self, forKey: .chat) ?? []
    }

    func speakerLabel(for speakerId: Int) -> String {
        speakerNames[speakerId] ?? "发言人 \(speakerId + 1)"
    }

    func exportMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("- 时间：\(createdAt.formatted(date: .abbreviated, time: .shortened))")
        lines.append("- 字幕条数：\(segments.count)")
        lines.append("")

        if let notes {
            lines.append("## 核心总结")
            lines.append(notes.summary)
            lines.append("")
            if !notes.outline.isEmpty {
                lines.append("## 课程大纲")
                for sec in notes.outline {
                    lines.append("### \(sec.title)")
                    for b in sec.bullets { lines.append("- \(b)") }
                    lines.append("")
                }
            }
            if !notes.keyTerms.isEmpty {
                lines.append("## 核心意大利语术语")
                for t in notes.keyTerms {
                    lines.append("- **\(t.italian)**（\(t.chinese)）：\(t.explanation)")
                }
                lines.append("")
            }
            if !notes.reviewQuestions.isEmpty {
                lines.append("## 课后复习思考题")
                for (idx, q) in notes.reviewQuestions.enumerated() {
                    lines.append("\(idx + 1). \(q)")
                }
                lines.append("")
            }
        }

        lines.append("## 双语实录")
        for seg in segments {
            let m = seg.elapsedSec / 60
            let s = seg.elapsedSec % 60
            let ts = String(format: "%02d:%02d", m, s)
            let spk = seg.speakerId.map { " · \(speakerLabel(for: $0))" } ?? ""
            let star = seg.bookmarked ? " ⭐" : ""
            lines.append("**[\(ts)\(spk)]**\(star)")
            lines.append("> \(seg.original)")
            lines.append(seg.translation)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

enum SpeechEngineMode: String, Codable, CaseIterable, Identifiable {
    case autoHybrid = "auto"
    case cloudDeepgram = "deepgram"
    case localOffline = "local"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .autoHybrid: return "智能切换"
        case .cloudDeepgram: return "云端优先"
        case .localOffline: return "纯离线"
        }
    }
}

enum ActiveEngineBadge: Equatable {
    case idle
    case cloudDeepgram
    case localWhisper
    case localApple

    var title: String {
        switch self {
        case .idle: return "就绪"
        case .cloudDeepgram: return "云端极速"
        case .localWhisper: return "本地模型"
        case .localApple: return "本地离线"
        }
    }

    var isOffline: Bool {
        self == .localWhisper || self == .localApple
    }
}

enum AIProvider: String, Codable, CaseIterable, Identifiable {
    case gemini = "gemini"
    case deepseek = "deepseek"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gemini: return "Gemini"
        case .deepseek: return "DeepSeek"
        }
    }
}

struct AppSettings: Codable, Equatable {
    var aiProvider: AIProvider = .gemini
    var geminiApiKey: String = ""
    var deepseekApiKey: String = ""
    var deepgramApiKey: String = ""
    var geminiModel: String = "gemini-3.5-flash-lite"
    var deepseekModel: String = "deepseek-chat"
    var deepseekBaseUrl: String = "https://api.deepseek.com/v1"
    var speechEngineMode: SpeechEngineMode = .autoHybrid
    var whisperModelVariant: String = "openai_whisper-base"
    var aiAutoPolish: Bool = true
    var instantLocalPreview: Bool = true
    var saveAudioRecording: Bool = true
    var strongVoiceIsolation: Bool = false // false=远场教室清晰(.videoRecording), true=近距强降噪(VPIO)
    var preferOnDeviceSpeech: Bool = true
    var fontSizeLevel: Int = 1 // 0=小, 1=中, 2=大

    var activeAiKey: String {
        let raw = aiProvider == .deepseek ? deepseekApiKey : geminiApiKey
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var activeAiModel: String {
        aiProvider == .deepseek ? deepseekModel : geminiModel
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aiProvider = try c.decodeIfPresent(AIProvider.self, forKey: .aiProvider) ?? .gemini
        geminiApiKey = try c.decodeIfPresent(String.self, forKey: .geminiApiKey) ?? ""
        deepseekApiKey = try c.decodeIfPresent(String.self, forKey: .deepseekApiKey) ?? ""
        deepgramApiKey = try c.decodeIfPresent(String.self, forKey: .deepgramApiKey) ?? ""
        geminiModel = try c.decodeIfPresent(String.self, forKey: .geminiModel) ?? "gemini-3.5-flash-lite"
        deepseekModel = try c.decodeIfPresent(String.self, forKey: .deepseekModel) ?? "deepseek-chat"
        deepseekBaseUrl = try c.decodeIfPresent(String.self, forKey: .deepseekBaseUrl) ?? "https://api.deepseek.com/v1"
        speechEngineMode = try c.decodeIfPresent(SpeechEngineMode.self, forKey: .speechEngineMode) ?? .autoHybrid
        whisperModelVariant = try c.decodeIfPresent(String.self, forKey: .whisperModelVariant) ?? "openai_whisper-base"
        aiAutoPolish = try c.decodeIfPresent(Bool.self, forKey: .aiAutoPolish) ?? true
        instantLocalPreview = try c.decodeIfPresent(Bool.self, forKey: .instantLocalPreview) ?? true
        saveAudioRecording = try c.decodeIfPresent(Bool.self, forKey: .saveAudioRecording) ?? true
        strongVoiceIsolation = try c.decodeIfPresent(Bool.self, forKey: .strongVoiceIsolation) ?? false
        preferOnDeviceSpeech = try c.decodeIfPresent(Bool.self, forKey: .preferOnDeviceSpeech) ?? true
        fontSizeLevel = try c.decodeIfPresent(Int.self, forKey: .fontSizeLevel) ?? 1
    }
}
