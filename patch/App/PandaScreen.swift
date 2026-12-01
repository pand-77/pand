import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import ReplayKit

/// 可推流的画面源：合成彩条和真机投屏共用同一套生命周期，会话层不用区分来源。
protocol PandaFrameSource: AnyObject {
    func start()
    func stop()
    func requestKeyframe()
}

/// 把本机屏幕（应用内 ReplayKit 采集）缩放成车机要的尺寸，编 H.264 annex-B 交给会话层。
///
/// 支持「预热」：车机还没开口时就开始采集、编码照常跑，只是没人接收；等车机说 0x0070
/// 时把 sink 接上、立刻要一个新关键帧（约 33ms 到）。ReplayKit 首次 startCapture 要花
/// 2–4 秒，如果等车机开口才开始采，车机等不到首帧就会自己断开（实测车机只等约 1 秒）。
final class PandaScreenSource: PandaFrameSource {

    private let width: Int
    private let height: Int
    private let fps: Int
    private let bitrate: Int

    private let queue = DispatchQueue(label: "Panda.Screen", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var encoder: H264Encoder?
    /// 轮换用的小缓冲池：编码器可能还握着上一帧的 surface，单缓冲会出现撕裂
    private var pool: [CVPixelBuffer] = []
    private var poolCursor = 0
    private var running = false
    private var keyframeRequested = false
    private var frameIndex = 0
    private var delivered = 0
    private var dropped = 0
    private var startedAt = Date()
    private var loggedSourceSize = false
    /// 外部喂像素（CarPlay 解码回调）时不再开 ReplayKit。
    private var externalFeed = false
    /// 外部喂帧的时间闸：CarPlay 可能 60fps，全收会把编码时间戳撑成两倍速
    private var lastFeedAt = 0.0

    /// 出帧去向。预热阶段为空，帧照常在编，只是没人接收。
    private let lock = NSLock()
    private var sink: ((Data, Bool) -> Void)?
    /// 最近编出来的一个关键帧：车机要帧时先把它补出去，别让它等现编的帧等到超时。
    private var lastKeyframe: Data?
    private var replayPending = false
    /// 累计编码帧数：只要进过 sink 就算，跨 start()/stop() 不清零（delivered 会清零，不能拿来判重）
    private var totalEncoded = 0
    /// 最后一次喂进来的像素。CarPlay 画面静止时上游几乎不给帧（实测 11 秒只来 1 个样本），
    /// 车机等不到数据就把整条会话 reset；这里按帧率把最后一帧反复送去编码，保证一直有帧出。
    private var lastPixel: CVPixelBuffer?
    private var ticker: DispatchSourceTimer?
    /// 日志出口：交给会话层，最终进原始工程那套诊断日志（设置里可导出）。
    var onLog: ((String) -> Void)?

    init(width: Int, height: Int, fps: Int = 30, bitrate: Int = 4_000_000) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
    }

    /// 接上真正的发送端。不补发旧缓存——旧 I 帧之后的 P 帧引用的是更新的 I 帧，
    /// 补发会让车机解出一段花屏。这里改成立刻要一个新关键帧，30fps 下约 33ms 就到。
    func setSink(_ handler: @escaping (Data, Bool) -> Void) {
        lock.lock()
        sink = handler
        let mark = totalEncoded
        replayPending = true
        lock.unlock()
        queue.async { [weak self] in self?.keyframeRequested = true }
        // 车机「数据开始」后只等一两秒就要首帧，而车上 CarPlay 解码那路只有 3–5 fps，
        // 现编一帧实测要 8 秒——车机等不到就把 10922/10711/10710 全 reset 了。
        // 所以先把手上的旧 I 帧补出去，分三次兜（第一次多半赶在车机连上 10710 之前）。
        for delay in [0.7, 1.6, 2.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.replayCachedKeyframe(mark: mark)
            }
        }
    }

    /// 现编的帧还没出来时，把预热期编好的关键帧补发一次；一旦有新帧进过 sink 就不再补。
    private func replayCachedKeyframe(mark: Int) {
        lock.lock()
        guard replayPending, totalEncoded == mark, let data = lastKeyframe, let handler = sink else {
            lock.unlock()
            return
        }
        replayPending = false
        lock.unlock()
        emitLog("→ 补发缓存关键帧 · \(data.count) 字节（预热期编好的，先让车机有画面）")
        handler(data, true)
    }

    func detachSink() {
        lock.lock(); sink = nil; lock.unlock()
    }

    func requestKeyframe() {
        queue.async { [weak self] in self?.keyframeRequested = true }
    }

    deinit {
        encoder?.invalidate()
    }

    /// 当前是不是「外部喂像素」模式（停流后仍保留，重启时要沿用）
    var isExternal: Bool { externalFeed }
    /// 外部像素这条路放弃时通知会话层：把 useCarPlayTap 关掉，
    /// 否则车机一连上，screenSource 会判定「模式不符」把已经在出帧的源拆了重建。
    var onExternalGiveUp: (() -> Void)?

    /// 走 1.5 那条路：像素由 CarPlay 解码回调提供，不开 ReplayKit。
    func startExternal() {
        externalFeed = true
        start()
    }

    /// CarPlay 解出来的像素直接进来。和 ReplayKit 那条共用缩放与编码。
    func feed(_ pixelBuffer: CVPixelBuffer) {
        guard running, externalFeed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFeedAt >= 1.0 / Double(max(1, fps)) else { return }
        lastFeedAt = now
        queue.async { [weak self] in
            guard let self else { return }
            self.lastPixel = pixelBuffer
            self.process(imageBuffer: pixelBuffer)
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            do {
                // 编码参数必须与合成彩条那条链路完全一致：彩条是目前唯一推上过车机屏的画面源，
                // 换源时只该换像素来源，不该顺带把编码器配置也换掉。
                let encoder = try H264Encoder(width: self.width, height: self.height, fps: self.fps,
                                              bitrate: self.bitrate) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let frame):
                        self.lock.lock()
                        let first = self.delivered == 0
                        self.delivered += 1
                        self.totalEncoded += 1
                        if frame.isKeyframe { self.lastKeyframe = frame.data }
                        let handler = self.sink
                        self.lock.unlock()
                        if first {
                            self.emitLog("PandaScreen 现编首帧已出 · \(frame.data.count) 字节")
                        }
                        handler?(frame.data, frame.isKeyframe)
                    case .failure:
                        self.dropped += 1
                    }
                }
                self.encoder = encoder
                self.pool = try (0..<3).map { _ in try Self.makeBuffer(width: self.width, height: self.height) }
                self.poolCursor = 0
                self.running = true
                self.lastFeedAt = 0
                self.frameIndex = 0
                self.delivered = 0
                self.dropped = 0
                self.startedAt = Date()
                self.loggedSourceSize = false
                if self.externalFeed {
                    self.startTicker()
                    self.scheduleExternalFallback()
                    self.emitLog("PandaScreen 像素来源 = 本机 CarPlay 解码回调（1.5 同款）· 目标 \(self.width)×\(self.height)")
                } else {
                    DispatchQueue.main.async { self.beginCapture() }
                }
            } catch {
                self.emitLog("PandaScreen 启动失败：\(error.localizedDescription)")
            }
        }
    }

    func stop() {
        DispatchQueue.main.async {
            let recorder = RPScreenRecorder.shared()
            if recorder.isRecording { recorder.stopCapture { _ in } }
        }
        lock.lock(); sink = nil; lastKeyframe = nil; replayPending = false; lock.unlock()
        ticker?.cancel(); ticker = nil; lastPixel = nil
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.running = false
            self.encoder?.invalidate()
            self.encoder = nil
            self.pool = []
        }
    }

    // MARK: - 采集

    private func beginCapture() {
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            queue.async { [weak self] in self?.running = false }
            self.emitLog("PandaScreen ReplayKit 不可用（是否被家长控制或屏幕使用时间限制）")
            return
        }
        recorder.isMicrophoneEnabled = false
        recorder.startCapture { [weak self] sampleBuffer, type, error in
            guard let self, error == nil, type == .video else { return }
            self.queue.async { self.consume(sampleBuffer) }
        } completionHandler: { error in
            // 以前只记失败、不记成功，日志里"预热投屏采集"之后就是空白，
            // 分不清是采集没起来还是没有帧被要。成功也打一行，下一轮就有判据。
            if let error {
                self.emitLog("PandaScreen 采集失败：\(error.localizedDescription)")
            } else {
                self.emitLog("PandaScreen 采集已启动（应用内 ReplayKit）· 目标 \(self.width)×\(self.height)")
            }
        }
    }

    /// CarPlay 只在画面变化时才给帧，静止时能停十几秒。按帧率把最后一帧重复送编码，
    /// 让车机那边一直有数据可收（静止画面重编出来的 P 帧只有几百字节）。
    private func startTicker() {
        ticker?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2, repeating: 1.0 / Double(max(1, fps)))
        timer.setEventHandler { [weak self] in
            guard let self, self.running, self.externalFeed else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastFeedAt > 0.08 else { return }
            guard let pixel = self.lastPixel else { return }
            self.process(imageBuffer: pixel)
        }
        timer.resume()
        ticker = timer
    }

    /// 兜底一：起流后 12 秒还没吃到任何 CarPlay 像素，就先退回 ReplayKit 出画面。
    /// 8.9 把这层去掉只留"解码失败才降级"，可 CarPlay 会话根本没起来时 tap 压根不会被调用、
    /// 也就不会报失败，结果车机要帧要了 10 秒我们一帧没发（18:45:56 那轮就是这么断的）。
    /// 8.16：2.5 秒放宽到 12 秒——CarMode 是 0x4301 发出同秒连上，但我们的 0x4301 要轮换地址重试，
    /// 万一第 2、3 次才连上，2.5 秒就退回抓屏会把刚起来的 CarPlay 又丢掉。
    private func scheduleExternalFallback() {
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.running, self.externalFeed, self.frameIndex == 0 else { return }
            self.emitLog("⚠ 2.5 秒没收到 CarPlay 像素 · 先退回 ReplayKit 出画面")
            self.fallbackToCapture()
        }
    }

    /// 兜底二：CarPlay 那路确认解不出来（帧加密 / 参数集没到）时换回 ReplayKit。
    /// 只由 tap 的失败回调触发——不按时间猜，免得 CarPlay 还在协商就被降级。
    func fallbackToCapture() {
        guard externalFeed else { return }
        externalFeed = false
        onExternalGiveUp?()
        emitLog("⚠ CarPlay 像素不可用 · 自动改回 ReplayKit 抓屏")
        guard running else { return }
        DispatchQueue.main.async { [weak self] in self?.beginCapture() }
    }

    private func emitLog(_ message: String) {
        if let onLog { onLog(message) } else { NSLog("%@", message) }
    }

    private func consume(_ sampleBuffer: CMSampleBuffer) {
        guard let source = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        process(imageBuffer: source)
    }

    private func process(imageBuffer source: CVPixelBuffer) {
        guard running, let encoder, !pool.isEmpty else { return }
        let dest = pool[poolCursor % pool.count]
        poolCursor += 1
        guard scale(source, into: dest) else { return }
        var keyframe = keyframeRequested
        if keyframe { keyframeRequested = false }
        if frameIndex % max(1, fps) == 0 { keyframe = true }
        let time = CMTime(value: Int64(frameIndex), timescale: CMTimeScale(fps))
        frameIndex += 1
        do {
            try encoder.encode(dest, presentationTime: time, forceKeyframe: keyframe)
        } catch {
            dropped += 1
        }
    }

    /// 等比缩放到车机尺寸，四周留黑边（letterbox）。
    /// 竖着拿手机时如果按「裁剪填满」处理，只剩中间一条横带，看不清是什么；
    /// 留黑边至少整屏内容都在，横过来拿就是满屏。
    private func scale(_ source: CVPixelBuffer, into dest: CVPixelBuffer) -> Bool {
        let srcW = CGFloat(CVPixelBufferGetWidth(source))
        let srcH = CGFloat(CVPixelBufferGetHeight(source))
        guard srcW > 0, srcH > 0 else { return false }
        let factor = min(CGFloat(width) / srcW, CGFloat(height) / srcH)
        let outW = (srcW * factor).rounded()
        let outH = (srcH * factor).rounded()
        let originX = ((CGFloat(width) - outW) / 2).rounded()
        let originY = ((CGFloat(height) - outH) / 2).rounded()
        if !loggedSourceSize {
            loggedSourceSize = true
            emitLog("PandaScreen 原始 \(Int(srcW))×\(Int(srcH)) → \(Int(outW))×\(Int(outH))，留黑边居中")
        }
        let placed = CIImage(cvPixelBuffer: source)
            .transformed(by: CGAffineTransform(scaleX: factor, y: factor))
            .transformed(by: CGAffineTransform(translationX: originX, y: originY))
        let canvas = CIImage(color: .black)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        ciContext.render(placed.composited(over: canvas), to: dest,
                         bounds: CGRect(x: 0, y: 0, width: width, height: height),
                         colorSpace: CGColorSpaceCreateDeviceRGB())
        return true
    }

    private static func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "PandaScreen", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "无法分配 \(width)×\(height) 画面（\(status)）"])
        }
        return buffer
    }
}
