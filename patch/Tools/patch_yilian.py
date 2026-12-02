#!/usr/bin/env python3
"""把亿连输出接入 NativeReceiver：幂等，重复执行无副作用。"""
import sys

p = 'App/NativeReceiver.swift'
s = open(p).read()
if 'YilianOutput' in s:
    print('已打过补丁')
    sys.exit(0)

pairs = [
    ('    private let tailing = TailingOutput()\n',
     '    private let tailing = TailingOutput()\n    private let yilian = YilianOutput()\n'),
    ('            if configuration.carLifeEnabled {\n',
     '            self.yilian.start()\n            if configuration.carLifeEnabled {\n'),
    ('                    if configuration.tailingAddress != nil { self.tailing.append(data, codec: codec) }\n',
     '                    if configuration.tailingAddress != nil { self.tailing.append(data, codec: codec) }\n                    self.yilian.append(data, codec: codec)\n'),
    ('        tailing.stop()\n',
     '        tailing.stop()\n        yilian.stop()\n'),
]
for old, new in pairs:
    if s.count(old) != 1:
        raise SystemExit('锚点不唯一或缺失: %r -> %d' % (old[:48], s.count(old)))
    s = s.replace(old, new, 1)
open(p, 'w').write(s)
print('已接入 yilian：', s.count('yilian'), '处')
