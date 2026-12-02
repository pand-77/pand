#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""r51：按 2026-12-02 真机抓包结论调整推流与编码参数。

抓包定论（pand-77/pand 主线，勿再推翻）：
  10710 是逐帧一问一答（1591 轮 72→帧 严格交替），封装 4 字节小端长度 + annex-B，
  首帧与每个 IDR 自带 SPS+PPS(+SEI)，之后纯 P 帧；分辨率 1024×496，Main@3.1，
  GOP 固定 1807ms，帧率 ~33.5fps，无帧可给时回 4 字节 00000000。

每处替换都断言命中且仅命中一次，对不上就让构建失败，绝不带病出包。
"""
import pathlib
import re
import sys

S = pathlib.Path("App/PandaSession.swift")
E = pathlib.Path("App/NinebotH264Encoder.swift")
INJ = pathlib.Path("Inject/PandaInject.swift")
FAIL = []


def rep(path, old, new, note, optional=False, marker=None):
    p = pathlib.Path(path)
    if not p.exists():
        if optional:
            print(f"  · 跳过 {note}（{path} 不存在）")
            return
        FAIL.append(f"{note}: {path} 不存在")
        return
    s = p.read_text(encoding="utf-8")
    # 追加型改写会重复插入：先看「改写后才会出现的标记」在不在，在就说明做过
    if marker and marker in s:
        print(f"  · 跳过 {note}（已做过）")
        return
    if old not in s:
        if new and new in s:
            print(f"  · 跳过 {note}（已是新值）")
            return
        if optional:
            print(f"  · 跳过 {note}（原文不在，可能已被上游删掉）")
            return
        FAIL.append(f"{note}: 原文未命中")
        return
    n = s.count(old)
    if n != 1:
        FAIL.append(f"{note}: 命中 {n} 次（应为 1）")
        return
    p.write_text(s.replace(old, new, 1), encoding="utf-8")
    print(f"  ✓ {note}")


def drop_block(path, pattern, note):
    """按正则整块删掉。检测的是「块在不在」，不能拿 new 去判，
    否则 new 恰好是原文里已有的行时会被误判成「已经是新值」而跳过。"""
    p = pathlib.Path(path)
    if not p.exists():
        print(f"  · 跳过 {note}（{path} 不存在）")
        return
    s = p.read_text(encoding="utf-8")
    hits = re.findall(pattern, s, flags=re.S)
    if not hits:
        print(f"  · 跳过 {note}（块不在）")
        return
    if len(hits) > 1:
        FAIL.append(f"{note}: 命中 {len(hits)} 块（应为 1）")
        return
    p.write_text(re.sub(pattern, "", s, count=1, flags=re.S), encoding="utf-8")
    print(f"  ✓ {note}")


# ── 0. 清掉 r46 留下的两个错误改动 ─────────────────────────────
# 注入版 build_inject.sh 会主动插回这两样，必须先拆掉再谈别的。
drop_block(S,
           r"        if !mediaPrefixSent \{\n.*?\n        \}\n",
           "删除首包 8 字节流头块")

rep(S, "    private var mediaPrefixSent = false\n",
       "",
       "删除 mediaPrefixSent 声明", optional=True)

rep(INJ, "PandaSession.continuousPush = true",
        "PandaSession.continuousPush = false",
        "注入入口 continuousPush 改回问答", optional=True)

# ── 1. 改回一问一答 ─────────────────────────────────────────────
rep(S, "static var continuousPush = true",
       "static var continuousPush = false",
       "continuousPush 改 false")

# ── 2. 帧率 33 ─────────────────────────────────────────────────
rep(S, "private var fpsCap = 30",
       "private var fpsCap = 33",
       "fpsCap 30→33")

rep(S, "fpsCap = Self.negotiatedFPS(raw: lastVideoConfig) ?? 30",
       "fpsCap = Self.negotiatedFPS(raw: lastVideoConfig) ?? 33",
       "fpsCap 兜底 30→33")

# ── 3. 默认采集配置 1024×496 ────────────────────────────────────
rep(S, "captureConfig(width: 1024, height: 500, fps: 30",
       "captureConfig(width: 1024, height: 496, fps: 33",
       "默认采集配置 500/30→496/33")

rep(S, "var w = 1024, h = 500, b = 4_000_000",
       "var w = 1024, h = 496, b = 4_000_000",
       "预热默认高度 500→496")

# ── 4. 去掉 600 帧自停 ──────────────────────────────────────────
rep(S, "videoFramesSent >= 600",
       "videoFramesSent >= 60_000",
       "600 帧自停→60000")

rep(S, "已达 600 帧上限", "已达 60000 帧上限", "帧上限日志文本", optional=True)

# ── 5. 关键帧兜底放宽到 2.5 秒（原厂 GOP 1.8 秒）─────────────────
rep(S, "Date().timeIntervalSince(lastKeyframeSentAt) > 1.0",
       "Date().timeIntervalSince(lastKeyframeSentAt) > 2.5",
       "关键帧兜底 1.0→2.5")

# ── 6. 一问一答路径记录发帧时间 ─────────────────────────────────
rep(S,
    """        } else {
            send(packet, on: target)
        }""",
    """        } else {
            send(packet, on: target)
            lastFrameSentAt = Date()
        }""",
    "send 后记录 lastFrameSentAt")

# ── 7. 新增零包占位计数器 ──────────────────────────────────────
rep(S, "private var pullCredits = 0",
       "private var pullCredits = 0\n"
       "    /// 无帧可给时回给车机的 4 字节零包占位数（原厂靠它保活连接）\n"
       "    private var zeroAckSent = 0",
       "新增 zeroAckSent", marker="zeroAckSent")

# ── 8. 要帧后 150ms 没帧就回零包 ───────────────────────────────
rep(S,
    "pullCredits = min(pullCredits + 1, 1)",
    """pullCredits = min(pullCredits + 1, 1)
            // 原厂实录：车机要帧后若没有帧可给，回 4 字节 00000000 占位（首帧前必发，
            // 画面静止时也会发）。静默不回会被判超时 reset。
            let askedAt = Date()
            let askedConnID = id
            queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, let conn = self.connections[askedConnID],
                      self.videoConnectionID == askedConnID else { return }
                if self.lastFrameSentAt < askedAt {
                    self.send(Data([0, 0, 0, 0]), on: conn)
                    self.zeroAckSent += 1
                }
            }""",
    "要帧后零包占位", marker="askedAt = Date()")

# ── 9. 编码器 Main@3.1 ─────────────────────────────────────────
rep(E, "profileLevel: CFString = kVTProfileLevel_H264_Baseline_AutoLevel",
       "profileLevel: CFString = kVTProfileLevel_H264_Main_3_1",
       "profile Baseline→Main_3_1")

# ── 10. GOP 60 帧 / 1.8 秒 ─────────────────────────────────────
# set(_:value:) 的形参是 CFTypeRef（= AnyObject），`1.8 as CFNumber` 这种
# Double 强制桥接在 Swift 里编不过，统一走 NSNumber 装箱。
rep(E, "try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)",
       "try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 60))",
       "GOP 帧数→60")

rep(E, "try set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)",
       "try set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.8))",
       "GOP 时长→1.8s")

if FAIL:
    print("\n参数重调失败：")
    for f in FAIL:
        print("  ✗", f)
    sys.exit(1)

# 出包前把关键值回读一遍，构建日志里能直接看到
for p in (S, E):
    print(f"--- {p} ({p.stat().st_size} 字节)")
txt = S.read_text(encoding="utf-8")
for probe in ("continuousPush = false", "fpsCap = 33", "height: 496", "60_000",
              "lastKeyframeSentAt) > 2.5", "zeroAckSent", "lastFrameSentAt = Date()"):
    print(f"  {'✓' if probe in txt else '✗'} {probe}")

# 必须「不存在」的东西：还在就说明没清干净，直接判失败
for probe, why in (("mediaPrefixSent = true", "首包 8 字节流头没清掉"),
                   ("PandaSession.continuousPush = true", "仍有地方强开连续推流")):
    bad = probe in txt
    print(f"  {'✗' if bad else '✓'} 无「{probe}」")
    if bad:
        FAIL.append(why)

etxt = E.read_text(encoding="utf-8")
for probe in ("kVTProfileLevel_H264_Main_3_1", "NSNumber(value: 60)",
              "NSNumber(value: 1.8)"):
    ok = probe in etxt
    print(f"  {'✓' if ok else '✗'} {probe}")
    if not ok:
        FAIL.append(f"编码器缺 {probe}")
bad = "Baseline_AutoLevel" in etxt
print(f"  {'✗' if bad else '✓'} 无 Baseline 残留")
if bad:
    FAIL.append("profile 仍是 Baseline")

if INJ.exists():
    itxt = INJ.read_text(encoding="utf-8")
    bad = "PandaSession.continuousPush = true" in itxt
    print(f"  {'✗' if bad else '✓'} 注入入口无 continuousPush=true")
    if bad:
        FAIL.append("注入入口仍强开连续推流")
if FAIL:
    print("\n最终校验失败：")
    for f in FAIL:
        print("  ✗", f)
    sys.exit(1)
print("参数重调完成")
