// libYilian.dylib — CarWithin 1.0.5 注入版
// 10711 协商 / 10710 视频 / 10922 触摸 + 输出菜单「熊猫」
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <pthread.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
#import <errno.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <math.h>

static int gVideoFd = -1, gNegoFd = -1, gEcpFd = -1;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static NSData *gPending = nil, *gLast = nil, *gParams = nil;
static BOOL gGotKey = NO, gServersStarted = NO, gPandaChosen = NO;
static uint64_t gSentFrames = 0, gEmptyReplies = 0, gHooked = 0, gSkipped = 0;
static uint64_t gTouchPackets = 0, gTouchInjected = 0;
static CGFloat gWidth = 0, gHeight = 0;
static const uint8_t kSC[4] = {0, 0, 0, 1};

static void YLStartServers(void);

#pragma mark - H264

static NSData *YLAnnexB(const uint8_t *p, size_t len) {
    if (!p || len < 5) return nil;
    NSMutableData *out = [NSMutableData dataWithCapacity:len + 16];
    size_t i = 0;
    while (i + 4 <= len) {
        uint32_t n = ((uint32_t)p[i] << 24) | ((uint32_t)p[i + 1] << 16) | ((uint32_t)p[i + 2] << 8) | p[i + 3];
        i += 4;
        if (n == 0 || i + n > len) break;
        [out appendBytes:kSC length:4];
        [out appendBytes:(p + i) length:n];
        i += n;
    }
    return out.length ? out : nil;
}

static BOOL YLHasIDR(NSData *d) {
    const uint8_t *b = d.bytes;
    NSUInteger n = d.length;
    for (NSUInteger i = 0; i + 5 <= n; i++) {
        if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 0 && b[i + 3] == 1) {
            uint8_t t = b[i + 4] & 0x1F;
            if (t == 5 || t == 7) return YES;
        }
    }
    return NO;
}

static NSData *YLParams(CMFormatDescriptionRef fd) {
    size_t count = 0;
    if (!fd || CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, NULL, NULL, &count, NULL) != noErr) return nil;
    NSMutableData *d = [NSMutableData data];
    for (size_t k = 0; k < count; k++) {
        const uint8_t *ps = NULL;
        size_t l = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, k, &ps, &l, NULL, NULL) == noErr && ps && l) {
            [d appendBytes:kSC length:4];
            [d appendBytes:ps length:l];
        }
    }
    return d.length ? d : nil;
}

static void YLOnSample(CMSampleBufferRef sb) {
    if (!sb) return;
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (!fd || CMFormatDescriptionGetMediaSubType(fd) != 'avc1') { gSkipped++; return; }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) { gSkipped++; return; }
    size_t total = CMBlockBufferGetDataLength(bb);
    if (!total) { gSkipped++; return; }
    NSMutableData *raw = [NSMutableData dataWithLength:total];
    if (CMBlockBufferCopyDataBytes(bb, 0, total, raw.mutableBytes) != noErr) { gSkipped++; return; }
    NSData *ab = YLAnnexB(raw.bytes, total);
    if (!ab) { gSkipped++; return; }
    BOOL idr = YLHasIDR(ab);
    NSData *ps = YLParams(fd);
    if (ps) { pthread_mutex_lock(&gLock); gParams = ps; pthread_mutex_unlock(&gLock); }
    if (!gGotKey && !idr) { gSkipped++; return; }
    NSMutableData *frame = [NSMutableData dataWithCapacity:ab.length + 128];
    if (idr) {
        NSData *p = nil;
        pthread_mutex_lock(&gLock); p = gParams; pthread_mutex_unlock(&gLock);
        if (p.length) [frame appendData:p];
        gGotKey = YES;
    }
    [frame appendData:ab];
    CGSize dim = CMVideoFormatDescriptionGetPresentationDimensions(fd, YES, YES);
    gWidth = dim.width; gHeight = dim.height;
    pthread_mutex_lock(&gLock); gPending = frame; pthread_mutex_unlock(&gLock);
}

@interface AVSampleBufferDisplayLayer (YLHook)
- (void)yl_enqueueSampleBuffer:(CMSampleBufferRef)sb;
@end
@implementation AVSampleBufferDisplayLayer (YLHook)
- (void)yl_enqueueSampleBuffer:(CMSampleBufferRef)sb {
    @try { gHooked++; YLOnSample(sb); } @catch (NSException *e) { NSLog(@"[熊猫] 帧异常 %@", e); }
    [self yl_enqueueSampleBuffer:sb];
}
@end

#pragma mark - HID

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventSystemClient *IOHIDClientRef;
typedef IOHIDEventRef (*YLCreateFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                    double, double, double, double, double, bool, bool, CFOptionFlags);
typedef void (*YLDispatchFn)(IOHIDClientRef, IOHIDEventRef);

static IOHIDClientRef gClient = NULL;
static YLCreateFn gCreate = NULL;
static YLDispatchFn gDispatch = NULL;
static BOOL gHIDTried = NO;

static void YLSetupHID(void) {
    if (gHIDTried) return;
    gHIDTried = YES;
    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) { NSLog(@"[熊猫] IOKit 打不开"); return; }
    gCreate = (YLCreateFn)dlsym(h, "IOHIDEventCreateDigitizerFingerEvent");
    gDispatch = (YLDispatchFn)dlsym(h, "IOHIDEventSystemClientDispatchEvent");
    IOHIDClientRef (*mk)(CFAllocatorRef) = (IOHIDClientRef (*)(CFAllocatorRef))dlsym(h, "IOHIDEventSystemClientCreate");
    if (!gCreate || !gDispatch || !mk) {
        NSLog(@"[熊猫] HID 符号缺失");
        return;
    }
    gClient = mk(kCFAllocatorDefault);
    NSLog(@"[熊猫] HID 就绪 %p", gClient);
}

static void YLInject(CGFloat x, CGFloat y, int phase) {
    YLSetupHID();
    if (!gCreate || !gDispatch) return;
    uint32_t mask = phase == 0 ? 0x07 : (phase == 1 ? 0x04 : 0x03);
    bool touchOn = phase != 2, rangeOn = phase != 2;
    IOHIDEventRef ev = gCreate(kCFAllocatorDefault, mach_absolute_time(), 0, 2, mask,
                               x, y, 0, phase == 2 ? 0 : 1, 0, rangeOn, touchOn, 0);
    if (!ev) return;
    gDispatch(gClient, ev);
    CFRelease(ev);
    gTouchInjected++;
}

static UIView *YLFindSurface(UIView *v, int depth) {
    if (!v || depth > 10) return nil;
    if ([NSStringFromClass(v.class) containsString:@"H264Surface"]) return v;
    for (UIView *s in v.subviews) {
        UIView *r = YLFindSurface(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

static void YLTouch(CGFloat u, CGFloat v, int phase) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *surf = nil;
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            surf = YLFindSurface(w, 0);
            if (surf) break;
        }
        CGRect r = (surf && surf.window) ? [surf.window convertRect:surf.bounds fromView:surf]
                                          : UIScreen.mainScreen.bounds;
        YLInject(r.origin.x + u * r.size.width, r.origin.y + v * r.size.height, phase);
    });
}

#pragma mark - 触摸网格

#define GW 64
#define GH 32
#define GBYTES (GW * GH * 2)

static BOOL YLGridPoint(const uint8_t *g, size_t len, CGFloat *ou, CGFloat *ov, int *os) {
    if (!g || len < GBYTES) return NO;
    const int16_t *c = (const int16_t *)g;
    int best = 0, bi = -1, bj = -1;
    for (int j = 0; j < GH; j++) {
        for (int i = 0; i < GW; i++) {
            int v = (int)c[j * GW + i];
            if (v > best) { best = v; bi = i; bj = j; }
        }
    }
    if (best <= 0 || bi < 0) return NO;
    double sw = 0, sx = 0, sy = 0;
    for (int j = bj - 2; j <= bj + 2; j++) {
        if (j < 0 || j >= GH) continue;
        for (int i = bi - 2; i <= bi + 2; i++) {
            if (i < 0 || i >= GW) continue;
            int v = (int)c[j * GW + i];
            if (v <= 0) continue;
            sw += v; sx += (double)i * v; sy += (double)j * v;
        }
    }
    if (sw <= 0) return NO;
    *ou = (sx / sw) / (double)(GW - 1);
    *ov = (sy / sw) / (double)(GH - 1);
    if (os) *os = best;
    return YES;
}

#pragma mark - 菜单

static BOOL YLIsOutput(NSString *t) {
    if (!t.length) return NO;
    if ([t containsString:@"寸"]) return YES;
    if ([t containsString:@"CarLife"] || [t containsString:@"CarLink"]) return YES;
    return NO;
}

static UIMenu *YLPatch(UIMenu *menu, UIButton *btn) {
    if (!menu) return menu;
    NSArray<UIMenuElement *> *kids = menu.children;
    if (kids.count < 2 || kids.count > 30) return menu;
    NSInteger hits = 0;
    for (UIMenuElement *e in kids) if (YLIsOutput(e.title)) hits++;
    if (hits < 2) return menu;
    for (UIMenuElement *e in kids) if ([e.title isEqualToString:@"熊猫"]) return menu;

    __weak UIButton *wb = btn;
    UIAction *act = [UIAction actionWithTitle:@"熊猫" image:nil identifier:@"yl.panda"
                                      handler:^(__kindof UIAction *a) {
        gPandaChosen = YES;
        UIButton *b = wb;
        if (b) {
            UIButtonConfiguration *cfg = b.configuration;
            if (cfg) { cfg.title = @"熊猫"; b.configuration = cfg; }
            else { [b setTitle:@"熊猫" forState:UIControlStateNormal]; }
        }
        NSLog(@"[熊猫] 已选中熊猫，亿连通道运行中");
        YLStartServers();
    }];
    if (gPandaChosen) act.state = UIMenuElementStateOn;

    NSMutableArray<UIMenuElement *> *nw = [NSMutableArray arrayWithObject:act];
    [nw addObjectsFromArray:kids];
    NSLog(@"[熊猫] 菜单已插入熊猫（原 %lu 项）", (unsigned long)kids.count);
    return [menu menuByReplacingChildren:nw];
}

@interface UIButton (YLMenu)
- (void)yl_setMenu:(UIMenu *)menu;
@end
@implementation UIButton (YLMenu)
- (void)yl_setMenu:(UIMenu *)menu {
    UIMenu *p = menu;
    @try { p = YLPatch(menu, self); } @catch (NSException *e) { NSLog(@"[熊猫] 菜单异常 %@", e); p = menu; }
    [self yl_setMenu:p];
}
@end

static BOOL YLSwizzle(Class c, SEL a, SEL b) {
    Method m1 = class_getInstanceMethod(c, a), m2 = class_getInstanceMethod(c, b);
    if (!m1 || !m2) return NO;
    method_exchangeImplementations(m1, m2);
    return YES;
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
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(fd, 4) < 0) { close(fd); return -1; }
    return fd;
}

static BOOL YLReadAll(int fd, uint8_t *buf, size_t need) {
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
    NSData *f = nil;
    pthread_mutex_lock(&gLock); f = gPending; gPending = nil; pthread_mutex_unlock(&gLock);
    if (f.length) {
        uint32_t n = (uint32_t)f.length;
        uint8_t h[4] = {(uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
        YLWriteAll(gVideoFd, h, 4);
        YLWriteAll(gVideoFd, f.bytes, f.length);
        pthread_mutex_lock(&gLock); gLast = f; gSentFrames++; pthread_mutex_unlock(&gLock);
    } else {
        uint8_t z[4] = {0, 0, 0, 0};
        YLWriteAll(gVideoFd, z, 4);
        gEmptyReplies++;
    }
}

static void *YLVideoThread(void *arg) {
    int lfd = YLListen(10710);
    if (lfd < 0) { NSLog(@"[熊猫] 10710 失败 errno=%d", errno); return NULL; }
    NSLog(@"[熊猫] 10710 就绪");
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gVideoFd = c;
        int on = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
        NSLog(@"[熊猫] 车机连入 10710 ← %s", inet_ntoa(peer.sin_addr));
        uint8_t req[8];
        while (YLReadAll(c, req, 8)) if (req[0] == 0x72) YLReplyVideo();
        NSLog(@"[熊猫] 10710 断开，推 %llu", gSentFrames);
        close(c);
        gVideoFd = -1;
    }
    return NULL;
}

static void *YLNegoThread(void *arg) {
    int lfd = YLListen(10711);
    if (lfd < 0) { NSLog(@"[熊猫] 10711 失败 errno=%d", errno); return NULL; }
    NSLog(@"[熊猫] 10711 就绪");
    const uint8_t reply[16] = {0x11, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
                               0x02, 0x00, 0x00, 0x00, 0x00, 0x04, 0xF0, 0x01};
    const uint8_t a41[8] = {0x41, 0, 0, 0, 0, 0, 0, 0};
    const uint8_t a71[8] = {0x71, 0, 0, 0, 0, 0, 0, 0};
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gNegoFd = c;
        NSLog(@"[熊猫] 车机连入 10711 ← %s", inet_ntoa(peer.sin_addr));
        for (;;) {
            uint8_t hdr[8];
            if (!YLReadAll(c, hdr, 8)) break;
            uint16_t type = (uint16_t)(hdr[0] | (hdr[1] << 8));
            uint16_t len = (uint16_t)(hdr[2] | (hdr[3] << 8));
            BOOL ok = YES;
            if (len) {
                uint8_t *p = (uint8_t *)malloc(len);
                if (!p) break;
                ok = YLReadAll(c, p, len);
                if (ok && type == 0x0010 && len >= 32) {
                    uint16_t w = 0, h = 0;
                    memcpy(&w, p, 2);
                    memcpy(&h, p + 2, 2);
                    uint32_t br = 0;
                    memcpy(&br, p + 20, 4);
                    NSLog(@"[熊猫] 车机协商 %u x %u 码率 %u", w, h, br);
                }
                free(p);
            }
            if (!ok) break;
            if (type == 0x0010) { YLWriteAll(c, reply, 16); NSLog(@"[熊猫] 回协商 0x11（1024x496）"); }
            else if (type == 0x0040) { YLWriteAll(c, a41, 8); NSLog(@"[熊猫] 回 0x41"); }
            else if (type == 0x0070) { YLWriteAll(c, a71, 8); NSLog(@"[熊猫] 回 0x71"); }
        }
        NSLog(@"[熊猫] 10711 断开");
        close(c);
        gNegoFd = -1;
    }
    return NULL;
}

static void *YLEcpThread(void *arg) {
    int lfd = YLListen(10922);
    if (lfd < 0) { NSLog(@"[熊猫] 10922 失败 errno=%d", errno); return NULL; }
    NSLog(@"[熊猫] 10922 就绪");
    BOOL down = NO;
    CGFloat lu = 0, lv = 0;
    for (;;) {
        struct sockaddr_in peer;
        socklen_t pl = sizeof(peer);
        int c = accept(lfd, (struct sockaddr *)&peer, &pl);
        if (c < 0) continue;
        gEcpFd = c;
        down = NO;
        NSLog(@"[熊猫] 车机连入 10922 ← %s", inet_ntoa(peer.sin_addr));
        for (;;) {
            uint8_t hdr[16];
            if (!YLReadAll(c, hdr, 16)) break;
            uint16_t type = (uint16_t)(hdr[0] | (hdr[1] << 8));
            uint16_t seq = (uint16_t)(hdr[2] | (hdr[3] << 8));
            uint32_t total = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) |
                             ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
            if (total < 16 || total > (1u << 22)) break;
            uint32_t rest = total - 16;
            uint8_t *p = NULL;
            if (rest) {
                p = (uint8_t *)malloc(rest);
                if (!p) break;
                if (!YLReadAll(c, p, rest)) { free(p); break; }
            }
            if (type == 0x0060 && rest >= GBYTES) {
                gTouchPackets++;
                CGFloat u = 0, v = 0;
                int s = 0;
                if (YLGridPoint(p, rest, &u, &v, &s)) {
                    if (!down) {
                        YLTouch(u, v, 0);
                        down = YES;
                        NSLog(@"[熊猫] 触摸按下 %.3f,%.3f 强度 %d", u, v, s);
                    } else if (fabs(u - lu) > 0.004 || fabs(v - lv) > 0.004) {
                        YLTouch(u, v, 1);
                    }
                    lu = u; lv = v;
                } else if (down) {
                    YLTouch(lu, lv, 2);
                    down = NO;
                    NSLog(@"[熊猫] 触摸抬起");
                }
            }
            free(p);
            if (type == 0x0060) {
                const uint8_t t61[16] = {0x61, 0x00, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00,
                                         0x71, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};
                YLWriteAll(c, t61, 16);
            } else {
                uint16_t rt = (uint16_t)(type + 1);
                uint8_t r[16] = {0};
                r[0] = (uint8_t)(rt & 0xFF); r[1] = (uint8_t)(rt >> 8);
                r[2] = (uint8_t)(seq & 0xFF); r[3] = (uint8_t)(seq >> 8);
                r[4] = 0x10;
                r[8] = (uint8_t)(seq & 0xFF); r[9] = (uint8_t)(seq >> 8);
                YLWriteAll(c, r, 16);
            }
        }
        NSLog(@"[熊猫] 10922 断开");
        close(c);
        gEcpFd = -1;
    }
    return NULL;
}

static void YLStartServers(void) {
    static pthread_mutex_t once = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&once);
    if (gServersStarted) { pthread_mutex_unlock(&once); return; }
    gServersStarted = YES;
    pthread_mutex_unlock(&once);
    pthread_t t;
    pthread_create(&t, NULL, YLVideoThread, NULL);
    pthread_create(&t, NULL, YLNegoThread, NULL);
    pthread_create(&t, NULL, YLEcpThread, NULL);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            sleep(5);
            NSLog(@"[熊猫] 样本 %llu 推 %llu 空 %llu 跳过 %llu 触摸 %llu→%llu 选熊猫 %d",
                  gHooked, gSentFrames, gEmptyReplies, gSkipped, gTouchPackets, gTouchInjected, gPandaChosen ? 1 : 0);
            if (gWidth > 0) NSLog(@"[熊猫] 画面 %.0f x %.0f", gWidth, gHeight);
        }
    });
}

__attribute__((constructor))
static void YLInit(void) {
    @autoreleasepool {
        NSLog(@"[熊猫] 加载 %@", NSProcessInfo.processInfo.processName);
        Class layer = NSClassFromString(@"AVSampleBufferDisplayLayer");
        BOOL a = YLSwizzle(layer, @selector(enqueueSampleBuffer:), @selector(yl_enqueueSampleBuffer:));
        BOOL b = YLSwizzle([UIButton class], @selector(setMenu:), @selector(yl_setMenu:));
        NSLog(@"[熊猫] hook 画面=%d 菜单=%d", a, b);
        YLSetupHID();
        YLStartServers();
    }
}
