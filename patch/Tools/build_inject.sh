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
# 坑一：Payload 目录必须先建好再 cp。不建的话 `cp -R app Payload/` 会把 app 的内容
# 直接铺成 Payload/ 自己，打出来的 ipa 里没有 Payload/xxx.app 这一层，装不上去。
# 坑二：校验路径里的目录名带 .app、可执行文件名不带，两个名字不能混用。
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
