// libYilian.dylib — 注入 CarWithin 1.0.5（com.hanlinzhou.SameDeviceCarPlayPoC）
// 1) 在「输出方式」菜单里插入一项「熊猫」，选中即启动
// 2) 从 AVSampleBufferDisplayLayer 抓 CarPlay 的 H.264 帧，按亿连协议推给车机
// 端口：10710 视频（车机发 0x72 要帧）/ 10711 协商 / 10922 ECP 触摸

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <pthread.h>
#import <unistd.h>
#import <stdlib.h>
#import <errno.h>
#import <string.h>

static int gVideoFd = -1;
static int gNegoFd = -1;
static int gEcpFd = -1;

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static NSData *gPending = nil;
static NSData *gLast = nil;
static NSData *gParams = nil;
static BOOL gGotKey = NO;
static BOOL gServersStarted = NO;
static BOOL gPandaChosen = NO;

static uint64_t gSentFrames = 0;
static uint64_t gEmptyReplies = 0;
static uint64_t gHooked = 0;
static uint64_t gSkipped = 0;
static CGFloat gWidth = 0, gHeight = 0;

static const uint8_t kStartCode[4] = {0, 0, 0, 1};

static void YLStartServers(void);

#pragma mark - annexB

static NSData *YLAnnexBFromAVCC(const uint8_t *p, size_t len) {
    if (!p || len < 5) return nil;
    NSMutableData *out = [NSMutableData dataWithCapacity:len + 16];
    size_t i = 0;
    while (i + 4 <= len) {
        uint32_t n = ((uint32_t)p[i] << 24) | ((uint32_t)p[i + 1] << 16) | ((uint32_t)p[i + 2] << 8) | p[i + 3];
        i += 4;
        if (n == 0 || i + n > len) break;
        [out appendBytes:kStartCode length:4];
        [out appendBytes:(p + i) length:n];
        i += n;
    }
    return out.length ? out : nil;
}

static BOOL YLHasIDR(NSData *annexB) {
    const uint8_t *b = annexB.bytes;
    NSUInteger n = annexB.length;
    for (NSUInteger i = 0; i + 5 <= n; i++) {
        if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1) {
            uint8_t t = b[i + 4] & 0x1F;
            if (t == 5 || t == 7) return YES;
        }
    }
    return NO;
}

static NSData *YLParameterSets(CMFormatDescriptionRef fd) {
    if (!fd) return nil;
    size_t count = 0;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, NULL, NULL, &count, NULL) != noErr) return nil;
    NSMutableData *d = [NSMutableData data];
    for (size_t k = 0; k < count; k++) {
        const uint8_t *ps = NULL;
        size_t l = 0;
        int nalu = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, k, &ps, &l, NULL, &nalu) == noErr && ps && l) {
            [d appendBytes:kStartCode length:4];
            [d appendBytes:ps length:l];
        }
    }
    return d.length ? d : nil;
}

#pragma mark - 抓帧

static void YLHandleSampleBuffer(CMSampleBufferRef sb) {
    if (!sb) return;
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (!fd) { gSkipped++; return; }
    if (CMFormatDescriptionGetMediaSubType(fd) != 'avc1') { gSkipped++; return; }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) { gSkipped++; return; }
    size_t total = CMBlockBufferGetDataLength(bb);
    if (total == 0) { gSkipped++; return; }
    NSMutableData *raw = [NSMutableData dataWithLength:total];
    if (CMBlockBufferCopyDataBytes(bb, 0, total, raw.mutableBytes) != noErr) { gSkipped++; return; }

    NSData *annexB = YLAnnexBFromAVCC(raw.bytes, total);
    if (!annexB) { gSkipped++; return; }

    BOOL idr = YLHasIDR(annexB);
    NSData *params = YLParameterSets(fd);
    if (params) { pthread_mutex_lock(&gLock); gParams = params; pthread_mutex_unlock(&gLock); }
    if (!gGotKey && !idr) { gSkipped++; return; }

    NSMutableData *frame = [NSMutableData dataWithCapacity:annexB.length + 128];
    if (idr) {
        NSData *p = nil;
        pthread_mutex_lock(&gLock); p = gParams; pthread_mutex_unlock(&gLock);
        if (p.length) [frame appendData:p];
        gGotKey = YES;
    }
    [frame appendData:annexB];

    CGSize dim = CMVideoFormatDescriptionGetPresentationDimensions(fd, YES, YES);
    gWidth = dim.width; gHeight = dim.height;

    pthread_mutex_lock(&gLock);
    gPending = frame;
    pthread_mutex_unlock(&gLock);
}

#pragma mark - hook 画面

@interface AVSampleBufferDisplayLayer (YilianHook)
- (void)yl_enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer;
@end

@implementation AVSampleBufferDisplayLayer (YilianHook)
- (void)yl_enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    @try { gHooked++; YLHandleSampleBuffer(sampleBuffer); }
    @catch (NSException *e) { NSLog(@"[亿连] 帧异常: %@", e); }
    [self yl_enqueueSampleBuffer:sampleBuffer];
}
@end

#pragma mark - hook 输出菜单（插入「熊猫」）

static BOOL YLIsOutputMenuTitle(NSString *t) {
    if (!t.length) return NO;
    if ([t containsString:@"寸"]) return YES;
    if ([t isEqualToString:@"CarLife 连接"]) return YES;
    if ([t isEqualToString:@"CarLink 中继"]) return YES;
    if ([t containsString:@"CarLife"] || [t containsString:@"CarLink"]) return YES;
    return NO;
}

static UIMenu *YLPatchMenu(UIMenu *menu) {
    if (!menu) return menu;
    NSArray<UIMenuElement *> *kids = menu.children;
    if (kids.count < 2 || kids.count > 30) return menu;

    NSInteger hits = 0;
    for (UIMenuElement *e in kids) {
        if (YLIsOutputMenuTitle(e.title)) hits++;
    }
    if (hits < 2) return menu;
    for (UIMenuElement *e in kids) {
        if ([e.title isEqualToString:@"熊猫"]) return menu;
    }

    UIAction *action = [UIAction actionWithTitle:@"熊猫" image:nil identifier:@"yl.panda" handler:^(__kindof UIAction *a) {
        gPandaChosen = YES;
        NSLog(@"[亿连] 输出方式已选：熊猫，启动 10710/10711/10922");
        YLStartServers();
    }];
    NSMutableArray<UIMenuElement *> *nw = [NSMutableArray arrayWithObject:action];
    [nw addObjectsFromArray:kids];
    NSLog(@"[亿连] 已在输出菜单插入「熊猫」（原 %lu 项）", (unsigned long)kids.count);
    return [menu menuByReplacingChildren:nw];
}

@interface UIButton (YilianMenu)
- (void)yl_setMenu:(UIMenu *)menu;
@end

@implementation UIButton (YilianMenu)
- (void)yl_setMenu:(UIMenu *)menu {
    UIMenu *patched = menu;
    @try { patched = YLPatchMenu(menu); }
    @catch (NSException *e) { NSLog(@"[亿连] 菜单插入异常: %@", e); patched = menu; }
    [self yl_setMenu:patched];
}
@end

static BOOL YLSwizzle(Class cls, SEL orig, SEL mine) {
    if (!cls) return NO;
    Method m1 = class_getInstanceMethod(cls, orig);
    Method m2 = class_getInstanceMethod(cls, mine);
    if (!m1 || !m2) return NO;
    method_exchangeImplementations(m1, m2);
    return YES;
}

static void YLInstallHooks(void) {
    Class layer = NSClassFromString(@"AVSampleBufferDisplayLayer");
    BOOL a = YLSwizzle(layer, @selector(enqueueSampleBuffer:), @selector(yl_enqueueSampleBuffer:));
    BOOL b = YLSwizzle([UIButton class], @selector(setMenu:), @selector(yl_setMenu:));
    NSLog(@"[亿连] hook 画面=%@ 菜单=%@", a ? @"OK" : @"FAIL", b ? @"OK" : @"FAIL");
}

#pragma mark - socket

static int YLListen(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) < 0) { close(fd); return -1; }
    if (listen(fd, 4) < 0) { close(fd); return -1; }
    return fd;
}

static BOOL YLReadFull(int fd, uint8_t *buf, size_t need) {
    size_t got = 0;
    while (got < need) {
        ssize_t r = read(fd, buf + got, need - got);
        if (r <= 0) return NO;
        got += (size_t)r;
    }
    return YES;
}

static void YLWriteAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, p + off, len - off);
        if (w <= 0) return;
        off += (size_t)w;
    }
}

static void YLReplyVideo(void) {
    if (gVideoFd < 0) return;
    NSData *frame = nil;
    pthread_mutex_lock(&gLock);
    frame = gPending ?: gLast;
    gPending = nil;
    pthread_mutex_unlock(&gLock);

    if (frame.length) {
        uint32_t n = (uint32_t)frame.length;
        uint8_t hdr[4] = {(uint8_t)(n & 0xFF), (uint8_t)((n >> 8) & 0xFF), (uint8_t)((n >> 16) & 0xFF), (uint8_t)((n >> 24) & 0xFF)};
        YLWriteAll(gVideoFd, hdr, 4);
        YLWriteAll(gVideoFd, frame.bytes, frame.length);
        pthread_mutex_lock(&gLock);
        gLast = frame;
        gSentFrames++;
        pthread_mutex_unlock(&gLock);
    } else {
        uint8_t z[4] = {0, 0, 0, 0};
        YLWriteAll(gVideoFd, z, 4);
        gEmptyReplies++;
    }
}

static void *YLVideoThread(void *arg) {
    int lfd = YLListen(10710);
    if (lfd < 0) { NSLog(@"[亿连] 10710 监听失败 errno=%d", errno); return NULL; }
    NSLog(@"[亿连] 10710 视频口就绪");
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gVideoFd = c;
        int on = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
        NSLog(@"[亿连] 车机连入 10710 ← %s", inet_ntoa(peer.sin_addr));
        uint8_t req[8];
        while (YLReadFull(c, req, 8)) {
            if (req[0] == 0x72) YLReplyVideo();
        }
        NSLog(@"[亿连] 10710 断开，已推 %llu 帧", gSentFrames);
        close(c);
        gVideoFd = -1;
    }
    return NULL;
}

static void *YLNegoThread(void *arg) {
    int lfd = YLListen(10711);
    if (lfd < 0) { NSLog(@"[亿连] 10711 监听失败 errno=%d", errno); return NULL; }
    NSLog(@"[亿连] 10711 协商口就绪");
    const uint8_t reply[16] = {0x11, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x02, 0x00, 0x00, 0x00, 0x00, 0x04, 0xF0, 0x01};
    const uint8_t ack[8] = {0x41, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gNegoFd = c;
        NSLog(@"[亿连] 车机连入 10711 ← %s", inet_ntoa(peer.sin_addr));
        for (;;) {
            uint8_t hdr[8];
            if (!YLReadFull(c, hdr, 8)) break;
            uint16_t type = (uint16_t)(hdr[0] | (hdr[1] << 8));
            uint16_t len = (uint16_t)(hdr[2] | (hdr[3] << 8));
            BOOL ok = YES;
            if (len > 0) {
                uint8_t *payload = (uint8_t *)malloc(len);
                if (!payload) break;
                ok = YLReadFull(c, payload, len);
                if (ok && type == 0x0010 && len >= 12) {
                    uint32_t w = 0, h = 0, br = 0;
                    memcpy(&w, payload + 0, 4);
                    memcpy(&h, payload + 4, 4);
                    memcpy(&br, payload + 8, 4);
                    NSLog(@"[亿连] 协商参数 %u x %u 码率 %u", w, h, br);
                }
                free(payload);
            }
            if (!ok) break;
            if (type == 0x0010) {
                YLWriteAll(c, reply, sizeof(reply));
                NSLog(@"[亿连] 已回协商 0x11");
            } else if (type == 0x0040) {
                YLWriteAll(c, ack, sizeof(ack));
                NSLog(@"[亿连] 已回 0x41");
            }
        }
        NSLog(@"[亿连] 10711 断开");
        close(c);
        gNegoFd = -1;
    }
    return NULL;
}

static void *YLEcpThread(void *arg) {
    int lfd = YLListen(10922);
    if (lfd < 0) { NSLog(@"[亿连] 10922 监听失败 errno=%d", errno); return NULL; }
    NSLog(@"[亿连] 10922 ECP 口就绪");
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gEcpFd = c;
        NSLog(@"[亿连] 车机连入 10922 ← %s", inet_ntoa(peer.sin_addr));
        for (;;) {
            uint8_t hdr[16];
            if (!YLReadFull(c, hdr, 16)) break;
            uint16_t type = (uint16_t)(hdr[0] | (hdr[1] << 8));
            uint16_t seq = (uint16_t)(hdr[2] | (hdr[3] << 8));
            uint32_t total = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) | ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
            if (total < 16 || total > (1u << 22)) break;
            uint32_t rest = total - 16;
            if (rest) {
                uint8_t *payload = (uint8_t *)malloc(rest);
                if (!payload) break;
                BOOL ok = YLReadFull(c, payload, rest);
                if (!ok) { free(payload); break; }
                if (type == 0x0060 && rest >= 8) {
                    uint32_t x = 0, y = 0;
                    memcpy(&x, payload, 4);
                    memcpy(&y, payload + 4, 4);
                    NSLog(@"[亿连] 触摸 %u,%u", x, y);
                }
                free(payload);
            }
            uint16_t rtype = (uint16_t)(type + 1);
            uint8_t r[16] = {0};
            r[0] = (uint8_t)(rtype & 0xFF); r[1] = (uint8_t)(rtype >> 8);
            r[2] = (uint8_t)(seq & 0xFF);   r[3] = (uint8_t)(seq >> 8);
            r[4] = 0x10; r[5] = 0; r[6] = 0; r[7] = 0;
            r[8] = (uint8_t)(seq & 0xFF);   r[9] = (uint8_t)(seq >> 8);
            YLWriteAll(c, r, 16);
        }
        NSLog(@"[亿连] 10922 断开");
        close(c);
        gEcpFd = -1;
    }
    return NULL;
}

static void YLStartServers(void) {
    static pthread_mutex_t onceLock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&onceLock);
    if (gServersStarted) { pthread_mutex_unlock(&onceLock); return; }
    gServersStarted = YES;
    pthread_mutex_unlock(&onceLock);

    pthread_t t;
    pthread_create(&t, NULL, YLVideoThread, NULL);
    pthread_create(&t, NULL, YLNegoThread, NULL);
    pthread_create(&t, NULL, YLEcpThread, NULL);

    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);
            NSLog(@"[亿连] 样本 %llu / 推 %llu / 空 %llu / 跳过 %llu / 选熊猫 %d",
                  gHooked, gSentFrames, gEmptyReplies, gSkipped, gPandaChosen ? 1 : 0);
            if (gWidth > 0) NSLog(@"[亿连] 当前画面 %.0f x %.0f", gWidth, gHeight);
        }
    });
}

#pragma mark - 入口

__attribute__((constructor))
static void YLInit(void) {
    @autoreleasepool {
        NSLog(@"[亿连] libYilian 加载 in %@", NSProcessInfo.processInfo.processName);
        YLInstallHooks();
        YLStartServers();
    }
}
