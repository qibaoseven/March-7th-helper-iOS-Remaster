import UIKit
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo

// 画中画保活 + 进度显示：
// 用一个 AVSampleBufferDisplayLayer 作为 PiP 内容源，定时把 WKWebView 的当前帧（视频元素截图）
// 转成 CMSampleBuffer 喂进去。PiP 小窗里显示的就是"清日常"的实时进度；
// 只要 PiP 处于激活状态且 App 声明了 audio 后台模式，进程在切后台/锁屏后会继续存活。

@MainActor
final class PipBroadcaster: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var host: IOSWebCloudHost?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let containerView = UIView()
    private var controller: AVPictureInPictureController?
    private var timer: Timer?
    private var isFeedingOnce = false
    private var silentAudioPlayer: AVAudioPlayer?
    private var timebase: CMTimebase?
    private(set) var lastError: String = ""
    private(set) var startedCount = 0
    private(set) var stopCount = 0
    private(set) var feedCount = 0
    private(set) var emptyFrameCount = 0
    private(set) var lastFrameAt: Date?
    private var lastReviveKick = Date.distantPast
    var autoStartEnabled = false

    init(host: IOSWebCloudHost) {
        self.host = host
        super.init()
        containerView.backgroundColor = .black
        containerView.clipsToBounds = true
        containerView.isUserInteractionEnabled = false
        displayLayer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        displayLayer.videoGravity = .resizeAspect
        containerView.layer.addSublayer(displayLayer)
        setupTimebase()
    }

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }
    var isFeeding: Bool { timer != nil }

    /// 把承载 displayLayer 的小视图塞进主窗口根视图的最底层（被 WKWebView / 遮挡窗口盖住，用户看不到）。
    func attach(to view: UIView) {
        containerView.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        if containerView.superview !== view {
            view.insertSubview(containerView, at: 0)
        }
    }

    private func setupTimebase() {
        var tb: CMTimebase?
        let rc = CMTimebaseCreateWithMasterClock(
            allocator: kCFAllocatorDefault,
            masterClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        )
        guard rc == noErr, let tb else { return }
        CMTimebaseSetTime(tb, time: CMClockGetTime(CMClockGetHostTimeClock()))
        CMTimebaseSetRate(tb, rate: 1.0)
        displayLayer.controlTimebase = tb
        timebase = tb
    }

    // MARK: - Setup / Start / Stop

    func enable(autoStart: Bool) {
        autoStartEnabled = autoStart
        ensureController()
        controller?.canStartPictureInPictureAutomaticallyFromInline = autoStart
        beginFeeding()
    }

    private func ensureController() {
        guard controller == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            lastError = "pip_unsupported"
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = autoStartEnabled
        controller = pip
    }

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            NSLog("[m7a-ios-pip] audio session error: %@", String(describing: error))
        }
    }

    /// 静音音频循环：audio 后台模式 + 活跃的播放会话，进一步保证 PiP 期间进程不被挂起。
    private func startSilentAudio() {
        if let p = silentAudioPlayer {
            p.play()
            return
        }
        let wav = Self.makeSilentWAV(seconds: 1.0)
        do {
            let p = try AVAudioPlayer(data: wav)
            p.numberOfLoops = -1
            p.volume = 0.0
            p.prepareToPlay()
            p.play()
            silentAudioPlayer = p
        } catch {
            NSLog("[m7a-ios-pip] silent audio error: %@", String(describing: error))
        }
    }

    private func stopSilentAudio() {
        silentAudioPlayer?.stop()
        silentAudioPlayer = nil
    }

    @discardableResult
    func start() -> [String: Any] {
        ensureController()
        guard let controller else {
            return status().merging(["ok": false, "error": lastError.isEmpty ? "pip_unavailable" : lastError], uniquingKeysWith: { _, b in b })
        }
        activateAudioSession()
        startSilentAudio()
        beginFeeding()

        if controller.isPictureInPictureActive {
            return status()
        }
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            return status()
        }
        // 图层还没出过第一帧时 isPictureInPicturePossible 可能为 false，喂一帧再重试。
        Task { @MainActor in
            await self.feedOnce()
            try? await Task.sleep(nanoseconds: 400_000_000)
            if controller.isPictureInPicturePossible && !controller.isPictureInPictureActive {
                controller.startPictureInPicture()
            } else if !controller.isPictureInPicturePossible {
                self.lastError = "pip_not_possible"
            }
        }
        return status()
    }

    func stop() -> [String: Any] {
        if let controller, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        timer?.invalidate()
        timer = nil
        stopSilentAudio()
        return status()
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        if let controller, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        stopSilentAudio()
    }

    func status() -> [String: Any] {
        return [
            "ok": true,
            "supported": AVPictureInPictureController.isPictureInPictureSupported() ? true : false,
            "possible": controller?.isPictureInPicturePossible ?? false,
            "active": controller?.isPictureInPictureActive ?? false,
            "feeding": isFeeding,
            "autoStart": autoStartEnabled,
            "startedCount": startedCount,
            "stopCount": stopCount,
            "lastError": lastError,
            "layerReady": displayLayer.isReadyForMoreMediaData,
            "layerStatus": displayLayer.status.rawValue,
            "feedCount": feedCount,
            "emptyFrameCount": emptyFrameCount,
            "lastFrameAge": lastFrameAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1,
            "interval": max(0.1, host?.config.pipInterval ?? 0.2),
        ]
    }

    // MARK: - Feeding

    private func beginFeeding() {
        guard timer == nil else { return }
        let interval = max(0.1, host?.config.pipInterval ?? 0.2)
        // 使用 .common 模式：前台滚动/拖拽或后台 runloop 活动时也能按间隔刷新。
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.feedOnce()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Task { @MainActor in
            _ = await self.host?.reviveVideoForBackground()
            await self.feedOnce()
        }
    }

    private func feedOnce() async {
        guard !isFeedingOnce, let host else { return }
        isFeedingOnce = true
        defer { isFeedingOnce = false }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        // 后台/可见性切换后 WKWebView 可能把 <video> 暂停或冻结；定期唤醒一次，
        // 让后续 captureFrame 拿到的是新帧而不是静止画面。
        if Date().timeIntervalSince(lastReviveKick) >= 1.0 {
            lastReviveKick = Date()
            _ = await host.reviveVideoForBackground()
        }
        guard let image = await host.snapshotImageForPiP() else {
            emptyFrameCount += 1
            return
        }
        feedCount += 1
        lastFrameAt = Date()
        guard let pixelBuffer = Self.makePixelBuffer(from: image, maxWidth: 480) else { return }
        enqueue(pixelBuffer: pixelBuffer)
    }

    private func enqueue(pixelBuffer: CVPixelBuffer) {
        var formatDesc: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard fdStatus == noErr, let formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let list = attachments as NSArray
            if let dict = list.firstObject as? NSMutableDictionary {
                dict[kCMSampleAttachmentKey_DisplayImmediately as NSString] = kCFBooleanTrue
                dict[kCMSampleAttachmentKey_NotSync as NSString] = kCFBooleanTrue
            }
        }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private static func makePixelBuffer(from image: UIImage, maxWidth: Int) -> CVPixelBuffer? {
        guard let cg = image.cgImage else { return nil }
        let srcW = cg.width
        let srcH = cg.height
        guard srcW > 0, srcH > 0 else { return nil }
        let scale = min(1.0, Double(maxWidth) / Double(srcW))
        var w = max(2, Int((Double(srcW) * scale).rounded()))
        var h = max(2, Int((Double(srcH) * scale).rounded()))
        w -= w % 2
        h -= h % 2

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pixelBuffer: CVPixelBuffer?
        let rc = CVPixelBufferCreate(
            kCFAllocatorDefault,
            w,
            h,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard rc == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pb
    }

    private static func makeSilentWAV(seconds: Double) -> Data {
        let sampleRate = 44100
        let channels = 1
        let bitsPerSample = 16
        let numSamples = Int(Double(sampleRate) * seconds)
        let dataSize = numSamples * channels * bitsPerSample / 8
        var data = Data()
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendU32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendU32(16)
        appendU16(1) // PCM
        appendU16(UInt16(channels))
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * channels * bitsPerSample / 8))
        appendU16(UInt16(channels * bitsPerSample / 8))
        appendU16(UInt16(bitsPerSample))
        data.append(contentsOf: Array("data".utf8))
        appendU32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        return data
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        startedCount += 1
        NSLog("[m7a-ios-pip] will start PiP")
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        NSLog("[m7a-ios-pip] PiP started")
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        lastError = error.localizedDescription
        NSLog("[m7a-ios-pip] failed to start PiP: %@", error.localizedDescription)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        stopCount += 1
        NSLog("[m7a-ios-pip] PiP stopped")
        stopSilentAudio()
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        return false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        // PiP 小窗只用来显示实时画面与保活，没有可暂停的播放内容。
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        // no-op
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        // PiP 小窗展示的是实时帧，不支持快进/快退。
        completionHandler()
    }
}