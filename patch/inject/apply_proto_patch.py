#!/usr/bin/env python3
"""把驾驶伴侣 13.4.0 的真机协议补进 1.0.5 壳的注入层：
1) 10930 注册（包名 com.carbit.edrive.neutral），让车机知道手机 IP
2) 10930 会话按真机序列应答：hello→0x0001、0x0010→0x0011+1274B 设备信息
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
     '#import <math.h>\n#import <ifaddrs.h>\n#import <net/if.h>\n#import <fcntl.h>\n#import <sys/select.h>\n#import <sys/stat.h>',
     'includes')

# 1b) 文件日志双写：NSLog 同时落到 /var/mobile/Media/PandaLog/panda.log
LOG = r'''#import <sys/time.h>

#pragma mark - 文件日志（NSLog 双写，r11）

static pthread_mutex_t gYLLogLock = PTHREAD_MUTEX_INITIALIZER;
static FILE *gYLLogFp = NULL;
static int gYLLogTried = 0;

static uint64_t gRegHit = 0, gRegRx = 0, gEcpRx = 0;
static int gRegConn = 0;

static void YLLogOpenLocked(void) {
    if (gYLLogTried) return;
    gYLLogTried = 1;
    mkdir("/var/mobile/Media", 0755);
    mkdir("/var/mobile/Media/PandaLog", 0755);
    gYLLogFp = fopen("/var/mobile/Media/PandaLog/panda.log", "a");
    if (!gYLLogFp) {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *p = [dir stringByAppendingPathComponent:@"panda.log"];
        gYLLogFp = fopen(p.UTF8String, "a");
    }
    if (gYLLogFp) {
        fprintf(gYLLogFp, "\n===== r11 启动 pid=%d =====\n", (int)getpid());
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

# 2b) 10922 接收字节计数（供状态条显示，判断车机连进来后走到哪一步）
must('            uint32_t rest = total - 16;',
     '            uint32_t rest = total - 16;\n'
     '            gEcpRx += (uint64_t)(16 + rest);',
     'ecp-rx')

# 3) 注册线程，插在 YLEcpThread 之前
DEV = open('patch/inject/dev_info.json', encoding='utf-8').read().rstrip()
if len(DEV) != 1274:
    sys.exit('dev_info.json 长度 %d，应为 1274（必须与真机 10930 握手包等长）' % len(DEV))
_H = DEV.encode().hex()
DEV_C = 'static const char kDevInfo[] =\n'
for _i in range(0, len(_H), 64):
    _c = _H[_i:_i + 64]
    DEV_C += '    "' + ''.join('\\x' + _c[_j:_j + 2] for _j in range(0, len(_c), 2)) + '"\n'
DEV_C += ';\n'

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

static int YLScanSubnet(const char *pfx, char *hit, size_t hitlen) {
    for (int base = 1; base <= 254; base += 32) {
        int fds[32];
        char ips[32][24];
        int cnt = 0;
        for (int i = 0; i < 32 && base + i <= 254; i++) {
            snprintf(ips[cnt], sizeof(ips[cnt]), "%s.%d", pfx, base + i);
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) continue;
            int fl = fcntl(fd, F_GETFL, 0);
            fcntl(fd, F_SETFL, fl | O_NONBLOCK);
            struct sockaddr_in a;
            memset(&a, 0, sizeof(a));
            a.sin_family = AF_INET;
            a.sin_port = htons(10930);
            inet_pton(AF_INET, ips[cnt], &a.sin_addr);
            if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
                snprintf(hit, hitlen, "%s", ips[cnt]);
                for (int j = 0; j < cnt; j++) close(fds[j]);
                fcntl(fd, F_SETFL, fl);
                return fd;
            }
            fds[cnt] = fd;
            cnt++;
        }
        if (cnt == 0) break;
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 400000;
        select(0, NULL, NULL, NULL, &tv);
        for (int i = 0; i < cnt; i++) {
            int err = -1;
            socklen_t l = sizeof(err);
            if (getsockopt(fds[i], SOL_SOCKET, SO_ERROR, &err, &l) == 0 && err == 0) {
                snprintf(hit, hitlen, "%s", ips[i]);
                for (int j = 0; j < cnt; j++) if (j != i) close(fds[j]);
                fcntl(fds[i], F_SETFL, fcntl(fds[i], F_GETFL, 0) & ~O_NONBLOCK);
                return fds[i];
            }
            close(fds[i]);
        }
    }
    return -1;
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

''' + DEV_C + r'''
static const uint8_t kHdrHello[16] = {0x01, 0x00, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00,
                                      0x11, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};
static const uint8_t kHdrDev[16] = {0x11, 0x00, 0x01, 0x00, 0x0A, 0x05, 0x00, 0x00,
                                    0x1B, 0x05, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};

static void YLPatchHUTime(char *j, size_t n) {
    const char *k = "\"currentHUTime\" : ";
    char *p = strstr(j, k);
    if (!p) return;
    p += strlen(k);
    struct timeval tv;
    gettimeofday(&tv, NULL);
    char ts[20];
    snprintf(ts, sizeof(ts), "%lld", (long long)tv.tv_sec * 1000 + tv.tv_usec / 1000);
    size_t l = strlen(ts);
    for (size_t i = 0; i < l && p + i < j + n; i++) p[i] = ts[i];
}

static void YLDoRegister(int fd, NSString *ip, NSString *my, const uint8_t *pkt, size_t plen) {
    NSLog(@"[熊猫] 10930 命中 %@（本机 %@）", ip, my);
    gRegHit = 1; gRegConn = 1; gRegRx = 0;
    YLWriteAll(fd, pkt, plen);
    size_t dl = sizeof(kDevInfo) - 1;
    char *devBuf = (char *)malloc(dl);
    if (devBuf) { memcpy(devBuf, kDevInfo, dl); YLPatchHUTime(devBuf, dl); }
    static uint8_t acc[131072];
    size_t alen = 0;
    int idle = 0, sentDev = 0;
    for (;;) {
        fd_set rs; FD_ZERO(&rs); FD_SET(fd, &rs);
        struct timeval tv; tv.tv_sec = 1; tv.tv_usec = 0;
        if (select(fd + 1, &rs, NULL, NULL, &tv) <= 0) {
            idle++;
            if (idle > 300) break;
            continue;
        }
        if (alen >= sizeof(acc)) alen = 0;
        ssize_t got = read(fd, acc + alen, sizeof(acc) - alen);
        if (got <= 0) break;
        idle = 0;
        alen += (size_t)got;
        gRegRx += (uint64_t)got;

        size_t off = 0;
        while (alen - off >= 16) {
            uint8_t *b = acc + off;
            if (b[0] == '{' || b[0] == '\n' || b[0] == '"' || b[0] == ' ' || b[0] == '[') {
                off += 16;
                continue;
            }
            uint16_t ht = (uint16_t)(b[0] | (b[1] << 8));
            uint16_t fl = (uint16_t)(b[2] | (b[3] << 8));
            uint32_t total = 0;
            memcpy(&total, b + 4, 4);
            if (total < 16 || total > 120000 || total > sizeof(acc)) {
                off += 16;
                continue;
            }
            if (alen - off < total) break;
            NSLog(@"[熊猫] 10930 包 type=0x%04x flag=0x%04x total=%u", ht, fl, total);
            if (fl == 0x8000 && total == 16) {
                YLWriteAll(fd, b, 16);
            } else if (ht == 0x0000) {
                YLWriteAll(fd, kHdrHello, 16);
            } else if (ht == 0x0010 && !sentDev && devBuf) {
                sentDev = 1;
                YLWriteAll(fd, kHdrDev, 16);
                YLWriteAll(fd, devBuf, dl);
                NSLog(@"[熊猫] 10930 设备信息已发 %lu B", (unsigned long)dl);
            } else if (ht & 1) {
                /* 车机应答包（0x0011 status:true 等），真机不回，回了必断 */
            } else {
                uint8_t r[16];
                memcpy(r, b, 16);
                r[0] = (uint8_t)(b[0] + 1);
                YLWriteAll(fd, r, 16);
            }
            off += total;
        }
        if (off > 0) {
            memmove(acc, acc + off, alen - off);
            alen -= off;
        }
    }
    if (devBuf) free(devBuf);
    gRegConn = 0;
    close(fd);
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
                int hit = 0;
                for (NSString *last in @[@"1", @"2", @"254", @"100", @"10"]) {
                    NSString *ip = [pfx stringByAppendingString:last];
                    int fd = YLConnectTo(ip.UTF8String, 10930, 350);
                    if (fd < 0) continue;
                    hit = 1;
                    YLDoRegister(fd, ip, my, pkt, 16 + jl);
                    break;
                }
                if (!hit) {
                    char h[24] = {0};
                    int fd = YLScanSubnet(pfx.UTF8String, h, sizeof(h));
                    if (fd >= 0) {
                        YLDoRegister(fd, [NSString stringWithUTF8String:h], my, pkt, 16 + jl);
                    } else {
                        NSLog(@"[熊猫] 10930 %@0/24 全段未命中", pfx);
                    }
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
    gYLStatus.text = [NSString stringWithFormat:@"10710 %@ 推%llu\n10922 %@收%lluB | 10930 %@收%lluB",
                      gVideoFd >= 0 ? @"已连" : @"监听", gSentFrames,
                      gEcpFd >= 0 ? @"已连" : @"监听", gEcpRx,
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
