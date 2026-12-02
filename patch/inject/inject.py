#!/usr/bin/env python3
"""给 Mach-O 可执行文件加 LC_LOAD_DYLIB：@executable_path/Frameworks/<name>"""
import sys
import lief

binary_path, dylib_name = sys.argv[1], sys.argv[2]
install = '@executable_path/Frameworks/' + dylib_name

b = lief.parse(binary_path)
if b is None:
    raise SystemExit('解析失败: ' + binary_path)

existing = {c.name for c in b.libraries}
if install in existing:
    print('已存在，跳过:', install)
    sys.exit(0)

b.add_library(install)
for c in b.commands:
    if isinstance(c, lief.MachO.DylibCommand) and c.name == install:
        c.timestamp = 2

b.write(binary_path)
print('已注入:', install)
after = [c.name for c in lief.parse(binary_path).libraries]
print('当前依赖:', len(after))
print('包含:', install in after)
