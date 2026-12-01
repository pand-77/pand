import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// 把本机 CarPlay 接收到的 H.264 自己解一遍，拿到 CVPixelBuffer 直接喂给熊猫编码器。
///
/// 为什么要有这条路：PandaPlay+ 1.5（真车上跑通的实现）就是这么干的 ——
/// 它的投影帧直接来自 CarPlay 解码回调（诊断项 `projection_frame_delivery=decoder_callback`、
/// `directFrames`、`projection_direct_frames=`）。我们原来靠 ReplayKit 抓应用内画面，
/// 要多等 2–4 秒预热，还会因为窗口/后台状态拿不到帧。
/// 这里复用显示层已经在用的那份 CMSampleBuffer（AVCC + 4 字节 NAL 长度），
/// 只是额外解一路出来，不改动显示路径。
final class CarPlayFrameTap {

    private var session: VTDecompressionSession?
    private var sessionFormat: CMVideoFormatDescription?
    private var failed = false
    private var decoded = 0
    private var errorLogged = false

    /// 解出来的像素帧，交给推流侧缩放 + 重编码。
    var onPixelBuffer: ((CVPixelBuffer) -> Void)?
    var onLog: ((String) -> Void)?
    /// 这路彻底解不出来时通知上层。
    var onFailure: ((String) -> Void)?

    /// 会话被系统作废（-12903）不稀奇：切前后台、参数集变化、CarPlay 重连都会来一下。
    /// 正确处理是扔掉旧会话、等下一个关键帧重建，而不是就此认输。
    private var rebuilds = 0
    private var consecutiveErrors = 0
    private var waitingForSync = true
    private var reportedFailure = false

    /// 编解码参数变了（分辨率/参数集），旧会话必须作废重建。
    private func makeSession(format: CMVideoFormatDescription) -> VTDecompressionSession? {
        // 注意：kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder 是 iOS 17 才有的键，
        // 本项目部署目标是 16.0，写它会编译不过。空 spec 让系统自己挑：能硬解就硬解，不行自动换软解。
        let spec: [String: Any] = [:]
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                  formatDescription: format,
                                                  decoderSpecification: spec as CFDictionary,
                                                  imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil,
                                                  decompressionSessionOut: &created)
        guard status == noErr, let created else {
            onLog?("CarPlayFrameTap 建解码器失败：\(status)")
            return nil
        }
        return created
    }

    /// 丢掉当前会话，下一帧重新建，并且先等一个关键帧再开始解。
    private func resetSession(reason: String) {
        if let old = session { VTDecompressionSessionInvalidate(old) }
        session = nil
        sessionFormat = nil
        decoded = 0
        consecutiveErrors = 0
        waitingForSync = true
        rebuilds += 1
        if rebuilds <= 8 { onLog?("CarPlayFrameTap 重建解码会话（第 \(rebuilds) 次）· \(reason)") }
        if rebuilds > 40 {
            failed = true
            reportFailure("⚠ 解码会话反复作废 \(rebuilds) 次 · 停掉这条路")
        }
    }

    /// 样本是不是关键帧（IDR）。重建会话后必须从关键帧起解，否则解出来全是花屏。
    private func isSync(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first else { return true }
        let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return !notSync
    }

    func submit(_ sample: CMSampleBuffer, format: CMVideoFormatDescription) {
        guard !failed else { return }
        let sameFormat = sessionFormat.map { CFEqual($0, format) } ?? false
        if session == nil || !sameFormat {
            if let old = session { VTDecompressionSessionInvalidate(old) }
            session = makeSession(format: format)
            sessionFormat = format
            decoded = 0
            waitingForSync = true
            if session == nil {
                failed = true
                reportFailure("⚠ 本机 CarPlay 帧自己解不开（解码器没建起来）")
                return
            }
        }
        // 重建后的第一帧必须是关键帧，P 帧先丢
        if waitingForSync {
            guard isSync(sample) else { return }
            waitingForSync = false
            onLog?("CarPlayFrameTap 从关键帧开始解")
        }
        guard let active = session else { return }
        let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        var infoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(active, sampleBuffer: sample, flags: flags,
                                                       infoFlagsOut: &infoFlags) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard status == noErr, let imageBuffer else {
                if !self.errorLogged {
                    self.errorLogged = true
                    self.onLog?("CarPlayFrameTap 解码失败：\(status)（帧可能还没等到关键帧）")
                }
                self.consecutiveErrors += 1
                // 连续解不出来：多半是会话作废了，重建一次继续，不算彻底失败
                if self.consecutiveErrors >= 30 {
                    self.resetSession(reason: "连续 \(self.consecutiveErrors) 帧解不出")
                }
                return
            }
            self.consecutiveErrors = 0
            if self.decoded == 0 {
                self.onLog?("CarPlayFrameTap 首帧已解出 · \(CVPixelBufferGetWidth(imageBuffer))×\(CVPixelBufferGetHeight(imageBuffer))")
            }
            self.decoded += 1
            self.onPixelBuffer?(imageBuffer)
        }
        if status != noErr {
            // -12903 是会话作废，重建即可；其它错误也先重建一次再说，别急着判定“拿不到明文”
            resetSession(reason: "送帧返回 \(status)")
        }
    }

    private func reportFailure(_ message: String) {
        onLog?(message)
        guard !reportedFailure else { return }
        reportedFailure = true
        onFailure?(message)
    }

    func invalidate() {
        if let old = session {
            VTDecompressionSessionWaitForAsynchronousFrames(old)
            VTDecompressionSessionInvalidate(old)
        }
        session = nil
        sessionFormat = nil
    }

    deinit { invalidate() }
}
