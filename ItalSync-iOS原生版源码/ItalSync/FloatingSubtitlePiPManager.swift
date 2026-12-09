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
                self.renderFrame(force: true)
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
        if !force && now.timeIntervalSince(lastRenderAt) < 0.08 {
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

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingHead
        para.lineSpacing = 4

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
            // Italian original on top (soft cool light gray, up to 2 lines)
            let itSnippet = displayIt.count > 120 ? "…" + String(displayIt.suffix(118)) : displayIt
            let itAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 23, weight: .regular),
                .foregroundColor: UIColor(red: 0.72, green: 0.76, blue: 0.84, alpha: 1.0),
                .paragraphStyle: para
            ]
            (itSnippet as NSString).draw(
                in: CGRect(x: 24, y: 58, width: w - 48, height: 64),
                withAttributes: itAttrs
            )

            // Chinese translation below (crisp pure white bold, prominent & super legible!)
            let zhText = displayZh.isEmpty ? "…" : (displayZh.count > 75 ? "…" + String(displayZh.suffix(73)) : displayZh)
            let zhPara = NSMutableParagraphStyle()
            zhPara.lineBreakMode = .byTruncatingTail
            zhPara.lineSpacing = 6
            let zhAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 33, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: zhPara
            ]
            (zhText as NSString).draw(
                in: CGRect(x: 24, y: 130, width: w - 48, height: 126),
                withAttributes: zhAttrs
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
