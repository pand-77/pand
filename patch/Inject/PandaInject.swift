import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Network
import ObjectiveC
import UIKit

/// 注入版入口：装进 1.0.5「能用版」里，借它已经跑通的 CarPlay 接收链路拿画面，
/// 再把画面按熊猫车机的亿连协议推出去。
///
/// 为什么必须有个屏上状态条：注入出去以后，成不成只有日志能说明，
/// 而导日志要来回折腾。屏幕上一个小条，看一眼就知道库有没有加载、有没有抓到帧、车机连没连。

// MARK: - 日志

enum TDSInjectLog {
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

    /// 最后一条消息，给屏上状态条的第二行用。
    private static let lock = NSLock()
    private static var lastLine = ""
    /// 只保留“有用的”那条：进度类刷屏（已转交/解码）不覆盖它，
    /// 免得车机刚连上那一句被 10 秒一次的进度冲掉。
    private static var importantLine = ""
    static var latest: String {
        lock.lock(); defer { lock.unlock() }
        return importantLine.isEmpty ? lastLine : importantLine
    }

    /// 把日志尾部捞出来（日志页用）
    static func tail(maxLines: Int) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return "（还没有日志）\n"
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let start = max(0, lines.count - maxLines)
        return lines[start...].joined(separator: "\n")
    }

    /// 宿主自己的日志。App 里那个「导出日志」导出的是 carwithin-*.log，
    /// 把我们的话追加进去，用户按原来的习惯导出就能看到亿连在干什么。
    /// 它不一定在 Documents，所以按常见目录挨个找，取最新改动的那一个。
    private static var mirror: URL?
    private static var lastLookup = Date.distantPast
    private static var mirrorMisses = 0

    private static func newestLog(in dir: String, depth: Int) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        var best: URL?
        var bestDate = Date.distantPast
        for name in names {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if depth > 0, let nested = newestLog(in: url.path, depth: depth - 1),
                   let date = try? nested.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate, date > bestDate {
                    bestDate = date; best = nested
                }
                continue
            }
            guard name.hasPrefix("carwithin-"), name.hasSuffix(".log") else { continue }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            if date > bestDate { bestDate = date; best = url }
        }
        return best
    }

    private static func mirrorTarget() -> URL? {
        if let current = mirror, FileManager.default.fileExists(atPath: current.path) { return current }
        let now = Date()
        guard now.timeIntervalSince(lastLookup) > 3 else { return mirror }
        lastLookup = now
        let root = NSHomeDirectory()
        var best: URL?
        var bestDate = Date.distantPast
        // Documents 里没有就往下扎，Library 里目录多，深度给足但不无限递归
        for candidate in [root + "/Documents", root + "/Library/Caches",
                          root + "/Library/Application Support", root + "/Library", root + "/tmp"] {
            guard let url = newestLog(in: candidate, depth: 3),
                  let date = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate else { continue }
            if date > bestDate { bestDate = date; best = url }
        }
        mirror = best
        if best == nil {
            mirrorMisses += 1
            if mirrorMisses == 3 {
                NSLog("[注入] 沙盒里没找到 carwithin-*.log，只写自己的文件")
            }
        }
        return best
    }

    static func write(_ message: String) {
        NSLog("[注入] %@", message)
        lock.lock()
        lastLine = message
        if !message.hasPrefix("已转交") && !message.hasPrefix("解码：") {
            importantLine = message
        }
        lock.unlock()
        let now = stamp.string(from: Date())
        queue.async {
            let own = "[" + now + "] " + message + "\n"
            let url = URL(fileURLWithPath: path)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(Data(own.utf8)); try? handle.close()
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

// MARK: - 日志页（浏览器直接看）

/// 宿主的「导出日志」只会导出它自己的日志，我们的话进不去；
/// 所以自己开一个只读的 HTTP 页，Safari 打开就能看到亿连这边的完整日志。
final class TDSLogServer {
    static let shared = TDSLogServer()

    private let queue = DispatchQueue(label: "tds.log.server")
    private var listener: NWListener?

    func start(port: UInt16 = 9788) {
        guard listener == nil, let endpoint = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let listener = try NWListener(using: .tcp, on: endpoint)
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    TDSLog("✓ 日志页已开：Safari 打开 http://本机IP:\(port)")
                case let .failed(error):
                    TDSLog("✗ 日志页端口起不来：\(error)")
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            TDSLog("✗ 日志页起不来：\(error)")
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            var body: String
            var extra = ""
            var type = "text/plain; charset=utf-8"
            if path.hasPrefix("/dl") {
                // 一键下载成 txt，Safari 存到「文件」里，再转发出来
                body = TDSInjectLog.tail(maxLines: 3000)
                extra = "Content-Disposition: attachment; filename=panda-inject.txt\r\n"
            } else if path.hasPrefix("/log") {
                body = TDSInjectLog.tail(maxLines: 300)
            } else {
                type = "text/html; charset=utf-8"
                // HTML 里统一用单引号，省得跟 Swift 字符串转义打架
                body = "<!DOCTYPE html><meta name='viewport' content='width=device-width'>"
                    + "<body style='font:17px -apple-system;margin:24px'>"
                    + "<h3>亿连日志</h3>"
                    + "<p><a style='display:block;padding:16px;margin:12px 0;background:#0a84ff;"
                    + "color:#fff;border-radius:10px;text-align:center;text-decoration:none' "
                    + "href='/dl'>下载日志（panda-inject.txt）</a></p>"
                    + "<p><a style='display:block;padding:16px;margin:12px 0;background:#3a3a3c;"
                    + "color:#fff;border-radius:10px;text-align:center;text-decoration:none' "
                    + "href='/log'>在线查看</a></p>"
                    + "<p style='color:#888;font-size:13px'>文件会存到「文件」App 的下载项里。</p>"
                    + "</body>"
            }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n" + extra
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((head + body).utf8),
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

// MARK: - 屏上状态条

final class TDSBadge {
    static let shared = TDSBadge()

    private var window: UIWindow?
    private var label: UILabel?
    private var tries = 0

    var samples = 0
    var fed = 0
    var connected = false

    func show() {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let scene else {
            tries += 1
            if tries < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.show() }
            } else {
                TDSLog("✗ 拿不到窗口场景，状态条没挂上（不影响推流）")
            }
            return
        }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.isUserInteractionEnabled = false
        let host = UIViewController()
        host.view.backgroundColor = .clear
        let label = UILabel(frame: CGRect(x: 10, y: 46, width: 300, height: 34))
        label.font = UIFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        label.textAlignment = .center
        label.numberOfLines = 2
        label.layer.cornerRadius = 6
        label.clipsToBounds = true
        label.autoresizingMask = [.flexibleWidth]
        host.view.addSubview(label)
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        self.label = label
        refresh()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
        TDSLog("✓ 状态条已挂上（屏幕左上角）")
    }

    func refresh() {
        let car = connected ? "已连" : "未连"
        var detail = TDSInjectLog.latest
        if detail.count > 26 { detail = String(detail.suffix(26)) }
        label?.text = "亿连 v9.5 · 样本 \(samples) 帧 \(fed) · 车机 \(car)\n" + detail
    }
}

// MARK: - 画面抓取

/// CarPlay 的画面在宿主里最终都会进 `AVSampleBufferDisplayLayer`。
/// 这里不改它的显示路径，只是把同一份 CMSampleBuffer 多解一路出来，
/// 得到 CVPixelBuffer 后交给 PandaSession 重编码成熊猫要的 H.264。
final class TDSFrameTap {
    static let shared = TDSFrameTap()

    private let queue = DispatchQueue(label: "tds.inject.tap")
    private var decoder: CarPlayFrameTap?
    private var sink: ((CVPixelBuffer) -> Void)?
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
        TDSBadge.shared.fed = fed
        sink?(buffer)
        let now = Date()
        if now.timeIntervalSince(lastLog) > 10 {
            lastLog = now
            TDSLog("已转交 \(fed) 帧（收到样本 \(TDSBadge.shared.samples) 个）")
        }
    }

    func handle(_ sample: CMSampleBuffer) {
        TDSBadge.shared.samples += 1
        let seen = TDSBadge.shared.samples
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
        let session = PandaSession { message in
            if message.contains("已连接 · ") || message.contains("CLIENT_INFO") {
                TDSBadge.shared.connected = true
            }
            TDSLog("亿连：" + message)
        }
        self.session = session
        PandaSession.useScreenCapture = true
        PandaSession.useCarPlayTap = true
        // 车机在 10710 上是「发一个 0x0072 要一帧」的拉模式。
        // 之前连续灌帧，车机收下 3 帧就把 10710/10711/10922 全挂了；
        // 改成严格一问一答：它要一帧我们给一帧。
        PandaSession.continuousPush = false
        PandaSession.livePull = true
        // 万一它还是挂断重连，每条新数据口自动换一种封装，一次装机能试完候选
        PandaSession.autoCycle = true
        session.prewarmScreen()
        var options = PandaSession.Options()
        options.target = target
        options.probe = target.isEmpty
        session.start(options)
        TDSFrameTap.shared.attach { [weak session] buffer in
            session?.feedCarPlayFrame(buffer)
        }
        TDSLog("★ 亿连已启动 · CarPlay 画面 → 10710/10711 → 车机 \(target.isEmpty ? "（10930 探测）" : target)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            let seen = TDSBadge.shared.samples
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
        TDSLog("注入版 v9.5 已加载")
        TDSInject.installHook()
        TDSBadge.shared.show()
        TDSLogServer.shared.start()
        // 让宿主先把界面和 CarPlay 接收器准备好，再挂亿连，避免抢端口
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            TDSInject.start()
        }
    }
}
