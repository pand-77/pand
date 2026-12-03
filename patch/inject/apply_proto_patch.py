#!/usr/bin/env python3
"""把驾驶伴侣 13.4.0 的真机协议补进 1.0.5 壳的注入层：
1) 10930 注册（包名 com.carbit.edrive.neutral），让车机知道手机 IP；长连接 + 主动 hello
2) 10922 握手修正：0x0000→0x0001、0x0010→0x0020（真机实测回包）
3) UDP 发现取证：监听常见端口，只收不发
4) 屏幕状态条，真机不翻文件也能看到卡在哪一层
每一步替换都断言命中且唯一，命中异常直接退出，不产出包。
"""
import sys

P = 'patch/inject/libYilian.m'
s = open(P, encoding='utf-8').read()
done = []


def must(old, new, tag):
    global s
    c = s.count(old)
    if c != 1:
        sys.exit('锚点异常[%s] 命中 %d 次（应为 1）: %r' % (tag, c, old[:70]))
    s = s.replace(old, new, 1)
    done.append(tag)


# 1) 头文件
must('#import <math.h>',
     '#import <math.h>\n#import <ifaddrs.h>\n#import <net/if.h>\n#import <fcntl.h>\n#import <sys/select.h>',
     'includes')

# 1b) 文件日志双写：NSLog 同时落到 /var/mobile/Documents/panda-r11.log
LOG = r'''#import <sys/time.h>
#import <net/route.h>
#import <sys/sysctl.h>

#pragma mark - 文件日志（NSLog 双写）

static pthread_mutex_t gYLLogLock = PTHREAD_MUTEX_INITIALIZER;
static FILE *gYLLogFp = NULL;
static int gYLLogTried = 0;

static uint64_t gRegHit = 0, gRegRx = 0;
static int gRegConn = 0;

static void YLLogOpenLocked(void) {
    if (gYLLogTried) return;
    gYLLogTried = 1;
    gYLLogFp = fopen("/var/mobile/Documents/panda-r11.log", "a");
    if (!gYLLogFp) {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *p = [dir stringByAppendingPathComponent:@"panda-r11.log"];
        gYLLogFp = fopen(p.UTF8String, "a");
    }
    if (gYLLogFp) {
        fprintf(gYLLogFp, "\n===== r12 启动 pid=%d =====\n", (int)getpid());
        fflush(gYLLogFp);
    }
}

static void YLFileLog(NSString *msg) {
    pthread_mutex_lock(&gYLLogLock);
    YLLogOpenLocked();
    if (gYLLogFp) {
        struct timeval tv;
        gettimeofday(&tv, NULL);
        struct tm tmv;
        localtime_r(&tv.tv_sec, &tmv);
        fprintf(gYLLogFp, "%02d:%02d:%02d.%03d %s\n",
                tmv.tm_hour, tmv.tm_min, tmv.tm_sec,
                (int)(tv.tv_usec / 1000), msg.UTF8String);
        fflush(gYLLogFp);
    }
    pthread_mutex_unlock(&gYLLogLock);
}

static void YLNSLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"%@", msg);
    YLFileLog(msg);
}

#define NSLog(fmt, ...) YLNSLog(fmt, ##__VA_ARGS__)
'''

must('#import <sys/select.h>', '#import <sys/select.h>\n' + LOG, 'file-log')

# 2) 10922 握手：插入 0x0000 / 0x0010 两个真机应答分支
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

# 3) 注册线程 + UDP 取证线程，插在 YLEcpThread 之前
REG = r'''#pragma mark - 10930 注册

static NSString *YLWiFiIP(void) {
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) != 0) return nil;
    NSString *best = nil;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        const char *nm = p->ifa_name ? p->ifa_name : "";
        if (strncmp(nm, "pdp_ip", 6) == 0 || strncmp(nm, "lo", 2) == 0) continue;
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
        inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
        NSString *ip = [NSString stringWithUTF8String:buf];
        if (strncmp(nm, "en", 2) == 0) { best = ip; break; }
        if (!best) best = ip;
    }
    freeifaddrs(ifa);
    return best;
}

static NSString *YLDefaultGateway(void) {
    int mib[6] = {CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY};
    size_t need = 0;
    if (sysctl(mib, 6, NULL, &need, NULL, 0) < 0 || need == 0) return nil;
    char *buf = (char *)malloc(need);
    if (!buf) return nil;
    if (sysctl(mib, 6, buf, &need, NULL, 0) < 0) { free(buf); return nil; }
    NSString *gw = nil;
    char *p = buf, *end = buf + need;
    while (p + sizeof(struct rt_msghdr) <= end) {
        struct rt_msghdr *rtm = (struct rt_msghdr *)p;
        if (rtm->rtm_msglen < sizeof(struct rt_msghdr)) break;
        struct sockaddr *sa = (struct sockaddr *)(rtm + 1);
        struct sockaddr *dst = NULL, *gate = NULL;
        for (int i = 0; i < RTAX_MAX; i++) {
            if (!(rtm->rtm_addrs & (1 << i))) continue;
            if (i == RTAX_DST) dst = sa;
            if (i == RTAX_GATEWAY) gate = sa;
            if (sa->sa_len == 0) break;
            sa = (struct sockaddr *)((char *)sa + ((sa->sa_len + 3) & ~3));
        }
        if (dst && gate && dst->sa_family == AF_INET && gate->sa_family == AF_INET) {
            struct sockaddr_in *d = (struct sockaddr_in *)dst;
            if (d->sin_addr.s_addr == 0) {
                char b[INET_ADDRSTRLEN] = {0};
                inet_ntop(AF_INET, &((struct sockaddr_in *)gate)->sin_addr, b, sizeof(b));
                gw = [NSString stringWithUTF8String:b];
            }
        }
        p += rtm->rtm_msglen;
    }
    free(buf);
    return gw;
}

static int YLConnectTo(const char *ip, uint16_t port, int ms) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int fl = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    inet_pton(AF_INET, ip, &a.sin_addr);
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (r < 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (r < 0) {
        fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
        struct timeval tv; tv.tv_sec = ms / 1000; tv.tv_usec = (ms % 1000) * 1000;
        if (select(fd + 1, NULL, &w, NULL, &tv) <= 0) { close(fd); return -1; }
        int err = 0; socklen_t l = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &l) < 0 || err) { close(fd); return -1; }
    }
    fcntl(fd, F_SETFL, fl);
    return fd;
}

static void *YLRegisterThread(void *arg) {
    static const char kJson[] =
        "{\n  \"packageName\" : \"com.carbit.edrive.neutral\",\n  \"phoneType\" : \"iOS\"\n}";
    const size_t jl = sizeof(kJson) - 1;
    uint8_t pkt[160];
    memset(pkt, 0, 16);
    pkt[0] = 0x10; pkt[3] = 0x70;
    uint32_t total = (uint32_t)(16 + jl);
    memcpy(pkt + 4, &total, 4);
    pkt[8] = (uint8_t)(jl & 0xFF); pkt[11] = 0x70;
    memcpy(pkt + 16, kJson, jl);
    for (;;) {
        @autoreleasepool {
            NSString *my = YLWiFiIP();
            NSArray<NSString *> *q = my.length ? [my componentsSeparatedByString:@"."] : nil;
            if (q.count == 4) {
                NSString *pfx = [NSString stringWithFormat:@"%@.%@.%@.", q[0], q[1], q[2]];
                NSMutableArray<NSString *> *cand = [NSMutableArray array];
                NSString *gw = YLDefaultGateway();
                if (gw.length) [cand addObject:gw];
                for (NSString *x in @[@"1", @"2", @"254", @"100", @"10"]) {
                    if (![cand containsObject:x]) [cand addObject:x];
                }
                for (NSString *last in cand) {
                    NSString *ip = [pfx stringByAppendingString:last];
                    int fd = YLConnectTo(ip.UTF8String, 10930, 350);
                    if (fd < 0) continue;
                    NSLog(@"[熊猫] 10930 命中 %@（本机 %@）", ip, my);
                    gRegHit = 1; gRegConn = 1; gRegRx = 0;
                    YLWriteAll(fd, pkt, 16 + jl);
                    uint8_t buf[8192];
                    int idle = 0, sentList = 0;
                    for (;;) {
                        fd_set rs; FD_ZERO(&rs); FD_SET(fd, &rs);
                        struct timeval tv; tv.tv_sec = 1; tv.tv_usec = 0;
                        if (select(fd + 1, &rs, NULL, NULL, &tv) <= 0) {
                            idle++;
                            if (idle > 300) break;
                            continue;
                        }
                        ssize_t got = read(fd, buf, sizeof(buf));
                        if (got <= 0) break;
                        idle = 0;
                        gRegRx += (uint64_t)got;
                        uint16_t ht = (got >= 2) ? (uint16_t)(buf[0] | (buf[1] << 8)) : (uint16_t)0xFFFF;
                        NSLog(@"[熊猫] 10930 收 0x%04x %ldB", ht, (long)got);
                        if (sentList == 0) {
                            sentList = 1;
                            static const char kXml[] =
                                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                                "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                                "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                                "<plist version=\"1.0\"><dict></dict></plist>";
                            YLWriteAll(fd, kXml, sizeof(kXml) - 1);
                            NSLog(@"[熊猫] 10930 清单已发");
                            const uint8_t t01[16] = {0x01, 0x00, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00,
                                                     0x11, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};
                            YLWriteAll(fd, t01, 16);
                            NSLog(@"[熊猫] 10930 hello 已发");
                        }
                        if (ht == 0x0010) {
                            const uint8_t t20[16] = {0x20, 0x00, 0x00, 0x70, 0x10, 0x00, 0x00, 0x00,
                                                     0x30, 0x00, 0x00, 0x70, 0x00, 0x00, 0x00, 0x00};
                            YLWriteAll(fd, t20, 16);
                            NSLog(@"[熊猫] 10930 HU → 0x20");
                        }
                    }
                    gRegConn = 0;
                    close(fd);
                    break;
                }
            }
        }
        sleep(20);
    }
    return NULL;
}

#pragma mark - UDP 发现取证（只收不发）

static const uint16_t kYLUdpPorts[] = {10920, 10921, 10922, 10930, 10710, 10711, 10712,
                                       9888, 9999, 5000, 6000, 8000, 8080, 37000, 45000, 52000};
#define YLUDP_N ((int)(sizeof(kYLUdpPorts) / sizeof(kYLUdpPorts[0])))

static void YLHexDump(const char *tag, const uint8_t *b, ssize_t n) {
    char hex[3 * 96 + 1];
    int k = 0;
    ssize_t lim = n > 96 ? 96 : n;
    for (ssize_t i = 0; i < lim; i++) {
        k += snprintf(hex + k, sizeof(hex) - k, "%02x", b[i]);
    }
    hex[k] = 0;
    char asc[97];
    int j = 0;
    for (ssize_t i = 0; i < lim; i++) {
        asc[j++] = (b[i] >= 0x20 && b[i] < 0x7f) ? (char)b[i] : '.';
    }
    asc[j] = 0;
    NSLog(@"[UDP] %s %ldB %s | %s", tag, (long)n, hex, asc);
}

static void *YLUdpThread(void *arg) {
    int fds[YLUDP_N];
    int nf = 0;
    for (int i = 0; i < YLUDP_N; i++) {
        int s = socket(AF_INET, SOCK_DGRAM, 0);
        if (s < 0) continue;
        int one = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
        int rcv = 1 << 20;
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_port = htons(kYLUdpPorts[i]);
        a.sin_addr.s_addr = INADDR_ANY;
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) < 0) {
            close(s);
            continue;
        }
        fds[nf++] = s;
    }
    NSLog(@"[熊猫] UDP 监听启动，%d/%d 个端口", nf, YLUDP_N);
    if (nf == 0) return NULL;
    for (;;) {
        fd_set rs;
        FD_ZERO(&rs);
        int mx = 0;
        for (int i = 0; i < nf; i++) {
            FD_SET(fds[i], &rs);
            if (fds[i] > mx) mx = fds[i];
        }
        struct timeval tv;
        tv.tv_sec = 2;
        tv.tv_usec = 0;
        if (select(mx + 1, &rs, NULL, NULL, &tv) <= 0) continue;
        for (int i = 0; i < nf; i++) {
            if (!FD_ISSET(fds[i], &rs)) continue;
            uint8_t buf[1500];
            struct sockaddr_in from;
            socklen_t fl = sizeof(from);
            ssize_t got = recvfrom(fds[i], buf, sizeof(buf), 0, (struct sockaddr *)&from, &fl);
            if (got <= 0) continue;
            char ip[INET_ADDRSTRLEN] = {0};
            inet_ntop(AF_INET, &from.sin_addr, ip, sizeof(ip));
            char tag[72];
            snprintf(tag, sizeof(tag), "%u<-%s:%u", kYLUdpPorts[i], ip, ntohs(from.sin_port));
            YLHexDump(tag, buf, got);
        }
    }
    return NULL;
}

static void *YLEcpThread(void *arg) {'''

must('static void *YLEcpThread(void *arg) {', REG, 'register-thread')

# 4) 启动注册线程 + UDP 取证线程
must('    pthread_create(&t, NULL, YLEcpThread, NULL);',
     '    pthread_create(&t, NULL, YLEcpThread, NULL);\n'
     '    pthread_create(&t, NULL, YLRegisterThread, NULL);\n'
     '    pthread_create(&t, NULL, YLUdpThread, NULL);',
     'start-register')

# 5) 屏幕状态条
STATUS = r'''#pragma mark - 状态条（r12）

static UILabel *gYLStatus = nil;

static void YLStatusRefresh(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ YLStatusRefresh(); });
        return;
    }
    UIWindow *win = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { win = w; break; }
    }
    if (!win) win = UIApplication.sharedApplication.windows.firstObject;
    if (!win) return;
    if (!gYLStatus) {
        CGRect f = CGRectMake(10, win.bounds.size.height - 96, win.bounds.size.width - 20, 46);
        gYLStatus = [[UILabel alloc] initWithFrame:f];
        gYLStatus.numberOfLines = 2;
        gYLStatus.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
        gYLStatus.textColor = [UIColor colorWithWhite:1.0 alpha:0.95];
        gYLStatus.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
        gYLStatus.layer.cornerRadius = 6;
        gYLStatus.clipsToBounds = YES;
        gYLStatus.userInteractionEnabled = NO;
        [win addSubview:gYLStatus];
    }
    gYLStatus.text = [NSString stringWithFormat:@"10710 %@ 推%llu\n10922 %@ | 10930 %@ 收%lluB",
                      gVideoFd >= 0 ? @"已连" : @"监听", gSentFrames,
                      gEcpFd >= 0 ? @"已连" : @"监听",
                      gRegHit ? (gRegConn ? @"已连" : @"断开") : @"未命中", gRegRx];
}

static void YLStartServers(void) {'''

must('static void YLStartServers(void) {', STATUS, 'status-bar')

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

open(P, 'w', encoding='utf-8').write(s)
print('已打补丁 %d 处: %s' % (len(done), ', '.join(done)))
