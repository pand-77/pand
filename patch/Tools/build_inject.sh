#!/usr/bin/env bash
# 把亿连协议以 dylib 形式挂进 1.0.5「能用版」，产出 XiaoXiongMao.ipa。
# 必须在 macOS + Xcode 上跑（GitHub Actions 的 macos-14 / macos-15 都行）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
BASE="$(ls Inject/base/*.ipa | head -1)"
VERSION="$(cat VERSION)"
echo "基底包：$BASE"
echo "版本：$VERSION"

rm -rf Out work Payload
mkdir -p Out work

# 0) 构建期源码小修：失败就中止，免得悄悄编出旧行为
python3 - <<'FIX'
import sys

def patch(path, old, new, label):
    text = open(path, encoding='utf-8').read()
    if new in text and old not in text:
        print("  ✓ %s（已是新版）" % label)
        return
    if old not in text:
        sys.exit("  ✗ %s 找不到目标行：%s" % (label, old))
    open(path, 'w', encoding='utf-8').write(text.replace(old, new))
    print("  ✓ %s" % label)

def patch_any(path, olds, new, label):
    """同一处历史上换过几次默认值：任一旧值命中都算，全部都没有才中止。"""
    text = open(path, encoding='utf-8').read()
    if new in text:
        print("  ✓ %s（已是新版）" % label)
        return
    for old in olds:
        if old in text:
            open(path, 'w', encoding='utf-8').write(text.replace(old, new))
            print("  ✓ %s" % label)
            return
    sys.exit("  ✗ %s 找不到任何旧值：%s" % (label, " / ".join(olds)))

# 预热源的复用 key 里带了码率：预热时拿不到协商值用 4_000_000，起流时用协商的
# 4_194_304，两者不等 → 起流时把已经跑起来的预热源拆掉重建，
# 车机在 0x0070 之后等这 8 秒等不到帧就把 10922/10711/10710 全 reset。
patch('App/PandaSession.swift',
      r'let key = "\(width)x\(height)x\(bitrate)"',
      r'let key = "\(width)x\(height)"',
      '预热源 key 去掉码率')

# 1.5（pandplay.ipa）逆出来的事实：视频口的帧就是「4 字节小端长度 + annex-B」整帧
# —— 0x100005700 产帧、0x100005d28 发送，头部 4 字节由 __const 0x3EB040 的
# {0,-8,-16,-24} 移位打包；全二进制里 0x73 从未作为立即数出现，也没有 4096 分片。
patch_any('App/PandaSession.swift',
          ['static var liveStyle: Int = 8', 'static var liveStyle: Int = 9'],
          'static var liveStyle: Int = 1',
          '默认封装改回风格 1（4 字节小端长度 + annex-B 整帧）')

patch_any('Inject/PandaInject.swift', ['注入版 v9.5 已加载', '注入版 v9.8 已加载', '注入版 v9.9 已加载', '注入版 v9.10 已加载', '注入版 v9.11 已加载'], '注入版 v9.12 已加载', '注入版版本号')
patch_any('Inject/PandaInject.swift', ['亿连 v9.5 ·', '亿连 v9.8 ·', '亿连 v9.9 ·', '亿连 v9.10 ·', '亿连 v9.11 ·'], '亿连 v9.12 ·', '状态条版本号')

# ── r46：把「问答」改回「推流」 ───────────────────────────────────────────
# 真机 r45：车机连上 10710、发一次 0x0072，我们严格按一问一答只回了 1 帧，
# 之后 617 毫秒整条 10922/10711/10710 被拆。1.0.5 自己的实现（PxcConnection.start /
# TailingConnection.sendH264）与 1.5 都是「连上就按帧率持续写」，0x0072 只用来
# 触发 forceKeyframe（onKeyframeRequest），不是「给一帧的许可证」。
patch('Inject/PandaInject.swift',
      'PandaSession.continuousPush = false',
      'PandaSession.continuousPush = true',
      '连续推流（对齐宿主：连上就按帧率写，0x0072 只触发关键帧）')

# ── r46：媒体流首包补 8 字节流头 ─────────────────────────────────────────
# 1.0.5 的 TailingProtocol.h264(_:includePrefix:)（0x100198050）在 includePrefix 为真时
# 先塞 8 字节（Data(count: 8) 全零）再写 4 字节小端长度；TailingConnection.sendH264
# （0x100185b9c）用 `includePrefix = 1 - [self+0x120]`，即**每条流只有第一包带**。
# 车机若按「8 字节头 + u32 长度 + 载荷」解析，而我们从第一字节就是长度字段，
# 它会把 annex-B 的 00 00 00 01 当成头、把 SPS 前 4 字节当成长度（≈6.7 亿），
# 于是死等 → 约 614 毫秒读超时 → 拆会话。这与 r42(519ms)/r45(617ms) 完全吻合。
patch('App/PandaSession.swift',
      '    private var fpsCap = 30',
      '    private var fpsCap = 30\n    /// 媒体流首包是否已经补过 8 字节流头（每条流一次）\n    private var mediaPrefixSent = false',
      '新增首包流头标记')

patch('App/PandaSession.swift',
      '        guard packet.count <= 8 * 1024 * 1024 else { return }',
      '        if !mediaPrefixSent {\n'
      '            mediaPrefixSent = true\n'
      '            packet = Data(repeating: 0, count: 8) + packet\n'
      '            log("→ 首包补 8 字节流头（对齐宿主 TailingConnection.includePrefix）· 之后纯 4 字节长度")\n'
      '        }\n'
      '        guard packet.count <= 8 * 1024 * 1024 else { return }',
      '首包补 8 字节流头')

patch('App/PandaSession.swift',
      '                videoKeyframeSent = false\n                videoPortWarned = false',
      '                videoKeyframeSent = false\n                videoPortWarned = false\n                mediaPrefixSent = false',
      '换数据口时流头重发')

# 真机 07:41:00 那轮：注入启动后 12 秒等不到 CarPlay 像素就永久退回 ReplayKit，
# 而 CarPlay 是用户点「本机 CarPlay」之后再 ~8 秒才出首帧（07:41:41 启动 → 07:41:49 首帧）。
# 用户手慢一点就整个废掉，推给车机的是手机桌面镜像。窗口放到 60 秒。
patch('App/PandaScreen.swift',
      'queue.asyncAfter(deadline: .now() + 12)',
      'queue.asyncAfter(deadline: .now() + 60)',
      'CarPlay 像素等待窗口 12s → 60s')
patch('App/PandaScreen.swift',
      '⚠ 2.5 秒没收到 CarPlay 像素 · 先退回 ReplayKit 出画面',
      '⚠ 60 秒没收到 CarPlay 像素 · 先退回 ReplayKit 出画面',
      '兜底日志改成真实秒数')

# 仓库里的注入入口还是 v9.5 那份：autoCycle = true（会每轮换封装）且没有 liveStyle。
# 真机已经确认「风格 1 + 不轮换」才是对的，这里一次性改死，别让两处默认值互相打架。
INJ = open('Inject/PandaInject.swift', encoding='utf-8').read()
if 'enableMediaControlStart' in INJ:
    print("  ✓ 注入开关（已是新版）")
else:
    OLD_INJ = "        PandaSession.autoCycle = true\n"
    NEW_INJ = ("        PandaSession.autoCycle = false\n"
               "        PandaSession.liveStyle = 1\n"
               "        PandaSession.enableMediaControlStart = true\n")
    if OLD_INJ not in INJ:
        sys.exit("  ✗ 注入入口找不到 autoCycle = true")
    open('Inject/PandaInject.swift', 'w', encoding='utf-8').write(INJ.replace(OLD_INJ, NEW_INJ, 1))
    print("  ✓ 注入入口：不轮换 · 风格 1 · 补发 0x20590")

# r45：1.5 在协商阶段会主动发 ECP 0x00020590 + {"control":1}（0x1000055f4 构造、
# 0x1000061c8 发送，紧跟 media_negotiation 埋点）。我们从来没发过这条，
# 而真机日志里 10922 恰恰是第一帧发出瞬间被车机 reset 的那个口 → 起流前补上。
MC_ANCHOR = "    // MARK: - 监听\n"
MC_METHOD = r'''    // ── r45：1.5 的 ECP 0x00020590 + {"control":1} ──
    // 反汇编依据：0x1000055f4 构造、0x1000061c8 发送（16 字节 ECP 头，cmd/len/xor 全小端）。
    static var enableMediaControlStart = true
    private var mediaControlStartSentOn: ObjectIdentifier?

    func sendMediaControlStartPacket() {
        queue.async { [weak self] in
            guard let self, Self.enableMediaControlStart else { return }
            guard let connection = self.signalConnection else {
                self.log("⚠ 想发 0x20590 但 10922 没连着")
                return
            }
            let id = ObjectIdentifier(connection)
            guard self.mediaControlStartSentOn != id else { return }
            let payload = Data("{\"control\":1}".utf8)
            let frame = PandaProtocol.encode(UInt32(0x00020590), payload)
            self.mediaControlStartSentOn = id
            self.log("→ 10922 投屏控制开始 0x20590 · \(payload.count) 字节")
            self.log("   " + frame.map { String(format: "%02X", $0) }.joined(separator: " "))
            self.send(frame, on: connection)
        }
    }

'''
OLD_START = 'log("★ 车机说数据开始（0x0070）· 已回 0x0071 · 立即推流")'
NEW_START = ('log("★ 车机说数据开始（0x0070）· 已回 0x0071 · 先补 0x20590 再推流")\n'
             '            sendMediaControlStartPacket()')

text = open('App/PandaSession.swift', encoding='utf-8').read()
if 'sendMediaControlStartPacket' in text:
    print("  ✓ 投屏控制开始 0x20590（已是新版）")
else:
    if MC_ANCHOR not in text:
        sys.exit("  ✗ 找不到 MARK: - 监听 锚点")
    if OLD_START not in text:
        sys.exit("  ✗ 找不到 0x0070 日志锚点")
    text = text.replace(MC_ANCHOR, MC_METHOD + MC_ANCHOR, 1)
    text = text.replace(OLD_START, NEW_START, 1)
    open('App/PandaSession.swift', 'w', encoding='utf-8').write(text)
    print("  ✓ 注入 0x20590 发送逻辑")
FIX

# 1) 唯一的 ObjC 文件：dylib 的构造函数，负责回调 Swift 入口
xcrun --sdk iphoneos clang -c Inject/ctor.m \
  -target arm64-apple-ios16.0 -isysroot "$SDK" -fobjc-arc -o work/ctor.o

# 2) 亿连 + 取帧这一套编成动态库
#    只带真正需要的文件，别把宿主那套 UI 类也拉进来（会和 1.0.5 里的同名类打架）
xcrun --sdk iphoneos swiftc -emit-library -O \
  -target arm64-apple-ios16.0 -sdk "$SDK" -module-name TDSPandaInject \
  -Xlinker -install_name -Xlinker @executable_path/Frameworks/libTDSPanda.dylib \
  App/PandaProtocol.swift \
  App/PandaScan.swift \
  App/PandaVideo.swift \
  App/NinebotH264Encoder.swift \
  App/NinebotProtocol.swift \
  App/PandaScreen.swift \
  App/PandaSession.swift \
  App/CarPlayFrameTap.swift \
  Sources/TDSCarKitCore/Localization.swift \
  Inject/PandaInject.swift \
  work/ctor.o \
  -o work/libTDSPanda.dylib
ls -l work/libTDSPanda.dylib
codesign -f -s - work/libTDSPanda.dylib

# 3) 解包基底，把 dylib 挂上去
unzip -q -o "$BASE" -d work/x
APP="$(find work/x/Payload -maxdepth 1 -name '*.app' | head -1)"
BIN="$APP/$(basename "$APP" .app)"
echo "主二进制：$BIN"
python3 Tools/inject_dylib.py "$BIN" @executable_path/Frameworks/libTDSPanda.dylib

mkdir -p "$APP/Frameworks"
cp work/libTDSPanda.dylib "$APP/Frameworks/"
codesign -f -s - "$APP/Frameworks/libTDSPanda.dylib"

# 4) 重新签名整个 App（注入后原签名必然失效；巨魔安装时会再签一次并补权限）
codesign -f -s - --deep "$APP" || codesign -f -s - "$APP"

# 5) 打包
# 坑：Payload 目录必须先建好再 cp。不建的话 `cp -R app Payload/` 会把 app 的内容
# 直接铺成 Payload/ 自己（macOS 的 cp 会在目标不存在时把源当成目标本身），
# 打出来的 ipa 里就没有 Payload/xxx.app 这一层，装上去必然失败。
rm -rf Payload && mkdir -p Payload
cp -R "$APP" Payload/
APPNAME="$(basename "$APP")"          # TDSCarKit.app
EXENAME="$(basename "$APP" .app)"     # TDSCarKit
if [ ! -f "Payload/$APPNAME/$EXENAME" ]; then
  echo "::error::打包结构不对：Payload/$APPNAME/$EXENAME 不存在"
  find Payload -maxdepth 2 | head -20
  exit 1
fi
zip -qry "Out/XiaoXiongMao.ipa" Payload
echo "$VERSION" > Out/VERSION.txt
ls -lh Out
# 打完自己回读一遍，确认 dylib 和可执行文件都在该在的位置
unzip -l Out/XiaoXiongMao.ipa | grep -E "Payload/$APPNAME/$EXENAME$" || {
  echo "::error::回读 ipa 失败：结构不符"
  exit 1
}
unzip -l Out/XiaoXiongMao.ipa | grep -q "Frameworks/libTDSPanda.dylib" || {
  echo "::error::回读 ipa 失败：dylib 不在包里"
  exit 1
}
