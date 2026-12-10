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
                    Text("基于当前 \(vm.activeSession.segments.count) 条双语实录，由 \(vm.settings.aiProvider.label) 自动提炼总结、大纲与意大利语术语。")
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
                            Text(vm.isGeneratingNotes ? "\(vm.settings.aiProvider.label) 正在整理笔记…" : (vm.activeSession.notes == nil ? "一键生成笔记" : "重新生成笔记"))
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
                            Text("\(vm.settings.aiProvider.label) 回答中…")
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

    @State private var homeTab = 0 // 0=录音首页, 1=历史文件夹
    @State private var selectedDirection: DirectionMode = .itToZh
    @State private var searchText = ""
    @State private var selectedFolderFilter: String = "ALL" // "ALL", "UNFILED", or folder.id
    @State private var showCreateFolderAlert = false
    @State private var newFolderName = ""
    @State private var renamingFolder: CourseFolder? = nil
    @State private var renameFolderDraft = ""

    private let pageBg = Color(red: 0.955, green: 0.96, blue: 0.972)
    private let folderColors: [Color] = [
        Color(red: 0.22, green: 0.48, blue: 0.96),
        Color(red: 0.52, green: 0.38, blue: 0.88),
        Color(red: 0.14, green: 0.68, blue: 0.54),
        Color(red: 0.92, green: 0.54, blue: 0.20),
        Color(red: 0.86, green: 0.34, blue: 0.56)
    ]

    private var filtered: [LectureSession] {
        let base: [LectureSession]
        switch selectedFolderFilter {
        case "ALL":
            base = vm.sessions
        case "UNFILED":
            base = vm.sessions.filter { $0.folderId == nil }
        default:
            base = vm.sessions.filter { $0.folderId == selectedFolderFilter }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { s in
            s.title.lowercased().contains(q) ||
            s.segments.contains(where: { $0.original.lowercased().contains(q) || $0.translation.lowercased().contains(q) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if homeTab == 0 {
                launchOrbView
            } else {
                sessionsFolderView
            }
            homeBottomBar
        }
        .background((homeTab == 0 ? Color.white : pageBg).ignoresSafeArea())
    }

    private var launchOrbView: some View {
        VStack(spacing: 0) {
            // Top bar: settings sliders on left, engine pill on right
            HStack {
                Button { onOpenSettings() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color(white: 0.15))
                        .frame(width: 40, height: 40)
                }

                Spacer()

                HStack(spacing: 6) {
                    Text("麦克风")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(white: 0.12))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.05), radius: 3, y: 1)

                    Text(vm.settings.aiProvider.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(white: 0.45))
                        .padding(.trailing, 10)
                }
                .padding(3)
                .background(Color(red: 0.94, green: 0.945, blue: 0.96))
                .clipShape(Capsule())
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

            Spacer()

            // Center ItalSync Signature Gradient Orb
            Button {
                onStartNew(selectedDirection)
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.14, green: 0.62, blue: 0.78),
                                    Color(red: 0.22, green: 0.44, blue: 0.95),
                                    Color(red: 0.44, green: 0.36, blue: 0.92)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 178, height: 178)
                        .shadow(color: Color(red: 0.22, green: 0.46, blue: 0.94).opacity(0.26), radius: 22, y: 10)

                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)

            VStack(spacing: 10) {
                Text("ItalSync 课堂同传")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(white: 0.10))

                Circle()
                    .fill(Color(red: 0.22, green: 0.46, blue: 0.95))
                    .frame(width: 5, height: 5)

                Text("实时双语听写，自动整理课堂笔记与 AI 答疑")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(white: 0.52))
            }
            .padding(.top, 34)

            // Floating Language Pair Card
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("对话主语言")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(white: 0.55))
                    HStack(spacing: 6) {
                        Text(selectedDirection == .itToZh ? "🇮🇹" : "🇨🇳")
                            .font(.system(size: 16))
                        Text(selectedDirection == .itToZh ? "Italian" : "Chinese")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(white: 0.12))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                        selectedDirection = selectedDirection == .itToZh ? .zhToIt : .itToZh
                    }
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color(white: 0.25))
                        .frame(width: 36, height: 36)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("翻译语言")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(white: 0.55))
                    HStack(spacing: 6) {
                        Text(selectedDirection == .itToZh ? "🇨🇳" : "🇮🇹")
                            .font(.system(size: 16))
                        Text(selectedDirection == .itToZh ? "Chinese" : "Italian")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(white: 0.12))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.black.opacity(0.055), radius: 16, y: 4)
            .padding(.horizontal, 32)
            .padding(.top, 28)

            Spacer()
        }
        .background(Color.white)
    }

    private var sessionsFolderView: some View {
        NavigationStack {
            VStack(spacing: 0) {
                folderFilterStrip

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if filtered.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "folder")
                                    .font(.system(size: 36))
                                    .foregroundStyle(Color(white: 0.72))
                                Text("该文件夹暂时没有课程记录")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                        } else {
                            ForEach(filtered) { s in
                                sessionCardRow(s)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .background(pageBg)
            .navigationTitle("课堂文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索课程或意大利语关键词")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newFolderName = ""
                        showCreateFolderAlert = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                }
            }
            .alert("新建课程文件夹", isPresented: $showCreateFolderAlert) {
                TextField("例如：雕塑课、艺术史、素描", text: $newFolderName)
                Button("取消", role: .cancel) { newFolderName = "" }
                Button("创建") {
                    if let created = vm.createFolder(name: newFolderName) {
                        selectedFolderFilter = created.id
                    }
                    newFolderName = ""
                }
            }
            .alert("重命名文件夹", isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil } }
            )) {
                TextField("文件夹名称", text: $renameFolderDraft)
                Button("取消", role: .cancel) { renamingFolder = nil }
                Button("保存") {
                    if let f = renamingFolder {
                        vm.renameFolder(f.id, name: renameFolderDraft)
                    }
                    renamingFolder = nil
                }
            }
        }
    }

    private var folderFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                folderPill(id: "ALL", title: "全部", count: vm.sessions.count, accent: Color(white: 0.15))

                let unfiledCount = vm.sessions.filter { $0.folderId == nil }.count
                folderPill(id: "UNFILED", title: "未分类", count: unfiledCount, accent: Color(white: 0.45))

                ForEach(vm.folders) { f in
                    let count = vm.sessions.filter { $0.folderId == f.id }.count
                    let col = folderColors[f.colorIndex % folderColors.count]
                    folderPill(id: f.id, title: f.name, count: count, accent: col)
                        .contextMenu {
                            Button {
                                renameFolderDraft = f.name
                                renamingFolder = f
                            } label: {
                                Label("重命名文件夹", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                if selectedFolderFilter == f.id { selectedFolderFilter = "ALL" }
                                vm.deleteFolder(f.id)
                            } label: {
                                Label("删除文件夹（课程移至未分类）", systemImage: "trash")
                            }
                        }
                }

                Button {
                    newFolderName = ""
                    showCreateFolderAlert = true
                } label: {
                    Label("新建", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.48, blue: 0.96))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.blue.opacity(0.09))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(pageBg)
    }

    private func folderPill(id: String, title: String, count: Int, accent: Color) -> some View {
        let isSelected = (selectedFolderFilter == id)
        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedFolderFilter = id
            }
        } label: {
            HStack(spacing: 5) {
                if id != "ALL" && id != "UNFILED" {
                    Circle().fill(isSelected ? Color.white : accent).frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .opacity(0.75)
            }
            .foregroundStyle(isSelected ? Color.white : Color(white: 0.22))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isSelected ? accent : Color.white)
            .clipShape(Capsule())
            .shadow(color: Color.black.opacity(0.035), radius: 4, y: 1)
        }
    }

    @ViewBuilder
    private func sessionCardRow(_ s: LectureSession) -> some View {
        let folderObj = vm.folder(for: s)
        let folderColor = folderObj.map { folderColors[$0.colorIndex % folderColors.count] } ?? Color(white: 0.52)

        Button {
            onSelectSession(s.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(s.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(white: 0.10))
                        .lineLimit(1)
                    Spacer()
                    if !s.audioFileNames.isEmpty {
                        Label("录音", systemImage: "waveform")
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.blue.opacity(0.10))
                            .foregroundStyle(Color(red: 0.18, green: 0.48, blue: 0.96))
                            .clipShape(Capsule())
                    }
                    if s.notes != nil {
                        Text("已出笔记")
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.green.opacity(0.12))
                            .foregroundStyle(Color(red: 0.12, green: 0.65, blue: 0.45))
                            .clipShape(Capsule())
                    }
                }

                if let last = s.segments.last {
                    Text(last.translation)
                        .font(.system(size: 13))
                        .foregroundStyle(Color(white: 0.45))
                        .lineLimit(2)
                }

                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 10))
                        Text(folderObj?.name ?? "未分类")
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(folderColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(folderColor.opacity(0.10))
                    .clipShape(Capsule())

                    Text(s.createdAt.formatted(date: .abbreviated, time: .shortened))
                    Text("\(s.segments.count) 条字幕")
                }
                .font(.caption)
                .foregroundStyle(Color(white: 0.58))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: Color.black.opacity(0.035), radius: 8, y: 2)
        }
        .contextMenu {
            Menu("归类到文件夹") {
                Button {
                    vm.moveSession(s.id, toFolder: nil)
                } label: {
                    Label("未分类", systemImage: s.folderId == nil ? "checkmark" : "folder")
                }
                ForEach(vm.folders) { f in
                    Button {
                        vm.moveSession(s.id, toFolder: f.id)
                    } label: {
                        Label(f.name, systemImage: s.folderId == f.id ? "checkmark" : "folder.fill")
                    }
                }
            }
            if vm.sessions.count > 1 {
                Button("删除课程", role: .destructive) {
                    vm.deleteSession(s.id)
                }
            }
        }
    }

    private var homeBottomBar: some View {
        HStack {
            bottomTabItem(icon: "mic", title: "录音", active: homeTab == 0) {
                homeTab = 0
            }
            bottomTabItem(icon: "folder", title: "文件夹", active: homeTab == 1) {
                homeTab = 1
            }
            bottomTabItem(icon: "gearshape", title: "设置", active: false) {
                onOpenSettings()
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Color.white)
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
    }

    private func bottomTabItem(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: active ? "\(icon).fill" : icon)
                    .font(.system(size: 20, weight: .regular))
                Text(title)
                    .font(.system(size: 11, weight: active ? .semibold : .regular))
            }
            .foregroundStyle(active ? Color(white: 0.12) : Color(white: 0.55))
            .frame(maxWidth: .infinity)
        }
    }
}
