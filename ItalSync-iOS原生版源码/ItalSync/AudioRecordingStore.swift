import AVFoundation
import Foundation

/// Manages local compressed `.m4a` (16kHz mono AAC ~14MB/hr) lecture audio recordings.
enum AudioRecordingStore {
    static var directoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("ItalSyncRecordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func fileURL(for fileName: String) -> URL {
        directoryURL.appendingPathComponent(fileName)
    }

    static func makeFileName(sessionId: UUID) -> String {
        let ts = Int(Date().timeIntervalSince1970)
        return "lec_\(sessionId.uuidString.prefix(8))_\(ts).m4a"
    }

    static func fileExistsAndNonEmpty(_ fileName: String) -> Bool {
        let url = fileURL(for: fileName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return false }
        return size.intValue > 1024
    }

    static func deleteFiles(_ fileNames: [String]) {
        for name in fileNames {
            let url = fileURL(for: name)
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Off-thread streaming AAC `.m4a` writer fed directly from our 16kHz Float32 DSP pipeline.
/// Never blocks the real-time microphone tap or Main Thread.
final class LectureAudioWriter {
    private let writeQueue = DispatchQueue(label: "italsync.audio.m4a.writer", qos: .utility)
    private var audioFile: AVAudioFile?
    private var pcmFormat: AVAudioFormat?
    private var activeFileName: String?

    func start(fileName: String) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.audioFile = nil
            self.activeFileName = nil

            let url = AudioRecordingStore.fileURL(for: fileName)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32000,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ]
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16000.0,
                channels: 1,
                interleaved: false
            ) else { return }

            do {
                self.audioFile = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                self.pcmFormat = format
                self.activeFileName = fileName
            } catch {
                self.audioFile = nil
                self.activeFileName = nil
            }
        }
    }

    func append(samples: [Float]) {
        guard !samples.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self, let file = self.audioFile, let format = self.pcmFormat else { return }
            let frameCount = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
            buffer.frameLength = frameCount
            if let dst = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        dst.update(from: base, count: samples.count)
                    }
                }
                try? file.write(from: buffer)
            }
        }
    }

    func finish(completion: @escaping (String?) -> Void) {
        writeQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let finishedName = self.activeFileName
            self.audioFile = nil
            self.activeFileName = nil
            let valid = finishedName.flatMap { AudioRecordingStore.fileExistsAndNonEmpty($0) ? $0 : nil }
            DispatchQueue.main.async {
                completion(valid)
            }
        }
    }
}

/// Clean lecture audio playback controller (supports speed 1.0x / 1.25x / 1.5x / 2.0x & scrubbing).
@MainActor
final class LectureAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var selectedIndex: Int = 0
    @Published var loadedFileNames: [String] = []

    private var player: AVAudioPlayer?
    private var progressTimer: Timer?

    var currentFileURL: URL? {
        guard selectedIndex >= 0 && selectedIndex < loadedFileNames.count else { return nil }
        return AudioRecordingStore.fileURL(for: loadedFileNames[selectedIndex])
    }

    func load(fileNames: [String]) {
        let valid = fileNames.filter { AudioRecordingStore.fileExistsAndNonEmpty($0) }
        if valid == loadedFileNames && player != nil { return }
        stop()
        loadedFileNames = valid
        selectedIndex = max(0, valid.count - 1)
        prepareCurrentFile(autoPlay: false)
    }

    func selectPart(_ index: Int) {
        guard index >= 0 && index < loadedFileNames.count else { return }
        let wasPlaying = isPlaying
        stopTimer()
        player?.stop()
        selectedIndex = index
        prepareCurrentFile(autoPlay: wasPlaying)
    }

    func togglePlay() {
        if isPlaying {
            player?.pause()
            isPlaying = false
            stopTimer()
        } else {
            if player == nil {
                prepareCurrentFile(autoPlay: true)
                return
            }
            configurePlaybackAudioSession()
            player?.enableRate = true
            player?.rate = playbackRate
            if player?.play() == true {
                isPlaying = true
                startTimer()
            }
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let clamped = max(0, min(time, player.duration))
        player.currentTime = clamped
        currentTime = clamped
    }

    func cycleRate() {
        let rates: [Float] = [1.0, 1.25, 1.5, 2.0]
        if let idx = rates.firstIndex(of: playbackRate) {
            playbackRate = rates[(idx + 1) % rates.count]
        } else {
            playbackRate = 1.0
        }
        player?.enableRate = true
        player?.rate = playbackRate
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    private func prepareCurrentFile(autoPlay: Bool) {
        guard let url = currentFileURL else {
            duration = 0
            currentTime = 0
            return
        }
        do {
            // Only activate `.playback` audio session when user actually starts playback
            // (never hijack AVAudioSession merely by loading a saved lecture's metadata!).
            if autoPlay {
                configurePlaybackAudioSession()
            }
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.enableRate = true
            p.rate = playbackRate
            if autoPlay {
                p.prepareToPlay()
            }
            player = p
            duration = p.duration
            currentTime = 0
            if autoPlay && p.play() {
                isPlaying = true
                startTimer()
            }
        } catch {
            player = nil
            duration = 0
            currentTime = 0
            isPlaying = false
        }
    }

    private func configurePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    private func startTimer() {
        stopTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                self.duration = p.duration
            }
        }
    }

    private func stopTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.stopTimer()
            self.currentTime = 0
            // Automatically advance to next recording part if this lecture has multiple parts
            if self.selectedIndex + 1 < self.loadedFileNames.count {
                self.selectedIndex += 1
                self.prepareCurrentFile(autoPlay: true)
            }
        }
    }
}
