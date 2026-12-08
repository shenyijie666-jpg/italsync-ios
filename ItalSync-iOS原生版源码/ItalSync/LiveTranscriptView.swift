import SwiftUI

struct LiveTranscriptView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Binding var displayMode: DisplayMode
    let onOpenGlossary: () -> Void
    let onOpenSettings: () -> Void

    @State private var onlyBookmarked = false
    @State private var renamingSpeakerId: Int? = nil
    @State private var speakerNameDraft = ""
    @State private var autoFollow = true

    private let speakerColors: [Color] = [.blue, .green, .purple, .orange, .pink]

    private var visibleSegments: [TranscriptSegment] {
        onlyBookmarked ? vm.activeSession.segments.filter(\.bookmarked) : vm.activeSession.segments
    }

    private var origFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 13 : (vm.settings.fontSizeLevel == 2 ? 17 : 15)
    }

    private var transFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 15 : (vm.settings.fontSizeLevel == 2 ? 21 : 18)
    }

    var body: some View {
        VStack(spacing: 0) {
            // LecSync Compact Sub-Toolbar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        vm.toggleDirection()
                    } label: {
                        Label(vm.activeSession.direction.label, systemImage: "globe")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.1))
                            .foregroundStyle(Color.blue)
                            .clipShape(Capsule())
                    }

                    Button {
                        onOpenGlossary()
                    } label: {
                        Label(vm.activeGlossary?.name ?? "离线词包", systemImage: "book.closed.fill")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.systemGray6))
                            .foregroundStyle(Color.primary)
                            .clipShape(Capsule())
                    }

                    if !vm.activeSession.segments.isEmpty {
                        Button {
                            Task { await vm.assignSpeakersAI() }
                        } label: {
                            Label(vm.isAssigningSpeakers ? "分析中…" : "区分发言人", systemImage: "person.2.fill")
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.purple.opacity(0.1))
                                .foregroundStyle(Color.purple)
                                .clipShape(Capsule())
                        }
                        .disabled(vm.isAssigningSpeakers)
                    }

                    Button {
                        onlyBookmarked.toggle()
                    } label: {
                        Image(systemName: onlyBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 12))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(onlyBookmarked ? Color.orange.opacity(0.15) : Color(.systemGray6))
                            .foregroundStyle(onlyBookmarked ? Color.orange : Color.secondary)
                            .clipShape(Capsule())
                    }

                    Button {
                        let all = DisplayMode.allCases
                        if let idx = all.firstIndex(of: displayMode) {
                            displayMode = all[(idx + 1) % all.count]
                        }
                    } label: {
                        Text(displayMode.rawValue)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.systemGray6))
                            .foregroundStyle(Color.primary)
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(Color.white)
            .overlay(alignment: .bottom) { Divider() }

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
                .padding(.top, 8)
            }

            // Continuous Scrollable Bilingual Transcript Stream
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if visibleSegments.isEmpty && vm.interimOriginal.isEmpty {
                                VStack(spacing: 12) {
                                    Image(systemName: "waveform.circle.fill")
                                        .font(.system(size: 54))
                                        .foregroundStyle(Color.blue.opacity(0.85))
                                    Text("点击下方蓝色按钮开始实时同传")
                                        .font(.headline)
                                    Text("Deepgram 云端识别 + 极速预览 + Gemini AI 语境精翻")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 280)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 70)
                            } else {
                                ForEach(visibleSegments) { seg in
                                    segmentRow(seg)
                                    Divider().padding(.horizontal, 16)
                                }

                                if !vm.interimOriginal.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(Color.blue)
                                                .frame(width: 7, height: 7)
                                            Text("实时转录中…")
                                                .font(.caption.bold())
                                                .foregroundStyle(Color.blue)
                                        }
                                        if displayMode != .zhOnly {
                                            Text(vm.interimOriginal)
                                                .font(.system(size: origFontSize))
                                                .foregroundStyle(Color.secondary)
                                        }
                                        if displayMode != .itOnly && !vm.interimTranslation.isEmpty {
                                            Text(vm.interimTranslation)
                                                .font(.system(size: transFontSize, weight: .semibold))
                                                .foregroundStyle(Color.primary)
                                        }
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.blue.opacity(0.06))
                                    .overlay(alignment: .leading) {
                                        Rectangle()
                                            .fill(Color.blue)
                                            .frame(width: 3.5)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                }
                            }

                            Color.clear
                                .frame(height: 20)
                                .id("BOTTOM_ANCHOR")
                                .onAppear {
                                    autoFollow = true
                                }
                        }
                    }
                    // 只有用户手指真正往下拉（向上翻看历史）时才暂停自动跟随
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
                        if autoFollow {
                            scrollToBottom(proxy: proxy, animated: false)
                        }
                    }
                    .onChange(of: vm.activeSession.segments.last?.translation) { _, _ in
                        if autoFollow {
                            proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                        }
                    }
                    .onChange(of: vm.interimOriginal) { _, _ in
                        if autoFollow {
                            proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                        }
                    }
                    .onChange(of: vm.interimTranslation) { _, _ in
                        if autoFollow {
                            proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                        }
                    }

                    // 悬浮「回到最新」按钮：只有手动向上翻看历史时才出现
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
                            .background(Color.blue)
                            .clipShape(Capsule())
                            .shadow(color: Color.blue.opacity(0.32), radius: 8, y: 4)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 14)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: autoFollow)
            }

            // Dedicated Non-Overlapping LecSync Bottom Recording Bar
            HStack(spacing: 12) {
                Text("\(vm.activeSession.segments.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 54, alignment: .leading)

                Spacer()

                Button {
                    vm.toggleRecording()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: vm.isRecording ? "stop.fill" : "mic.fill")
                            .font(.system(size: 16, weight: .semibold))
                        if vm.isRecording {
                            Text(formatSec(vm.elapsedSec))
                                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        } else {
                            Text("开始实时翻译")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(minWidth: 190, minHeight: 48)
                    .background(vm.isRecording ? Color.red : Color.blue)
                    .clipShape(Capsule())
                    .shadow(color: (vm.isRecording ? Color.red : Color.blue).opacity(0.28), radius: 8, y: 3)
                }

                Spacer()

                HStack(spacing: 4) {
                    if vm.isRecording {
                        Circle()
                            .fill(vm.activeEngineBadge.isOffline ? Color.blue : Color.green)
                            .frame(width: 7, height: 7)
                    }
                    Text(vm.isRecording ? vm.activeEngineBadge.title : "就绪")
                        .font(.caption.bold())
                        .foregroundStyle(
                            vm.isRecording
                                ? (vm.activeEngineBadge.isOffline ? Color.blue : Color.green)
                                : Color.secondary
                        )
                }
                .frame(minWidth: 68, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.white)
            .overlay(alignment: .top) { Divider() }
        }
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

    @ViewBuilder
    private func segmentRow(_ seg: TranscriptSegment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let spk = seg.speakerId {
                    let color = speakerColors[spk % speakerColors.count]
                    Button {
                        speakerNameDraft = vm.activeSession.speakerLabel(for: spk)
                        renamingSpeakerId = spk
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(color).frame(width: 6, height: 6)
                            Text(vm.activeSession.speakerLabel(for: spk))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(color.opacity(0.12))
                        .foregroundStyle(color)
                        .clipShape(Capsule())
                    }
                }

                Text(formatSec(seg.elapsedSec))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)

                if seg.isAiPolished {
                    Label("AI 精翻", systemImage: "sparkles")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.blue)
                }

                Spacer()

                Button {
                    UIPasteboard.general.string = "\(seg.original)\n\(seg.translation)"
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Button {
                    vm.toggleBookmark(seg.id)
                } label: {
                    Image(systemName: seg.bookmarked ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 12))
                        .foregroundStyle(seg.bookmarked ? Color.orange : Color.secondary)
                }
            }

            if displayMode != .zhOnly {
                Text(seg.original)
                    .font(.system(size: origFontSize))
                    .foregroundStyle(Color.secondary)
                    .textSelection(.enabled)
            }

            if displayMode != .itOnly {
                Text(seg.translation)
                    .font(.system(size: transFontSize, weight: .medium))
                    .foregroundStyle(Color.primary)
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
                                .foregroundStyle(Color.blue)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(seg.bookmarked ? Color.orange.opacity(0.06) : Color.clear)
    }

    private func formatSec(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
