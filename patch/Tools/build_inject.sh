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

# 预热源的复用 key 里带了码率：预热时拿不到协商值用 4_000_000，起流时用协商的
# 4_194_304，两者不等 → 起流时把已经跑起来的预热源拆掉重建，
# 车机在 0x0070 之后等这 8 秒等不到帧就把 10922/10711/10710 全 reset。
patch('App/PandaSession.swift',
      r'let key = "\(width)x\(height)x\(bitrate)"',
      r'let key = "\(width)x\(height)"',
      '预热源 key 去掉码率')

# 车机在 10710 上自己就用 RV 8 字节头说话（首包 72 00 00 00 00 00 00 00），
# 我们却按「4 字节长度 + annex-B」推，它把前 2 字节当命令解析，收到 1~2 帧就 reset。
# 所以默认改成风格 8：8 字节头 [0x0073][长度 LE16][0,0,0,0] + annex-B，
# 正好是它对 0x0072 的 RLY 应答。
patch('App/PandaSession.swift', 'static var liveStyle: Int = 1', 'static var liveStyle: Int = 8', '默认封装改 0x0073 RV 头')

patch('Inject/PandaInject.swift', '注入版 v9.5 已加载', '注入版 v9.8 已加载', '注入版版本号')
patch('Inject/PandaInject.swift', '亿连 v9.5 ·', '亿连 v9.8 ·', '状态条版本号')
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
