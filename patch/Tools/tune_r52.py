import pathlib, sys
S = pathlib.Path("App/PandaSession.swift")
I = pathlib.Path("Inject/PandaInject.swift")
FAIL = []


def rep(p, old, new, note, marker=None, optional=False):
    p = pathlib.Path(p)
    s = p.read_text(encoding="utf-8")
    if marker and marker in s:
        return
    if old not in s:
        if (new and new in s) or optional:
            return
        FAIL.append(note + " 未命中")
        return
    if s.count(old) != 1:
        FAIL.append(note + " 多次命中")
        return
    p.write_text(s.replace(old, new, 1), encoding="utf-8")
    print("  OK " + note)


# 1 状态字段
rep(S, "    static var enableMediaControlStart = true",
    '    static var enableMediaControlStart = true\n    static var gateStatus = ""',
    "gateStatus", marker="static var gateStatus")

# 2 闸一：10710 没开口

rep(S, """                log("… 数据口 10710 还没开口 · 暂不往协商口 10711 发帧（发过去车机会直接挂断）")
            }
            return""",
    """                log("… 数据口 10710 还没开口 · 暂不往协商口 10711 发帧（发过去车机会直接挂断）")
            }
            Self.gateStatus = "卡1:等10710开口"
            return""", "闸1")

# 3 闸二：等关键帧
rep(S, "        if !videoKeyframeSent, !isKeyframe { return }",
    '        if !videoKeyframeSent, !isKeyframe { Self.gateStatus = "卡2:等关键帧"; return }',
    "闸2")

# 4 闸三：等 0072
rep(S, """            } else if !isFirstKeyframe {
                return
            }""",
    """            } else if !isFirstKeyframe {
                Self.gateStatus = "卡3:等0072"
                return
            }""", "闸3")

# 5 真发出去了
rep(S, """        videoFramesSent += 1
        videoBytesSent += packet.count""",
    """        videoFramesSent += 1
        videoBytesSent += packet.count
        Self.gateStatus = "通:" + String(videoFramesSent) + "帧" """,
    "发送计数", marker='Self.gateStatus = "通:"')

# 6 状态条第二行
rep(I, """        var detail = TDSInjectLog.latest
        if detail.count > 26 { detail = String(detail.suffix(26)) }""",
    """        let g = PandaSession.gateStatus
        var detail = g.isEmpty ? TDSInjectLog.latest : g
        if detail.count > 28 { detail = String(detail.suffix(28)) }""",
    "状态条")

if FAIL:
    print("\n失败：" + " / ".join(FAIL))
    sys.exit(1)
txt = S.read_text(encoding="utf-8")
itxt = I.read_text(encoding="utf-8")
for probe in ("static var gateStatus", "卡1:等10710开口", "卡2:等关键帧", "卡3:等0072", 'Self.gateStatus = "通:"'):
    if probe not in txt:
        FAIL.append("缺 " + probe)
if "PandaSession.gateStatus" not in itxt:
    FAIL.append("状态条未接")
if FAIL:
    print("最终校验失败：" + " / ".join(FAIL))
    sys.exit(1)
print("r52 调参完成")
