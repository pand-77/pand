#!/usr/bin/env python3
"""熊猫定制：删掉全部无关投屏入口，只留春风（PXC 10920/10921/10922）。

删的是入口本身：输出方式列表、首页连接卡、输出设置页分支。
其余品牌（浏览器/CarLife/AirPlay/九号/台铃/极核）在界面上不再出现，
对应实现也不会被实例化——不会起线程、不会开端口。
"""
import sys

P = 'App/ReceiverViewController.swift'
s = open(P, encoding='utf-8').read()


def rep(old, new, tag):
    global s
    c = s.count(old)
    if c != 1:
        sys.exit('[%s] 锚点命中 %d 次（应为 1）' % (tag, c))
    s = s.replace(old, new, 1)
    print('  ✓ %s' % tag)


# 1) 输出方式只剩春风两项，默认 6.2 寸
rep('static let menuOrder: [Self] = [.browser, .carLife, .airPlay, .ninebot43, .ninebot, .ninebotSeven, .tailing, .zeeho, .zeehoSEPlus, .zeehoAE2, .cfmoto5, .cfmoto62]',
    'static let menuOrder: [Self] = [.cfmoto62, .cfmoto5]',
    '输出方式列表')

# 2) 输出设置页：不再按模式分支，固定春风（说明文案用原版全文）
start = s.index('    fileprivate func headUnitPage() -> SettingsPageController {')
end = s.index('    private func airPlayOutputSections() -> [SettingsSection] {')
s = s[:start] + '''    fileprivate func headUnitPage() -> SettingsPageController {
        page(CWL("输出设置")) { [unowned self] in
            [SettingsSection(headUnitOutput.selectedTitle, footer: "iPhone 加入仪表 Wi-Fi，在「当前输出」选择对应春风尺寸，开启仪表投屏，再启动 CarPlay。仪表地址在「输出设置」填写；留空会尝试同网段 .1，它不一定是真实网关，连接失败时填写实际仪表 IP。春风使用独立 PXC 会话（TCP 10920/10921/10922，10930 探测），画面尺寸按仪表协商并对齐。声音和操作留在 iPhone 或其蓝牙设备。维护者暂无春风仪表，本版连接、出画和后台行为仍需对应设备实测。", [
                .field(CWL("仪表 IP 地址"), cfmotoAddressField, placeholder: "留空尝试 .1"),
                .note(cfmotoStatus)
            ])]
        }
    }

''' + s[end:]
print('  ✓ 输出设置页')

# 3) 首页只挂春风一张连接卡
start = s.index('        let browserIcon = UIImageView(image: UIImage(systemName: "globe"))')
tail = '        stack.addArrangedSubview(airPlayCard)\n'
end = s.index(tail) + len(tail)
s = s[:start] + '''        configureConnectionCard(cfmotoCard, title: "春风仪表连接", symbol: "scooter", color: .systemBlue,
            instructions: "iPhone 加入仪表 Wi-Fi，在「当前输出」选择对应春风尺寸，开启仪表投屏，再启动 CarPlay。仪表地址在「输出设置」填写。", status: cfmotoCardStatus)
        let cfmotoSettings = UIButton(type: .system)
        cfmotoSettings.configuration = .tinted()
        cfmotoSettings.configuration?.title = CWL("连接设置")
        cfmotoSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        cfmotoCard.addArrangedSubview(cfmotoSettings)
        stack.addArrangedSubview(cfmotoCard)
''' + s[end:]
print('  ✓ 首页连接卡')

# 4) 恢复上次输出模式：旧值可能是已删除的模式，不能走 menuIndex 强制解包
rep('        headUnitOutput.selectedSegmentIndex = (savedOutput.flatMap(HeadUnitOutput.init(rawValue:)) ?? migratedOutput).menuIndex',
    '''        let restoredOutput = savedOutput.flatMap(HeadUnitOutput.init(rawValue:)) ?? migratedOutput
        headUnitOutput.selectedSegmentIndex = restoredOutput == .cfmoto5 ? 1 : 0''',
    '输出模式恢复')

# 5) 截图命令行里的 tailing 快捷入口一并去掉
rep('''                "tailing": { [unowned self] in self.headUnitOutput.selectedSegmentIndex = HeadUnitOutput.tailing.menuIndex; self.refreshVideoOutputSummary(); return self.headUnitPage() },
''', '', '命令行 tailing 入口')

open(P, 'w', encoding='utf-8').write(s)

# 自检：括号平衡
for a, b in (('(', ')'), ('{', '}'), ('[', ']')):
    if s.count(a) != s.count(b):
        sys.exit('括号不平衡 %s%s: %d / %d' % (a, b, s.count(a), s.count(b)))
print('自检通过：括号平衡，共 %d 行' % s.count('\n'))
