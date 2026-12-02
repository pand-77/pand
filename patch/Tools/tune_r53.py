import pathlib, sys
S = pathlib.Path("App/PandaSession.swift")
FAIL = []


def rep(old, new, note, marker=None, optional=False):
    s = S.read_text(encoding="utf-8")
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
    S.write_text(s.replace(old, new, 1), encoding="utf-8")
    print("  OK " + note)


# 1 缓存待发帧
rep("    private var pullCredits = 0",
    "    private var pullCredits = 0\n"
    "    /// 一问一答下没额度时先攥着这一帧。原厂实测：车机要帧到首帧发出只隔 13ms，\n"
    "    /// 说明帧是提前编好放在手里的，不是等请求来了才去编。\n"
    "    private var pendingRaw: (Data, Bool)?",
    "pendingRaw", marker="pendingRaw")

# 2 没额度时缓存而不是丢
rep("""            } else if !isFirstKeyframe {
                Self.gateStatus = "卡3:等0072"
                return
            }""",
    """            } else if !isFirstKeyframe {
                pendingRaw = (annexB, isKeyframe)
                Self.gateStatus = "卡3:等0072"
                return
            }""", "闸三缓存")

# 3 请求一到立刻取货
rep("""            pullCredits = min(pullCredits + 1, 1)""",
    """            pullCredits = min(pullCredits + 1, 1)
            // 手上有编好的帧就当场发，不等下一帧
            if let raw = pendingRaw {
                pendingRaw = nil
                sendVideoFrame(annexB: raw.0, isKeyframe: raw.1, style: 0,
                               token: lastVideoToken, on: connection, id: id)
            }""", "请求即取帧", marker="pendingRaw = nil")

# 4 零包 150ms → 30ms（实测 35ms）
rep("queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in",
    "queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in",
    "零包 150→30ms")

if FAIL:
    print("失败：" + " / ".join(FAIL))
    sys.exit(1)
txt = S.read_text(encoding="utf-8")
for probe in ("pendingRaw", "pendingRaw = nil", "0.03) { [weak self] in"):
    if probe not in txt:
        FAIL.append("缺 " + probe)
if FAIL:
    print("最终校验失败：" + " / ".join(FAIL))
    sys.exit(1)
print("r53 调参完成")
