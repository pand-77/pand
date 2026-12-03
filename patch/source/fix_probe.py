#!/usr/bin/env python3
"""修 PxcConnection 的两处「一失败就拆全链路」。

1) start() 里裸的 try probe()：10930 探测四次全失败会抛错，外层 catch 直接 close() 拆掉所有 socket。
2) 探测之后 20 秒协商等待：超时就 throw，同样把已经连上的 10922/10921/10920 一起拆掉。

日志证据（172532）：10930 探测 150 次全失败 + 仪表回连 TCP10922 共 19 次全部「链路中断」，观众 0。
仪表是主动回连的，探测不通不代表仪表不来，所以这两处都不能把链路拆掉。
"""
import sys

P = 'App/PxcConnection.swift'
s = open(P, encoding='utf-8').read()


def rep(old, new, tag):
    global s
    c = s.count(old)
    if c != 1:
        sys.exit('[%s] 锚点命中 %d 次（应为 1）' % (tag, c))
    s = s.replace(old, new, 1)
    print('  ✓ %s' % tag)


rep('        try probe()\n',
    '''        do {
            try probe()
        } catch {
            log("\\(dashboard) 10930 探测未回执（\\(error.localizedDescription)），继续等仪表主动回连")
        }
''',
    '探测失败不抛错')

rep('''        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) {
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\\(dashboard) 媒体协商完成，\\(negotiated.width)×\\(negotiated.height)@\\(negotiated.fps)，等待仪表逐帧请求")
''',
    '''        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) { break }
        }
        try checkLocked()
        if huid != nil, configured, mediaStarted, video != nil {
            log("\\(dashboard) 媒体协商完成，\\(negotiated.width)×\\(negotiated.height)@\\(negotiated.fps)，等待仪表逐帧请求")
        } else {
            log("\\(dashboard) 20 秒内未完成媒体协商，保持 10920/10921/10922 监听，等仪表主动回连")
        }
''',
    '协商超时不拆链路')

open(P, 'w', encoding='utf-8').write(s)
print('PxcConnection 修复完成')
