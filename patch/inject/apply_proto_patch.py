#!/usr/bin/env python3
"""亿连注入层：只保留亿连（10710/10711）+ 媒体旁路 + 日志面板。
其它现成代码（socket 窥探、手搓 PXC、UDP 取证、10922 握手改写）全部不参与。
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

# 1b) interpose 宏（media 用）
must('#import <sys/stat.h>', '#import <sys/stat.h>\n' + part('hook.c.txt'), 'hook-macro')

# 1c) 日志 + 进程内环形缓冲（界面日志面板用）
must('#import <sys/select.h>', '#import <sys/select.h>\n' + part('log.c.txt'), 'file-log')

# 2) 手搓线程不启动：10710/10711 全部交给亿连接管
must("""    pthread_create(&t, NULL, YLVideoThread, NULL);
    pthread_create(&t, NULL, YLNegoThread, NULL);
    pthread_create(&t, NULL, YLEcpThread, NULL);""",
     """    (void)t;  /* 亿连接管 10710/10711，壳内手搓线程不启动 */""",
     'start-observe')

# 3) 状态条 + 日志面板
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

# 4) 掐掉原版的样本/画面计数刷屏（线程已关，全是 0）
must('''    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);
            NSLog(@"[熊猫] 样本 %llu 推 %llu 空 %llu 跳过 %llu 触摸 %llu→%llu 选熊猫 %d",
                  gHooked, gSentFrames, gEmptyReplies, gSkipped, gTouchPackets, gTouchInjected, gPandaChosen ? 1 : 0);
            if (gWidth > 0) NSLog(@"[熊猫] 画面 %.0f x %.0f", gWidth, gHeight);
        }
    });''',
     '''    /* 亿连模式：样本计数全是 0，不再周期性刷屏 */''',
     'mute-samples')

open(P, 'w', encoding='utf-8').write(s)
print('已打补丁 %d 处: %s' % (len(done), ', '.join(done)))
