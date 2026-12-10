import SwiftUI

struct LiveTranscriptView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Binding var displayMode: DisplayMode
    let onOpenGlossary: () -> Void
    let onOpenSettings: () -> Void
    let onQuickAskAI: (String) -> Void
    let onOpenAIChat: () -> Void

    @State private var onlyBookmarked = false
    @State private var renamingSpeakerId: Int? = nil
    @State private var speakerNameDraft = ""
    @State private var autoFollow = true
    @State private var quickQuestion = ""
    @State private var lastScrollAt: Date = .distantPast

    private let pageBg = Color(red: 0.955, green: 0.96, blue: 0.972)
    private let speakerColors: [Color] = [
        Color(red: 0.48, green: 0.38, blue: 0.85), // soft purple
        Color(red: 0.16, green: 0.68, blue: 0.56), // mint teal
        Color(red: 0.24, green: 0.52, blue: 0.94), // calm blue
        Color(red: 0.90, green: 0.54, blue: 0.22), // warm amber
        Color(red: 0.84, green: 0.36, blue: 0.58)  // rose
    ]

    private var visibleSegments: [TranscriptSegment] {
        onlyBookmarked ? vm.activeSession.segments.filter(\.bookmarked) : vm.activeSession.segments
    }

    private var origFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 13 : (vm.settings.fontSizeLevel == 2 ? 16.5 : 14.5)
    }

    private var transFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 15.5 : (vm.settings.fontSizeLevel == 2 ? 20.5 : 17.5)
    }

    var body: some View {
        VStack(spacing: 0) {
            compactToolStrip
            if !vm.isRecording && !vm.activeSession.audioFileNames.isEmpty {
                LectureAudioPlayerBar(player: vm.audioPlayer)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            errorBannerView
            transcriptScrollArea
            floatingAIBottomDock
        }
        .background(pageBg)
        .alert("重命名发言人", isPresented: Binding(
            get: { renamingSpeakerId != nil },
            set: { if !$0 { renamingSpeakerId = nil } }
        )) {
            TextField("例如：教授、同学A、我自己", text: $speakerNameDraft)
            Button("取消", role: .cancel) { renamingSpeakerId = nil }
            Button("确定") {
                if let spk = renamingSpeakerId {
                    vm.renameSpeaker(spk, name: speakerNameDraft)
                }
                renamingSpeakerId = nil
            }
        }
    }

    private var compactToolStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    vm.toggleDirection()
                } label: {
                    Label(vm.activeSession.direction.label, systemImage: "arrow.left.arrow.right")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .foregroundStyle(Color(red: 0.20, green: 0.46, blue: 0.94))
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.03), radius: 3, y: 1)
                }

                Button {
                    onOpenGlossary()
                } label: {
                    Label(vm.activeGlossary?.name ?? "离线词包", systemImage: "book.closed")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .foregroundStyle(Color(white: 0.30))
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.03), radius: 3, y: 1)
                }

                if !vm.activeSession.segments.isEmpty {
                    Button {
                        Task { await vm.assignSpeakersAI() }
                    } label: {
                        Label(vm.isAssigningSpeakers ? "分析中…" : "区分发言人", systemImage: "person.2")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.white)
                            .foregroundStyle(Color(red: 0.48, green: 0.38, blue: 0.85))
                            .clipShape(Capsule())
                            .shadow(color: Color.black.opacity(0.03), radius: 3, y: 1)
                    }
                    .disabled(vm.isAssigningSpeakers)
                }

                Button {
                    onlyBookmarked.toggle()
                } label: {
                    Image(systemName: onlyBookmarked ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 12))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(onlyBookmarked ? Color.orange.opacity(0.14) : Color.white)
                        .foregroundStyle(onlyBookmarked ? Color.orange : Color(white: 0.45))
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.03), radius: 3, y: 1)
                }

                Button {
                    let all = DisplayMode.allCases
                    if let idx = all.firstIndex(of: displayMode) {
                        displayMode = all[(idx + 1) % all.count]
                    }
                } label: {
                    Text(displayMode.rawValue)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white)
                        .foregroundStyle(Color(white: 0.35))
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.03), radius: 3, y: 1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var errorBannerView: some View {
        if let err = vm.errorBanner {
            HStack(alignment: .top, spacing: 8) {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(Color.red)
                Spacer()
                Button("关闭") { vm.errorBanner = nil }
                    .font(.caption.bold())
                    .foregroundStyle(Color.red)
            }
            .padding(12)
            .background(Color.red.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
    }

    private var transcriptScrollArea: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if visibleSegments.isEmpty && !vm.isRecording && vm.interimOriginal.isEmpty {
                            emptyStateView
                        } else {
                            ForEach(visibleSegments) { seg in
                                segmentCard(seg)
                            }

                            if vm.isRecording || !vm.interimOriginal.isEmpty {
                                liveActiveCard
                            }
                        }

                        Color.clear
                            .frame(height: 18)
                            .id("BOTTOM_ANCHOR")
                            .onAppear { autoFollow = true }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 8)
                }
                .simultaneousGesture(
                    DragGesture().onChanged { value in
                        if value.translation.height > 15 {
                            autoFollow = false
                        }
                    }
                )
                .onAppear {
                    autoFollow = true
                    scrollToBottom(proxy: proxy, animated: false)
                }
                .onChange(of: vm.activeSessionId) { _, _ in
                    autoFollow = true
                    scrollToBottom(proxy: proxy, animated: false)
                }
                .onChange(of: vm.activeSession.segments.count) { _, _ in
                    if autoFollow { scrollToBottom(proxy: proxy, animated: false) }
                }
                .onChange(of: vm.activeSession.segments.last?.translation) { _, _ in
                    if autoFollow { throttledScrollToBottom(proxy: proxy) }
                }
                .onChange(of: vm.interimOriginal) { _, _ in
                    if autoFollow { throttledScrollToBottom(proxy: proxy) }
                }
                .onChange(of: vm.interimTranslation) { _, _ in
                    if autoFollow { throttledScrollToBottom(proxy: proxy) }
                }

                if !autoFollow && !visibleSegments.isEmpty {
                    Button {
                        autoFollow = true
                        scrollToBottom(proxy: proxy, animated: true)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 12, weight: .bold))
                            Text("回到最新")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color(red: 0.18, green: 0.48, blue: 0.98))
                        .clipShape(Capsule())
                        .shadow(color: Color.blue.opacity(0.28), radius: 8, y: 4)
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 14)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: autoFollow)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.38, green: 0.65, blue: 1.0),
                                Color(red: 0.68, green: 0.87, blue: 1.0)
                            ],
                            center: .topTrailing,
                            startRadius: 6,
                            endRadius: 48
                        )
                    )
                    .frame(width: 72, height: 72)
                    .shadow(color: Color.blue.opacity(0.18), radius: 14, y: 6)

                Image(systemName: "mic.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.white)
            }
            .onTapGesture { vm.toggleRecording() }

            Text("点击右上角「开始」进入实时同传")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(white: 0.15))

            Text("Deepgram 实时收音 + \(vm.settings.aiProvider.label) 流式语境精翻")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    @ViewBuilder
    private func segmentCard(_ seg: TranscriptSegment) -> some View {
        let spkIndex = seg.speakerId ?? 0
        let accentColor = seg.speakerId != nil
            ? speakerColors[spkIndex % speakerColors.count]
            : Color(red: 0.24, green: 0.52, blue: 0.94)

        VStack(alignment: .leading, spacing: 10) {
            // Card Header: Left colored accent bar + speaker/time + Right subtle menu
            HStack(spacing: 8) {
                Capsule()
                    .fill(accentColor)
                    .frame(width: 3.5, height: 16)

                if let spk = seg.speakerId {
                    Button {
                        speakerNameDraft = vm.activeSession.speakerLabel(for: spk)
                        renamingSpeakerId = spk
                    } label: {
                        Text(vm.activeSession.speakerLabel(for: spk))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(accentColor)
                    }
                } else {
                    Text(formatSec(seg.elapsedSec))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(white: 0.55))
                }

                if seg.speakerId != nil {
                    Text(formatSec(seg.elapsedSec))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(white: 0.65))
                }

                if seg.bookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                }

                Spacer()

                Menu {
                    Button {
                        UIPasteboard.general.string = "\(seg.original)\n\(seg.translation)"
                    } label: {
                        Label("复制双语", systemImage: "doc.on.doc")
                    }
                    Button {
                        vm.toggleBookmark(seg.id)
                    } label: {
                        Label(seg.bookmarked ? "取消收藏" : "收藏此句", systemImage: seg.bookmarked ? "bookmark.slash" : "bookmark")
                    }
                    if let spk = seg.speakerId {
                        Button {
                            speakerNameDraft = vm.activeSession.speakerLabel(for: spk)
                            renamingSpeakerId = spk
                        } label: {
                            Label("重命名发言人", systemImage: "pencil")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(white: 0.62))
                        .frame(width: 28, height: 24)
                }
            }

            if displayMode != .zhOnly {
                Text(seg.original)
                    .font(.system(size: origFontSize))
                    .foregroundStyle(Color(white: 0.46))
                    .lineSpacing(4)
                    .textSelection(.enabled)
            }

            if displayMode == .bilingual {
                Divider()
                    .background(Color.black.opacity(0.05))
            }

            if displayMode != .itOnly {
                Text(seg.translation)
                    .font(.system(size: transFontSize, weight: .medium))
                    .foregroundStyle(Color(white: 0.08))
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }

            if !seg.keywords.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(seg.keywords, id: \.self) { kw in
                            Text(kw)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.08))
                                .foregroundStyle(Color(red: 0.18, green: 0.46, blue: 0.92))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(seg.bookmarked ? Color(red: 1.0, green: 0.985, blue: 0.95) : Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 8, y: 2)
    }

    private var liveItalianTextView: Text {
        let stable = vm.interimStableOriginal
        let tail = vm.interimUnstableTail
        if stable.isEmpty {
            return Text(vm.interimOriginal)
                .foregroundColor(Color(white: 0.56))
        }
        if tail.isEmpty {
            return Text(stable)
                .foregroundColor(Color(white: 0.14))
        }
        return Text(stable)
            .foregroundColor(Color(white: 0.14))
            + Text(" " + tail)
                .foregroundColor(Color(white: 0.62))
    }

    private var liveActiveCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !vm.interimOriginal.isEmpty {
                if displayMode != .zhOnly {
                    SmoothItalianLiveText(
                        fullText: vm.interimOriginal,
                        stableCount: vm.interimStableOriginal.count,
                        fontSize: origFontSize + 1
                    )
                    .lineSpacing(4)
                }

                if displayMode != .itOnly {
                    if vm.interimTranslation.isEmpty {
                        AnimatedEllipsisView(color: Color(white: 0.45))
                            .padding(.vertical, 4)
                    } else {
                        SmoothStreamingText(
                            targetText: vm.interimTranslation,
                            fontSize: transFontSize + 0.5,
                            weight: .semibold,
                            color: Color(white: 0.06)
                        )
                        .lineSpacing(5)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    AnimatedEllipsisView(color: Color(red: 0.20, green: 0.48, blue: 0.95))
                    Spacer()
                }
                .padding(.vertical, 6)
            }

            Divider()
                .background(Color.black.opacity(0.06))

            HStack(spacing: 8) {
                Circle()
                    .fill(Color(white: 0.12))
                    .frame(width: 6, height: 6)

                Text("录音中")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(white: 0.18))

                Text(formatSec(vm.elapsedSec))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Color(white: 0.52))

                Text(vm.activeEngineBadge.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(vm.activeEngineBadge.isOffline ? Color.blue : Color(red: 0.12, green: 0.68, blue: 0.46))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((vm.activeEngineBadge.isOffline ? Color.blue : Color.green).opacity(0.10))
                    .clipShape(Capsule())

                Spacer()

                LiveEqualizerBars(level: vm.audioLevel)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color(red: 0.20, green: 0.48, blue: 0.96).opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.045), radius: 10, y: 3)
    }

    private var floatingAIBottomDock: some View {
        VStack(spacing: 10) {
            ZStack {
                Capsule()
                    .fill(Color.black.opacity(0.15))
                    .frame(width: 34, height: 4)

                HStack {
                    Spacer()
                    Button {
                        onOpenAIChat()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(white: 0.52))
                            .padding(4)
                    }
                }
            }
            .padding(.top, 8)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13))
                        .foregroundStyle(Color(white: 0.52))
                    TextField("问 AI...", text: $quickQuestion)
                        .font(.system(size: 14))
                        .submitLabel(.send)
                        .onSubmit {
                            let q = quickQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !q.isEmpty else { return }
                            quickQuestion = ""
                            onQuickAskAI(q)
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(red: 0.945, green: 0.95, blue: 0.965))
                .clipShape(Capsule())

                Button {
                    onQuickAskAI("刚才老师最后讲的这几句我没听懂，请结合意大利语原词，用通俗易懂的中文帮我解释一下。")
                } label: {
                    Text("解释这句")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(white: 0.16))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .background(Color(red: 0.945, green: 0.95, blue: 0.965))
                        .clipShape(Capsule())
                }

                Button {
                    onQuickAskAI("请帮我看看老师刚才有没有提到作业、要求、考试重点或接下来要做的事？简洁列出。")
                } label: {
                    Text("重点/作业")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color(white: 0.16))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .background(Color(red: 0.945, green: 0.95, blue: 0.965))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
        .background(
            Color.white
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22))
                .shadow(color: Color.black.opacity(0.06), radius: 12, y: -4)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func throttledScrollToBottom(proxy: ScrollViewProxy) {
        let now = Date()
        guard now.timeIntervalSince(lastScrollAt) >= 0.22 else { return }
        lastScrollAt = now
        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            if animated {
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
            }
        }
    }

    private func formatSec(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}

/// Sleek white card audio player for saved lecture `.m4a` recordings (supports speed & export)
private struct LectureAudioPlayerBar: View {
    @ObservedObject var player: LectureAudioPlayer

    private var rateLabel: String {
        player.playbackRate == floor(player.playbackRate)
            ? String(format: "%.0fx", player.playbackRate)
            : String(format: "%.2gx", player.playbackRate)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    player.togglePlay()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color(red: 0.18, green: 0.48, blue: 0.98))
                }

                VStack(spacing: 2) {
                    Slider(
                        value: Binding(
                            get: { player.currentTime },
                            set: { player.seek(to: $0) }
                        ),
                        in: 0...max(player.duration, 0.1)
                    )
                    .tint(Color(red: 0.18, green: 0.48, blue: 0.98))

                    HStack {
                        Text(formatTime(player.currentTime))
                        Spacer()
                        if player.loadedFileNames.count > 1 {
                            Menu("录音 \(player.selectedIndex + 1)/\(player.loadedFileNames.count)") {
                                ForEach(0..<player.loadedFileNames.count, id: \.self) { idx in
                                    Button("录音片段 \(idx + 1)") {
                                        player.selectPart(idx)
                                    }
                                }
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 0.18, green: 0.48, blue: 0.98))
                            Spacer()
                        }
                        Text(formatTime(player.duration))
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                }

                Button {
                    player.cycleRate()
                } label: {
                    Text(rateLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(white: 0.25))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(red: 0.945, green: 0.95, blue: 0.965))
                        .clipShape(Capsule())
                }

                if let fileURL = player.currentFileURL {
                    ShareLink(item: fileURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color(white: 0.35))
                            .frame(width: 28, height: 28)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 6, y: 2)
    }

    private func formatTime(_ t: TimeInterval) -> String {
        let sec = max(0, Int(t))
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}

/// Live 3-bar green audio equalizer for active recording status
private struct LiveEqualizerBars: View {
    let level: Float

    var body: some View {
        let norm = CGFloat(min(1.0, max(0.18, level * 7.5)))
        HStack(alignment: .bottom, spacing: 2.5) {
            Capsule()
                .fill(Color(red: 0.12, green: 0.72, blue: 0.50))
                .frame(width: 3, height: max(4, 10 * norm))
            Capsule()
                .fill(Color(red: 0.12, green: 0.72, blue: 0.50))
                .frame(width: 3, height: max(6, 15 * norm))
            Capsule()
                .fill(Color(red: 0.12, green: 0.72, blue: 0.50))
                .frame(width: 3, height: max(4, 12 * norm))
        }
        .frame(height: 16, alignment: .bottom)
        .animation(.easeOut(duration: 0.1), value: level)
    }
}

/// Smooth character-by-character Italian live revealer with stable (dark) vs forming (soft gray) contrast
private struct SmoothItalianLiveText: View {
    let fullText: String
    let stableCount: Int
    let fontSize: CGFloat

    @State private var shownCount: Int = 0
    private let tick = Timer.publish(every: 0.032, on: .main, in: .common).autoconnect()

    private var renderedText: Text {
        let clampedShown = min(shownCount, fullText.count)
        let visible = clampedShown >= fullText.count ? fullText : String(fullText.prefix(max(1, clampedShown)))
        let darkCount = min(stableCount, visible.count)
        if darkCount <= 0 {
            return Text(visible).foregroundColor(Color(white: 0.56))
        }
        if darkCount >= visible.count {
            return Text(visible).foregroundColor(Color(white: 0.14))
        }
        let darkPart = String(visible.prefix(darkCount))
        let lightPart = String(visible.dropFirst(darkCount))
        return Text(darkPart).foregroundColor(Color(white: 0.14))
            + Text(lightPart).foregroundColor(Color(white: 0.62))
    }

    var body: some View {
        renderedText
            .font(.system(size: fontSize, weight: .medium))
            .onAppear {
                shownCount = min(fullText.count, 6)
            }
            .onChange(of: fullText) { _, newVal in
                if newVal.isEmpty {
                    shownCount = 0
                } else if newVal.count < shownCount {
                    shownCount = newVal.count
                }
            }
            .onReceive(tick) { _ in
                guard shownCount < fullText.count else { return }
                let backlog = fullText.count - shownCount
                let step = backlog > 24 ? 5 : (backlog > 10 ? 3 : 2)
                shownCount = min(fullText.count, shownCount + step)
            }
    }
}

/// Smooth character-by-character live text revealer: eliminates chunky 2-3 word jumps
/// so incoming words glide smoothly onto the screen like water.
private struct SmoothStreamingText: View {
    let targetText: String
    let fontSize: CGFloat
    let weight: Font.Weight
    let color: Color

    @State private var shownCount: Int = 0
    private let tick = Timer.publish(every: 0.035, on: .main, in: .common).autoconnect()

    private var visibleText: String {
        if shownCount >= targetText.count { return targetText }
        return String(targetText.prefix(max(1, shownCount)))
    }

    var body: some View {
        Text(visibleText)
            .font(.system(size: fontSize, weight: weight))
            .foregroundStyle(color)
            .onAppear {
                shownCount = min(targetText.count, 3)
            }
            .onChange(of: targetText) { _, newVal in
                if newVal.isEmpty {
                    shownCount = 0
                } else if newVal.count < shownCount {
                    shownCount = newVal.count
                }
            }
            .onReceive(tick) { _ in
                guard shownCount < targetText.count else { return }
                let backlog = targetText.count - shownCount
                let step = backlog > 14 ? 3 : (backlog > 6 ? 2 : 1)
                shownCount = min(targetText.count, shownCount + step)
            }
    }
}

/// Smooth animated ellipsis ("…") for live translation transitions
private struct AnimatedEllipsisView: View {
    let color: Color
    @State private var activeIndex = 0
    private let timer = Timer.publish(every: 0.38, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(0..<3, id: \.self) { idx in
                Circle()
                    .fill(color.opacity(activeIndex == idx ? 0.95 : 0.25))
                    .frame(width: 4.5, height: 4.5)
                    .scaleEffect(activeIndex == idx ? 1.2 : 0.85)
                    .animation(.easeInOut(duration: 0.25), value: activeIndex)
            }
        }
        .onReceive(timer) { _ in
            activeIndex = (activeIndex + 1) % 3
        }
    }
}
