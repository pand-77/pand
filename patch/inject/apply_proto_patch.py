#!/usr/bin/env python3
"""把驾驶伴侣 13.4.0 的真机协议补进 1.0.5 壳的注入层。
大块 C 代码放在 patch/inject/parts/ 下，本文件只做锚点替换。
每一步替换都断言命中且唯一，命中异常直接退出，不产出包。
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
P = 'patch/inject/libYilian.m'
s = open(P, encoding='utf-8').read()
done = []


def part(name):
    with open(os.path.join(HERE, 'parts', name), encoding='utf-8') as f:
        return f.read()


def must(old, new, tag):
    global s
    c = s.count(old)
    if c != 1:
        sys.exit('锚点异常[%s] 命中 %d 次（应为 1）: %r' % (tag, c, old[:70]))
    s = s.replace(old, new, 1)
    done.append(tag)


# 1) 头文件
must('#import <math.h>',
     '#import <math.h>\n#import <ifaddrs.h>\n#import <net/if.h>\n#import <fcntl.h>\n#import <sys/select.h>\n#import <sys/stat.h>',
     'includes')

# 1b) 日志 + 进程内环形缓冲（界面日志面板用）
must('#import <sys/select.h>', '#import <sys/select.h>\n' + part('log.c.txt'), 'file-log')

# 1c) 端口窥探：壳内 PxcConnection 的裸 socket 流量记录（只读观察）
must('#define NSLog(fmt, ...) YLNSLog(fmt, ##__VA_ARGS__)',
     '#define NSLog(fmt, ...) YLNSLog(fmt, ##__VA_ARGS__)\n' + part('peek.c.txt'),
     'socket-peek')

# 2) 10922 握手：0x0000 / 0x0010 两个真机应答分支
must(r'''            } else {
                uint16_t rt = (uint16_t)(type + 1);''',
     r'''            } else if (type == 0x0000) {
                const uint8_t t01[16] = {0x01, 0x00, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00,
                                         0x11, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};
                YLWriteAll(c, t01, 16);
                NSLog(@"[熊猫] 10922 hello → 0x01");
            } else if (type == 0x0010) {
                const uint8_t t20[16] = {0x20, 0x00, 0x00, 0x70, 0x10, 0x00, 0x00, 0x00,
                                         0x30, 0x00, 0x00, 0x70, 0x00, 0x00, 0x00, 0x00};
                YLWriteAll(c, t20, 16);
                NSLog(@"[熊猫] 10922 HU %uB → 0x20", rest);
            } else {
                uint16_t rt = (uint16_t)(type + 1);''',
     'handshake')

# 2b) 10922 接收字节计数
must('            uint32_t rest = total - 16;',
     '            uint32_t rest = total - 16;\n'
     '            gEcpRx += (uint64_t)(16 + rest);',
     'ecp-rx')

# 3) 注册线程 + UDP 取证（设备信息正文来自 dev_info.json）
DEV = open('patch/inject/dev_info.json', encoding='utf-8').read().rstrip()
if len(DEV) != 1274:
    sys.exit('dev_info.json 长度 %d，应为 1274' % len(DEV))
_H = DEV.encode().hex()
DEV_C = 'static const char kDevInfo[] =\n'
for _i in range(0, len(_H), 64):
    _c = _H[_i:_i + 64]
    DEV_C += '    "' + ''.join('\\x' + _c[_j:_j + 2] for _j in range(0, len(_c), 2)) + '"\n'
DEV_C += ';\n'

must('static void *YLEcpThread(void *arg) {',
     part('reg.c.txt').replace('@@DEVINFO@@', DEV_C),
     'register-thread')

# 4) 观察模式：手搓三线程全部不启动，10920/10921/10922/10930 让给壳内 PxcConnection
must('''    pthread_create(&t, NULL, YLVideoThread, NULL);
    pthread_create(&t, NULL, YLNegoThread, NULL);
    pthread_create(&t, NULL, YLEcpThread, NULL);''',
     '''    (void)t;  /* 观察模式：不启动手搓线程，端口全部留给壳内 PxcConnection */
    NSLog(@"[观察] 手搓线程已关闭：视频/协商/注册均未启动");
    NSLog(@"[观察] 操作：输出方式选「春风 6.2 寸」，仪表 IP 留空，车机先点开投屏入口，再启动");''',
     'start-observe')

# 5) 状态条 + 日志面板
must('static void YLStartServers(void) {', part('status.c.txt'), 'status-bar')

must('''    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);''',
     '''    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(1);
            YLStatusRefresh();
        }
    });
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);''',
     'status-tick')

# 6) 观察模式：掐掉原版的样本/画面计数刷屏（线程已关，全是 0，只会把 PXC 流量挤出缓冲）
must('''    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);
            NSLog(@"[熊猫] 样本 %llu 推 %llu 空 %llu 跳过 %llu 触摸 %llu→%llu 选熊猫 %d",
                  gHooked, gSentFrames, gEmptyReplies, gSkipped, gTouchPackets, gTouchInjected, gPandaChosen ? 1 : 0);
            if (gWidth > 0) NSLog(@"[熊猫] 画面 %.0f x %.0f", gWidth, gHeight);
        }
    });''',
     '''    /* 观察模式：样本计数全是 0，不再周期性刷屏 */''',
     'mute-samples')

open(P, 'w', encoding='utf-8').write(s)
print('已打补丁 %d 处: %s' % (len(done), ', '.join(done)))
