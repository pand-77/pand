import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ObjectiveC
import UIKit

/// 注入版入口：装进 1.0.5「能用版」里，借它已经跑通的 CarPlay 接收链路拿画面，
/// 再把画面按熊猫车机的亿连协议推出去。

// MARK: - 日志

enum TDSInjectLog {
    /// 自己的日志文件（Filza 之类能看的备份）
    static let path: String = {
        let dir = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        return (dir as NSString).appendingPathComponent("panda-inject.log")
    }()

    private static let queue = DispatchQueue(label: "tds.inject.log")
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// 宿主自己的日志文件。App 里那个「导出日志」按钮只会导出 carwithin-*.log，
    /// 所以把我们的话也追加进去，用户按原来的习惯导出就能看到亿连在干什么。
    private static var mirror: URL?
    private static var lastLookup = Date.distantPast

    private static func mirrorTarget() -> URL? {
        if let current = mirror, FileManager.default.fileExists(atPath: current.path) { return current }
        let now = Date()
        guard now.timeIntervalSince(lastLookup) > 5 else { return mirror }
        lastLookup = now
        let dir = (path as NSString).deletingLastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        let logs = names.filter { $0.hasPrefix("carwithin-") && $0.hasSuffix(".log") }.sorted()
        mirror = logs.last.map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
        return mirror
    }

    static func write(_ message: String) {
        NSLog("[注入] %@", message)
        let now = stamp.string(from: Date())
        queue.async {
            let own = "[" + now + "] " + message + "\n"
            let url = URL(fileURLWithPath: path)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(own.utf8))
                try? handle.close()
            } else {
                try? own.write(to: url, atomically: true, encoding: .utf8)
            }
            if let target = mirrorTarget(), let handle = try? FileHandle(forWritingTo: target) {
                handle.seekToEndOfFile()
                handle.write(Data((now + "  [亿连] " + message + "\n").utf8))
                try? handle.close()
            }
        }
    }
}

func TDSLog(_ message: String) { TDSInjectLog.write(message) }

// MARK: - 画面抓取

/// CarPlay 的画面在宿主里最终都会进 `AVSampleBufferDisplayLayer`。
/// 这里不改它的显示路径，只是把同一份 CMSampleBuffer 多解一路出来，
/// 得到 CVPixelBuffer 后交给 PandaSession 重编码成熊猫要的 H.264。
final class TDSFrameTap {
    static let shared = TDSFrameTap()

    private let queue = DispatchQueue(label: "tds.inject.tap")
    private var decoder: CarPlayFrameTap?
    private var sink: ((CVPixelBuffer) -> Void)?
    private(set) var sampleCount = 0
    private var fed = 0
    private var lastLog = Date.distantPast

    func attach(sink: @escaping (CVPixelBuffer) -> Void) {
        queue.async {
            guard self.decoder == nil else { return }
            let tap = CarPlayFrameTap()
            tap.onLog = { TDSLog("解码：" + $0) }
            tap.onPixelBuffer = { [weak self] buffer in self?.deliver(buffer) }
            tap.onFailure = { TDSLog("解码失败：" + $0) }
            self.decoder = tap
            self.sink = sink
            TDSLog("画面抓取已挂上（等 CarPlay 出第一帧）")
        }
    }

    private func deliver(_ buffer: CVPixelBuffer) {
        fed += 1
        sink?(buffer)
        let now = Date()
        if now.timeIntervalSince(lastLog) > 10 {
            lastLog = now
            TDSLog("已转交 \(fed) 帧（收到样本 \(sampleCount) 个）")
        }
    }

    func handle(_ sample: CMSampleBuffer) {
        sampleCount += 1
        let seen = sampleCount
        if seen == 1 { TDSLog("拿到第一个 CarPlay 视频样本") }
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0 else { return }
        // 有些路径给的是已解码的像素帧，直接用；否则自己解一遍。
        if let pixels = CMSampleBufferGetImageBuffer(sample) {
            deliver(pixels)
            return
        }
        guard let format = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video else { return }
        queue.async { self.decoder?.submit(sample, format: format) }
    }
}

extension AVSampleBufferDisplayLayer {
    /// 交换后，这一行调用的是系统原实现。
    @objc func tds_hookEnqueue(_ sample: CMSampleBuffer) {
        self.tds_hookEnqueue(sample)
        TDSFrameTap.shared.handle(sample)
    }
}

// MARK: - 启动

enum TDSInject {
    private(set) static var session: PandaSession?
    private static var started = false

    static func installHook() {
        let cls = AVSampleBufferDisplayLayer.self
        // 用字符串取选择器：AVSampleBufferDisplayLayer 同时被 AVQueuedSampleBufferRendering
        // 协议声明了 enqueue(_:)，写 #selector 会撞上歧义，编译期就过不去。
        let originalSelector = NSSelectorFromString("enqueueSampleBuffer:")
        let hookedSelector = NSSelectorFromString("tds_hookEnqueue:")
        guard let original = class_getInstanceMethod(cls, originalSelector),
              let hooked = class_getInstanceMethod(cls, hookedSelector) else {
            TDSLog("✗ 没找到 enqueueSampleBuffer:，抓不到画面")
            return
        }
        method_exchangeImplementations(original, hooked)
        TDSLog("✓ 已接管 AVSampleBufferDisplayLayer 的画面回调")
    }

    static func start() {
        guard !started else { return }
        started = true
        let target = UserDefaults.standard.string(forKey: "panda.target") ?? ""
        let session = PandaSession { message in TDSLog("亿连：" + message) }
        self.session = session
        PandaSession.useScreenCapture = true
        PandaSession.useCarPlayTap = true
        session.prewarmScreen()
        var options = PandaSession.Options()
        options.target = target
        options.probe = target.isEmpty
        session.start(options)
        TDSFrameTap.shared.attach { [weak session] buffer in
            session?.feedCarPlayFrame(buffer)
        }
        TDSLog("★ 亿连已启动 · CarPlay 画面 → 10710/10711 → 车机 \(target.isEmpty ? "（10930 探测）" : target)")
        TDSLog("日志文件：" + TDSInjectLog.path)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            let seen = TDSFrameTap.shared.sampleCount
            if seen == 0 {
                TDSLog("⚠ 20 秒没拿到任何 CarPlay 视频样本：宿主可能没用 AVSampleBufferDisplayLayer 显示，需要换抓帧点")
            } else {
                TDSLog("20 秒内拿到 \(seen) 个样本")
            }
        }
    }
}

@_cdecl("tdspanda_init")
public func tdspandaInit() {
    DispatchQueue.main.async {
        TDSLog("注入版 v9.2 已加载")
        TDSInject.installHook()
        // 让宿主先把界面和 CarPlay 接收器准备好，再挂亿连，避免抢端口
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            TDSInject.start()
        }
    }
}
