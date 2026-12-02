import Foundation
import Network

/// 亿连（E-Link）输出。车机是连接发起方：
/// 手机在本机监听 10710（视频）/ 10711（协商）/ 10922（ECP），车机连入后按抓包时序一问一答。
/// 视频帧封装：[UInt32 LE = annexB.count][00 00 00 01][NAL ...]
final class YilianOutput: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?

    private enum Channel: String, CaseIterable {
        case video = "10710"
        case nego = "10711"
        case ecp = "10922"
    }

    private let queue = DispatchQueue(label: "TDSCarKit.yilian")
    private var listeners: [Channel: NWListener] = [:]
    private var connections: [Channel: NWConnection] = [:]

    private var negoBuffer = Data()
    private var ecpBuffer = Data()

    private var pending: Data?
    private var lastSent: Data?
    private var needKeyframe = true
    private var sentFrames = 0
    private var emptyReplies = 0
    private var started = false
    private var lastReport = Date.distantPast

    /// 抓包实测的 10711 协商应答与 0x40 回执
    private static let negoReply = Data([0x11, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
                                         0x02, 0x00, 0x00, 0x00, 0x00, 0x04, 0xF0, 0x01])
    private static let negoAck = Data([0x41, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

    func start(videoPort: UInt16 = 10710, negoPort: UInt16 = 10711, ecpPort: UInt16 = 10922) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.listen(videoPort, as: .video)
            self.listen(negoPort, as: .nego)
            self.listen(ecpPort, as: .ecp)
            self.log(CWL("亿连：本机监听 {1} 视频 / {2} 协商 / {3} ECP",
                         [String(videoPort), String(negoPort), String(ecpPort)]))
        }
    }

    func append(_ data: Data, codec: VideoCodec) {
        queue.async { [weak self] in
            guard let self, self.started, codec == .h264 else { return }
            let key = Self.isKeyframe(data, codec: codec)
            if key { self.needKeyframe = false }
            guard !self.needKeyframe || key else { return }
            self.pending = data
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            for (_, connection) in self.connections { connection.cancel() }
            self.connections.removeAll()
            for (_, listener) in self.listeners { listener.cancel() }
            self.listeners.removeAll()
            self.pending = nil
            self.lastSent = nil
            self.negoBuffer.removeAll()
            self.ecpBuffer.removeAll()
            self.started = false
            self.needKeyframe = true
        }
    }

    private func listen(_ port: UInt16, as channel: Channel) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = true
        guard let endpointPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: parameters, on: endpointPort) else {
            log(CWL("亿连：端口 {1} 监听创建失败", [String(port)]))
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, as: channel)
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.log(CWL("亿连：{1} 已就绪", [channel.rawValue]))
            case .failed(let error):
                self?.log(CWL("亿连：{1} 监听失败 {2}", [channel.rawValue, String(describing: error)]))
            default:
                break
            }
        }
        listener.start(queue: queue)
        listeners[channel] = listener
    }

    private func accept(_ connection: NWConnection, as channel: Channel) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.log(CWL("亿连：车机连入 {1} ← {2}",
                             [channel.rawValue, String(describing: connection.endpoint)]))
                if channel == .video { self.onState?(CWL("车机已连")) }
                self.receive(on: connection, as: channel)
            case .failed(let error):
                self.log(CWL("亿连：{1} 失败 {2}", [channel.rawValue, String(describing: error)]))
                self.drop(channel)
            case .cancelled:
                self.drop(channel)
            default:
                break
            }
        }
        connections[channel]?.cancel()
        connections[channel] = connection
        connection.start(queue: queue)
    }

    private func drop(_ channel: Channel) {
        connections[channel] = nil
        if channel == .video {
            onState?(CWL("车机断开"))
            pending = nil
            lastSent = nil
        }
        if channel == .nego { negoBuffer.removeAll() }
        if channel == .ecp { ecpBuffer.removeAll() }
    }

    private func receive(on connection: NWConnection, as channel: Channel) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.handle(data, as: channel) }
            if complete || error != nil {
                self.log(CWL("亿连：{1} 连接结束", [channel.rawValue]))
                connection.cancel()
                return
            }
            self.receive(on: connection, as: channel)
        }
    }

    private func handle(_ data: Data, as channel: Channel) {
        switch channel {
        case .video:
            // 车机每次发 8 字节 0x72 请求，按 8 字节切分
            let bytes = [UInt8](data)
            var index = 0
            while index + 8 <= bytes.count {
                if bytes[index] == 0x72 { replyVideo() }
                index += 8
            }
        case .nego:
            negoBuffer.append(data)
            parseNego()
        case .ecp:
            ecpBuffer.append(data)
            parseECP()
        }
    }

    private func parseNego() {
        while negoBuffer.count >= 8 {
            let header = [UInt8](negoBuffer.prefix(8))
            let type = UInt16(header[0]) | UInt16(header[1]) << 8
            let length = Int(UInt16(header[2]) | UInt16(header[3]) << 8)
            guard negoBuffer.count >= 8 + length else { return }
            negoBuffer.removeFirst(8 + length)
            switch type {
            case 0x0010:
                send(Self.negoReply, on: .nego)
                log(CWL("亿连：协商应答（参数 {1} 字节）", [String(length)]))
            case 0x0040:
                send(Self.negoAck, on: .nego)
            default:
                break
            }
        }
    }

    private func parseECP() {
        while ecpBuffer.count >= 16 {
            let header = [UInt8](ecpBuffer.prefix(16))
            let type = UInt16(header[0]) | UInt16(header[1]) << 8
            let seq = UInt16(header[2]) | UInt16(header[3]) << 8
            let total = Int(UInt32(header[4]) | UInt32(header[5]) << 8
                            | UInt32(header[6]) << 16 | UInt32(header[7]) << 24)
            guard total >= 16, ecpBuffer.count >= total else { return }
            ecpBuffer.removeFirst(total)

            // 回执：type + 1，同序号，长度 16，ack 填对方序号
            var reply = Data(capacity: 16)
            var replyType = (type + 1).littleEndian
            withUnsafeBytes(of: &replyType) { reply.append(contentsOf: $0) }
            var replySeq = seq.littleEndian
            withUnsafeBytes(of: &replySeq) { reply.append(contentsOf: $0) }
            var replyLength = UInt32(16).littleEndian
            withUnsafeBytes(of: &replyLength) { reply.append(contentsOf: $0) }
            var ack = UInt32(seq).littleEndian
            withUnsafeBytes(of: &ack) { reply.append(contentsOf: $0) }
            reply.append(contentsOf: [0, 0, 0, 0])
            send(reply, on: .ecp)
        }
    }

    private func replyVideo() {
        guard let connection = connections[.video] else { return }
        let frame = pending ?? lastSent
        pending = nil
        if let frame {
            var packet = Data(capacity: frame.count + 4)
            var length = UInt32(frame.count).littleEndian
            withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
            packet.append(frame)
            connection.send(content: packet, completion: .contentProcessed { _ in })
            lastSent = frame
            sentFrames += 1
        } else {
            connection.send(content: Data([0, 0, 0, 0]), completion: .contentProcessed { _ in })
            emptyReplies += 1
        }
        reportIfNeeded()
    }

    private func send(_ data: Data, on channel: Channel) {
        connections[channel]?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func reportIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastReport) >= 5 else { return }
        lastReport = now
        log(CWL("亿连：已推 {1} 帧，空包 {2}", [String(sentFrames), String(emptyReplies)]))
    }

    private static func isKeyframe(_ data: Data, codec: VideoCodec) -> Bool {
        guard let units = try? AnnexB.units(in: data) else { return false }
        return units.contains { codec.isRandomAccess($0) }
    }

    private func log(_ message: String) {
        onLog?(message)
        DispatchQueue.main.async { NSLog("[亿连] %@", message) }
    }
}
