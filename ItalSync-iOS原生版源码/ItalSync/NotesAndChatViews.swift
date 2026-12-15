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
            ScrollViewReader { proxy in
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

                        Color.clear
                            .frame(height: 1)
                            .id("CHAT_BOTTOM")
                    }
                    .padding(14)
                }
                .onChange(of: vm.activeSession.chat.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("CHAT_BOTTOM", anchor: .bottom)
                    }
                }
                .onChange(of: vm.isAskingAI) { _, asking in
                    if asking {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("CHAT_BOTTOM", anchor: .bottom)
                        }
                    }
                }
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
    let onStartNew: (DirectionMode, String?) -> Void
    let onOpenSettings: () -> Void

    @State private var homeTab = 0 // 0=录音首页, 1=历史文件夹
    @State private var selectedDirection: DirectionMode = .itToZh
    @State private var searchText = ""
    @State private var showSearchField = false
    @State private var selectedFolderFilter: String = "ALL" // "ALL", "UNFILED", or folder.id
    @State private var showCreateFolderAlert = false
    @State private var newFolderName = ""
    @State private var renamingFolder: CourseFolder? = nil
    @State private var renameFolderDraft = ""
    @State private var renamingSession: LectureSession? = nil
    @State private var renameSessionDraft = ""

    private let pageBg = Color(red: 0.955, green: 0.96, blue: 0.972)
    private let folderAccents: [Color] = [
        Color(red: 0.54, green: 0.42, blue: 0.92), // lavender purple
        Color(red: 0.24, green: 0.50, blue: 0.96), // calm blue
        Color(red: 0.16, green: 0.68, blue: 0.54), // sage mint
        Color(red: 0.90, green: 0.54, blue: 0.24), // warm amber
        Color(red: 0.52, green: 0.55, blue: 0.60)  // neutral slate gray
    ]
    private let folderColorNames = ["薰衣草紫", "晴空蓝", "薄荷绿", "暖阳橙", "极简灰"]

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

    private static let dayHeaderFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M月d日 EEEE"
        return fmt
    }()

    private static let clockTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private var groupedByDate: [(dayKey: String, sessions: [LectureSession])] {
        var order: [String] = []
        var dict: [String: [LectureSession]] = [:]
        for s in filtered {
            let key = Self.dayHeaderFormatter.string(from: s.createdAt)
            if dict[key] == nil {
                order.append(key)
                dict[key] = []
            }
            dict[key]?.append(s)
        }
        return order.map { ($0, dict[$0] ?? []) }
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
                onStartNew(selectedDirection, nil)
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
        VStack(spacing: 0) {
            folderPageHeader

            if showSearchField {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索课程标题或意大利语关键词…", text: $searchText)
                        .font(.subheadline)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.white)
                .clipShape(Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    quickSummaryRow
                    folderCardsGrid
                    transcriptsSectionHeader
                    dateGroupedTranscriptsList
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
        }
        .background(pageBg)
        .alert("新建课程文件夹", isPresented: $showCreateFolderAlert) {
            TextField("例如：culura、design、雕塑课", text: $newFolderName)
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
        .alert("重命名课程", isPresented: Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )) {
            TextField("课程名称", text: $renameSessionDraft)
            Button("取消", role: .cancel) { renamingSession = nil }
            Button("保存") {
                if let s = renamingSession {
                    vm.renameSession(s.id, title: renameSessionDraft)
                }
                renamingSession = nil
            }
        }
    }

    private var folderPageHeader: some View {
        HStack {
            Text("文件夹")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(Color(white: 0.10))

            Spacer()

            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showSearchField.toggle()
                        if !showSearchField { searchText = "" }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showSearchField ? Color.blue : Color(white: 0.18))
                        .frame(width: 38, height: 38)
                        .background(Color.white)
                        .clipShape(Circle())
                        .shadow(color: Color.black.opacity(0.04), radius: 5, y: 2)
                }

                Button {
                    newFolderName = ""
                    showCreateFolderAlert = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color(white: 0.18))
                        .frame(width: 38, height: 38)
                        .background(Color.white)
                        .clipShape(Circle())
                        .shadow(color: Color.black.opacity(0.04), radius: 5, y: 2)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var quickSummaryRow: some View {
        let unfiledCount = vm.sessions.filter { $0.folderId == nil }.count
        return HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectedFolderFilter = (selectedFolderFilter == "UNFILED") ? "ALL" : "UNFILED"
                }
            } label: {
                HStack {
                    Image(systemName: "tray")
                        .font(.system(size: 14))
                        .foregroundStyle(selectedFolderFilter == "UNFILED" ? Color.white : Color(white: 0.35))
                    Text("未分类")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(unfiledCount)")
                        .font(.system(size: 13, weight: .medium))
                        .opacity(0.75)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .opacity(0.55)
                }
                .foregroundStyle(selectedFolderFilter == "UNFILED" ? Color.white : Color(white: 0.14))
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(selectedFolderFilter == "UNFILED" ? Color(white: 0.18) : Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: Color.black.opacity(0.03), radius: 6, y: 2)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    selectedFolderFilter = "ALL"
                }
            } label: {
                HStack {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 14))
                        .foregroundStyle(selectedFolderFilter == "ALL" ? Color.white : Color(white: 0.35))
                    Text("全部课程")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(vm.sessions.count)")
                        .font(.system(size: 13, weight: .medium))
                        .opacity(0.75)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .opacity(0.55)
                }
                .foregroundStyle(selectedFolderFilter == "ALL" ? Color.white : Color(white: 0.14))
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(selectedFolderFilter == "ALL" ? Color(red: 0.20, green: 0.48, blue: 0.96) : Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: Color.black.opacity(0.03), radius: 6, y: 2)
            }
        }
    }

    private var folderCardsGrid: some View {
        let cols = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]
        return LazyVGrid(columns: cols, spacing: 12) {
            ForEach(vm.folders) { f in
                visualFolderCard(f)
            }
        }
    }

    @ViewBuilder
    private func visualFolderCard(_ f: CourseFolder) -> some View {
        let count = vm.sessions.filter { $0.folderId == f.id }.count
        let accent = folderAccents[abs(f.colorIndex) % folderAccents.count]
        let isSelected = (selectedFolderFilter == f.id)

        VStack(alignment: .leading, spacing: 0) {
            // Top colored folder back-tab with mini paper preview feel
            ZStack(alignment: .bottom) {
                accent.opacity(0.28)
                    .frame(height: 30)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.88))
                    .frame(height: 18)
                    .padding(.horizontal, 24)
                    .offset(y: 4)
            }
            .clipped()

            // Main front body of the folder card
            VStack(alignment: .leading, spacing: 14) {
                Text("\(count)")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color(white: 0.45))

                HStack(alignment: .center) {
                    Text(f.name)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color(white: 0.10))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Menu {
                        Button {
                            onStartNew(selectedDirection, f.id)
                        } label: {
                            Label("在此文件夹开始新课", systemImage: "mic.fill")
                        }
                        Button {
                            renameFolderDraft = f.name
                            renamingFolder = f
                        } label: {
                            Label("重命名文件夹", systemImage: "pencil")
                        }
                        Menu("更换文件夹颜色") {
                            ForEach(0..<folderColorNames.count, id: \.self) { cIdx in
                                Button {
                                    vm.updateFolderColor(f.id, colorIndex: cIdx)
                                } label: {
                                    Label(
                                        folderColorNames[cIdx],
                                        systemImage: (f.colorIndex % folderColorNames.count) == cIdx ? "checkmark" : "circle.fill"
                                    )
                                }
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            if selectedFolderFilter == f.id { selectedFolderFilter = "ALL" }
                            vm.deleteFolder(f.id)
                        } label: {
                            Label("删除文件夹", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .rotationEffect(.degrees(90))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(white: 0.42))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 14)
            .background(accent.opacity(0.09))
        }
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isSelected ? accent : Color.clear, lineWidth: 2)
        )
        .shadow(color: Color.black.opacity(0.035), radius: 8, y: 2)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.16)) {
                selectedFolderFilter = isSelected ? "ALL" : f.id
            }
        }
    }

    private var transcriptsSectionHeader: some View {
        let title: String = {
            if selectedFolderFilter == "ALL" { return "所有转录" }
            if selectedFolderFilter == "UNFILED" { return "未分类转录" }
            return vm.folders.first(where: { $0.id == selectedFolderFilter })?.name ?? "所有转录"
        }()

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Color(white: 0.10))
            Text("\(filtered.count)")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color(white: 0.55))
            Spacer()
            if selectedFolderFilter != "ALL" {
                Button("查看全部") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selectedFolderFilter = "ALL"
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(red: 0.20, green: 0.48, blue: 0.96))
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var dateGroupedTranscriptsList: some View {
        if groupedByDate.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "doc.text")
                    .font(.system(size: 32))
                    .foregroundStyle(Color(white: 0.72))
                Text("这个文件夹里还没有课程记录")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
        } else {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(groupedByDate, id: \.dayKey) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(group.dayKey)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(white: 0.50))
                            Spacer()
                            Text("\(group.sessions.count) 条")
                                .font(.system(size: 12))
                                .foregroundStyle(Color(white: 0.58))
                        }
                        .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(group.sessions.enumerated()), id: \.element.id) { idx, s in
                                sessionCardRow(s)
                                if idx < group.sessions.count - 1 {
                                    Divider().padding(.leading, 24)
                                }
                            }
                        }
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: Color.black.opacity(0.03), radius: 8, y: 2)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sessionCardRow(_ s: LectureSession) -> some View {
        let folderObj = vm.folder(for: s)
        let barColor = folderObj.map { folderAccents[abs($0.colorIndex) % folderAccents.count] } ?? Color(white: 0.72)

        HStack(alignment: .center, spacing: 12) {
            Capsule()
                .fill(barColor)
                .frame(width: 3.5, height: 42)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(s.title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(Color(white: 0.10))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Text(formatClockTime(s.createdAt))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(white: 0.58))
                }

                HStack(spacing: 10) {
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 11))
                        Text(formatDurationLabel(s.durationSec, segmentsCount: s.segments.count))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Color(white: 0.52))

                    // 1-Tap Inline Folder Picker right on the row
                    Menu {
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
                    } label: {
                        HStack(spacing: 3) {
                            Text(folderObj?.name ?? "未分类")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(white: 0.48))
                    }

                    if !s.audioFileNames.isEmpty {
                        Image(systemName: "waveform")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(red: 0.20, green: 0.48, blue: 0.96))
                    }

                    if s.notes != nil {
                        Text("笔记")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.green.opacity(0.12))
                            .foregroundStyle(Color(red: 0.12, green: 0.65, blue: 0.45))
                            .clipShape(Capsule())
                    }

                    Spacer()

                    Menu {
                        if !s.segments.isEmpty {
                            Button {
                                Task { await vm.autoOrganizeSessionAI(s.id, force: true) }
                            } label: {
                                Label("AI 智能起名与归类", systemImage: "sparkles")
                            }
                        }
                        Button {
                            renameSessionDraft = s.title
                            renamingSession = s
                        } label: {
                            Label("重命名课程", systemImage: "pencil")
                        }
                        if vm.sessions.count > 1 {
                            Divider()
                            Button("删除课程", role: .destructive) {
                                vm.deleteSession(s.id)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(white: 0.58))
                            .frame(width: 26, height: 22)
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .onTapGesture {
            onSelectSession(s.id)
        }
    }

    private func formatClockTime(_ date: Date) -> String {
        Self.clockTimeFormatter.string(from: date)
    }

    private func formatDurationLabel(_ sec: Int, segmentsCount: Int) -> String {
        if sec >= 60 {
            return "\(sec / 60)分\(sec % 60)秒"
        } else if sec > 0 {
            return "\(sec)秒"
        } else {
            return "\(segmentsCount)条字幕"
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
