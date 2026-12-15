import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit

/// Native iOS Picture-in-Picture (画中画) floating subtitle window.
/// - Works across all apps & Home Screen (draggable, resizable, zero extra App Extensions needed)
/// - Automatically pops out when leaving the app while recording (`canStartPictureInPictureAutomaticallyFromInline = true`)
/// - Keeps background audio + translation rock-solid alive alongside `UIBackgroundModes: audio`
@MainActor
final class FloatingSubtitlePiPManager: NSObject, ObservableObject {
    @Published var isPiPActive: Bool = false

    fileprivate let hostView = PiPSampleBufferView()
    private var pipController: AVPictureInPictureController?
    private var isRecordingActive: Bool = false
    private var lastItalian: String = ""
    private var lastChinese: String = ""
    private var lastElapsedSec: Int = 0
    private var lastRenderAt: Date = .distantPast
    private var heartbeatTimer: Timer?

    private let frameWidth: Int = 720
    private let frameHeight: Int = 270

    override init() {
        super.init()
        setupPiPController()
    }

    private func setupPiPController() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: hostView.displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        self.pipController = controller
    }

    /// Call when live recording starts: primes the PiP video layer and enables auto-PiP on leaving the app.
    func startSession() {
        isRecordingActive = true
        if pipController == nil {
            setupPiPController()
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        pipController?.invalidatePlaybackState()
        renderFrame(force: true)

        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecordingActive else { return }
                // Respect foreground 2.0s throttle (force: false) so CPU stays cool while inside the app
                self.renderFrame(force: false)
            }
        }
    }

    /// Call when recording stops: closes floating window and disables auto-PiP.
    func stopSession() {
        isRecordingActive = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pipController?.canStartPictureInPictureAutomaticallyFromInline = false
        if let pip = pipController, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
        isPiPActive = false
    }

    /// Manually toggle the floating subtitle window while recording.
    func togglePiP() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else {
            if !isRecordingActive {
                renderFrame(force: true)
            }
            pip.startPictureInPicture()
        }
    }

    /// Updates the floating subtitle card with the latest Italian & Chinese text.
    func update(italian: String, chinese: String, elapsedSec: Int) {
        let changed = (italian != lastItalian) || (chinese != lastChinese) || (elapsedSec != lastElapsedSec)
        lastItalian = italian
        lastChinese = chinese
        lastElapsedSec = elapsedSec
        guard isRecordingActive || isPiPActive else { return }
        if changed {
            renderFrame(force: false)
        }
    }

    private func renderFrame(force: Bool) {
        let now = Date()
        // When PiP window is visible: 5fps (0.20s) is silky smooth for reading.
        // When user is inside the app (PiP closed): only prime once every 2.0s to save massive CPU/heat!
        let minInterval: TimeInterval = isPiPActive ? 0.20 : 2.0
        if !force && now.timeIntervalSince(lastRenderAt) < minInterval {
            return
        }
        lastRenderAt = now

        let renderer = hostView.displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
        }

        guard let sampleBuffer = makeSubtitleSampleBuffer(
            italian: lastItalian,
            chinese: lastChinese,
            elapsedSec: lastElapsedSec
        ) else { return }

        renderer.enqueue(sampleBuffer)
    }

    private func makeSubtitleSampleBuffer(italian: String, chinese: String, elapsedSec: Int) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            frameWidth,
            frameHeight,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let px = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(px, [])
        defer { CVPixelBufferUnlockBaseAddress(px, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(px) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(px)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddr,
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Flip to standard UIKit top-left coordinates
        ctx.translateBy(x: 0, y: CGFloat(frameHeight))
        ctx.scaleBy(x: 1.0, y: -1.0)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let w = CGFloat(frameWidth)
        let h = CGFloat(frameHeight)

        // Sleek dark slate background (razor-sharp over both light and dark apps)
        UIColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1.0).setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: w, height: h))

        // Top subtle status bar: green live dot + "ItalSync 实时同传" + timer
        let dotColor = isRecordingActive
            ? UIColor(red: 0.16, green: 0.82, blue: 0.54, alpha: 1.0)
            : UIColor(white: 0.55, alpha: 1.0)
        dotColor.setFill()
        UIBezierPath(ovalIn: CGRect(x: 24, y: 20, width: 12, height: 12)).fill()

        let mins = elapsedSec / 60
        let secs = elapsedSec % 60
        let statusText = isRecordingActive
            ? String(format: "ItalSync 录音中  %02d:%02d", mins, secs)
            : "ItalSync 悬浮字幕"
        let statusAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
            .foregroundColor: UIColor(white: 0.68, alpha: 1.0)
        ]
        (statusText as NSString).draw(at: CGPoint(x: 46, y: 14), withAttributes: statusAttrs)

        // Subtle divider
        UIColor(white: 1.0, alpha: 0.10).setFill()
        UIRectFill(CGRect(x: 24, y: 48, width: w - 48, height: 1.5))

        let displayIt = italian.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayZh = chinese.trimmingCharacters(in: .whitespacesAndNewlines)

        if displayIt.isEmpty && displayZh.isEmpty {
            let placeholder = "正在聆听意大利语课堂…"
            let phAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .medium),
                .foregroundColor: UIColor(white: 0.72, alpha: 1.0)
            ]
            (placeholder as NSString).draw(
                in: CGRect(x: 24, y: 112, width: w - 48, height: 50),
                withAttributes: phAttrs
            )
        } else {
            // 1. Italian original on top: multi-line word wrap + auto-scroll to newest words
            let itPara = NSMutableParagraphStyle()
            itPara.lineBreakMode = .byWordWrapping
            itPara.lineSpacing = 3
            let itFontSize: CGFloat = displayIt.count > 95 ? 20 : 22
            let itAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: itFontSize, weight: .regular),
                .foregroundColor: UIColor(red: 0.72, green: 0.76, blue: 0.84, alpha: 1.0),
                .paragraphStyle: itPara
            ]
            drawAutoScrollingText(
                displayIt,
                in: CGRect(x: 24, y: 54, width: w - 48, height: 64),
                attributes: itAttrs,
                ctx: ctx
            )

            // 2. Chinese translation below: dynamic font + multi-line wrap + auto-scroll upward so newest words NEVER disappear
            let zhText = displayZh.isEmpty ? "…" : displayZh
            let zhPara = NSMutableParagraphStyle()
            zhPara.lineBreakMode = .byCharWrapping
            zhPara.lineSpacing = 5
            let zhFontSize: CGFloat = zhText.count > 44 ? 26 : 32
            let zhAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: zhFontSize, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: zhPara
            ]
            drawAutoScrollingText(
                zhText,
                in: CGRect(x: 24, y: 124, width: w - 48, height: 136),
                attributes: zhAttrs,
                ctx: ctx
            )
        }

        // Wrap CVPixelBuffer into CMSampleBuffer
        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: px,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let desc = formatDesc else { return nil }

        let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: px,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }
        return sb
    }

    /// Draws wrapped multi-line text clipped to `rect`, automatically scrolling upward when text exceeds `rect.height`
    /// so the newest spoken/translated words at the end are ALWAYS visible inside the floating PiP window.
    private func drawAutoScrollingText(
        _ text: String,
        in rect: CGRect,
        attributes: [NSAttributedString.Key: Any],
        ctx: CGContext
    ) {
        let nsText = text as NSString
        let measured = nsText.boundingRect(
            with: CGSize(width: rect.width, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil
        )
        let textHeight = ceil(measured.height)
        let drawY = textHeight > rect.height ? (rect.maxY - textHeight) : rect.minY
        let drawRect = CGRect(x: rect.minX, y: drawY, width: rect.width, height: max(textHeight, rect.height))

        ctx.saveGState()
        ctx.clip(to: rect)
        nsText.draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil
        )
        ctx.restoreGState()
    }
}

extension FloatingSubtitlePiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
            self.renderFrame(force: true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
        }
    }
}

extension FloatingSubtitlePiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

/// UIView backed directly by `AVSampleBufferDisplayLayer`
final class PiPSampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Invisible SwiftUI bridge that keeps the PiP sample buffer layer attached to the active window.
struct PiPHostView: UIViewRepresentable {
    let pipManager: FloatingSubtitlePiPManager

    func makeUIView(context: Context) -> PiPSampleBufferView {
        pipManager.hostView
    }

    func updateUIView(_ uiView: PiPSampleBufferView, context: Context) {}
}
