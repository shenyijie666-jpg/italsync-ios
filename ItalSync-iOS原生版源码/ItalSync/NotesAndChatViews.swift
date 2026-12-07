import SwiftUI

struct NotesView: View {
    @EnvironmentObject var vm: LectureViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header Action Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("AI 智能课堂笔记", systemImage: "sparkles")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.primary)
                        Spacer()
                        if !vm.activeSession.segments.isEmpty {
                            ShareLink(item: vm.activeSession.exportMarkdown()) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Color.blue)
                            }
                        }
                    }
                    Text("基于当前 \(vm.activeSession.segments.count) 条双语实录，由 Gemini 自动提炼总结、大纲与意大利语术语。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button {
                        Task { await vm.generateNotes() }
                    } label: {
                        HStack {
                            if vm.isGeneratingNotes {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "wand.and.stars")
                            }
                            Text(vm.isGeneratingNotes ? "Gemini 正在整理笔记…" : (vm.activeSession.notes == nil ? "一键生成笔记" : "重新生成笔记"))
                                .font(.subheadline.bold())
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(vm.isGeneratingNotes || vm.activeSession.segments.isEmpty)
                }
                .padding(14)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16))

                if let notes = vm.activeSession.notes {
                    // Summary
                    VStack(alignment: .leading, spacing: 6) {
                        Text("核心总结")
                            .font(.caption.bold())
                            .foregroundStyle(Color.blue)
                        Text(notes.summary)
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // Outline
                    if !notes.outline.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("结构化大纲")
                                .font(.caption.bold())
                                .foregroundStyle(Color.green)
                            ForEach(Array(notes.outline.enumerated()), id: \.element.id) { idx, sec in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(idx + 1). \(sec.title)")
                                        .font(.subheadline.bold())
                                    ForEach(sec.bullets, id: \.self) { b in
                                        Text("• \(b)")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    // Key Terms
                    if !notes.keyTerms.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("核心意大利语术语")
                                .font(.caption.bold())
                                .foregroundStyle(Color.orange)
                            ForEach(notes.keyTerms) { t in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(t.italian)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(Color.blue)
                                        Spacer()
                                        Text(t.chinese)
                                            .font(.caption.bold())
                                            .foregroundStyle(Color.green)
                                    }
                                    Text(t.explanation)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(10)
                                .background(Color(.systemGray6))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    // Review Questions
                    if !notes.reviewQuestions.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("课后复习自测题")
                                .font(.caption.bold())
                                .foregroundStyle(Color.purple)
                            ForEach(Array(notes.reviewQuestions.enumerated()), id: \.offset) { idx, q in
                                Text("\(idx + 1). \(q)")
                                    .font(.footnote)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
            .padding(14)
        }
        .background(Color(.systemGroupedBackground))
    }
}

struct AssistantChatView: View {
    @EnvironmentObject var vm: LectureViewModel
    @State private var input = ""

    private let quickPrompts = [
        "总结这堂课最核心的 3 个重点",
        "整理本课出现的意大利语专业术语",
        "教授口试可能会问什么问题？"
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if vm.activeSession.chat.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .font(.largeTitle)
                                .foregroundStyle(Color.blue)
                            Text("AI 意大利语课堂助教")
                                .font(.headline)
                            Text("已关联当前 \(vm.activeSession.segments.count) 条双语实录，随时追问。")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            VStack(spacing: 8) {
                                ForEach(quickPrompts, id: \.self) { p in
                                    Button {
                                        Task { await vm.askAssistant(p) }
                                    } label: {
                                        Text(p)
                                            .font(.footnote)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(12)
                                            .background(Color.white)
                                            .foregroundStyle(Color.primary)
                                            .clipShape(RoundedRectangle(cornerRadius: 12))
                                    }
                                }
                            }
                            .padding(.top, 8)
                        }
                        .padding(.top, 30)
                    } else {
                        ForEach(vm.activeSession.chat) { msg in
                            HStack {
                                if msg.isUser { Spacer(minLength: 40) }
                                Text(msg.content)
                                    .font(.subheadline)
                                    .padding(12)
                                    .background(msg.isUser ? Color.blue : Color.white)
                                    .foregroundStyle(msg.isUser ? Color.white : Color.primary)
                                    .clipShape(RoundedRectangle(cornerRadius: 14))
                                    .textSelection(.enabled)
                                if !msg.isUser { Spacer(minLength: 40) }
                            }
                        }
                    }

                    if vm.isAskingAI {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Gemini 思考中…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                    }
                }
                .padding(14)
            }

            HStack(spacing: 8) {
                TextField("问任何关于本课内容的问题…", text: $input)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(.systemGray6))
                    .clipShape(Capsule())

                Button {
                    let q = input
                    input = ""
                    Task { await vm.askAssistant(q) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(input.trimmingCharacters(in: .whitespaces).isEmpty ? Color.gray : Color.blue)
                }
                .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || vm.isAskingAI)
            }
            .padding(10)
            .background(Color.white)
            .overlay(alignment: .top) { Divider() }
        }
        .background(Color(.systemGroupedBackground))
    }
}

struct HomeDashboardView: View {
    @EnvironmentObject var vm: LectureViewModel
    let onSelectSession: (UUID) -> Void
    let onStartNew: (DirectionMode) -> Void
    let onOpenSettings: () -> Void
    @State private var searchText = ""

    private var filtered: [LectureSession] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return vm.sessions }
        return vm.sessions.filter { s in
            s.title.lowercased().contains(q) ||
            s.segments.contains(where: { $0.original.lowercased().contains(q) || $0.translation.lowercased().contains(q) })
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // LecSync Primary Start Card
                    Button {
                        onStartNew(.itToZh)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "mic.fill")
                                .font(.title2)
                                .frame(width: 46, height: 46)
                                .background(Color.white.opacity(0.22))
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("开始课堂实时同传")
                                    .font(.headline)
                                Text("意大利语 → 中文 · 本地离线包 + Gemini AI")
                                    .font(.caption)
                                    .opacity(0.9)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(
                            LinearGradient(colors: [.blue, .indigo], startPoint: .leading, endPoint: .trailing)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                    }

                    Button {
                        onStartNew(.zhToIt)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.left.arrow.right")
                                .foregroundStyle(Color.green)
                                .frame(width: 38, height: 38)
                                .background(Color.green.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("中文 → 意大利语同传")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(Color.primary)
                                Text("小组汇报 / 日常口语表达")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    // Recent Sessions
                    VStack(alignment: .leading, spacing: 10) {
                        Text("最近课程记录（\(filtered.count)）")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)

                        ForEach(filtered) { s in
                            Button {
                                onSelectSession(s.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(s.title)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        if s.notes != nil {
                                            Text("已出笔记")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.12))
                                                .foregroundStyle(Color.green)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    HStack(spacing: 12) {
                                        Text(s.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        Text("\(s.segments.count) 条字幕")
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .contextMenu {
                                if vm.sessions.count > 1 {
                                    Button("删除课程", role: .destructive) {
                                        vm.deleteSession(s.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("ItalSync")
            .searchable(text: $searchText, prompt: "搜索课程或意大利语关键词")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { onOpenSettings() } label: {
                        Image(systemName: "gearshape.fill")
                    }
                }
            }
        }
    }
}
