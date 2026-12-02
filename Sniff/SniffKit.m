// 抓包件 v2：注入「驾驶伴侣」，只记录不改行为。
//
// v1 的致命 bug（有 .ips 为证）：
//   my_read -> dlsym(RTLD_NEXT,"read") -> 拿到的是 my_read 自己 -> 无限自递归
//   -> 1MB 主线程栈耗尽 -> EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE at STACK GUARD。
//   __DATA,__interpose 生效后，dlsym(RTLD_NEXT) 解析同名符号会被 interpose 影响，
//   拿回 replacement 本身，这是坑的根源。
//
// v2 的解法：原函数一律走 syscall() 直通。系统调用不经过符号绑定表，
//   不会被 interpose 改写，结构上不可能再递归。
//   read=3 write=4 sendto=133 recvfrom=134 writev=121（XNU arm64 BSD 号）
#import <Foundation/Foundation.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/syscall.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

// XNU arm64 BSD 系统调用号兜底（SDK 未定义时也能编过）
#ifndef SYS_read
#define SYS_read     3
#endif
#ifndef SYS_write
#define SYS_write    4
#endif
#ifndef SYS_writev
#define SYS_writev   121
#endif
#ifndef SYS_sendto
#define SYS_sendto   133
#endif
#ifndef SYS_recvfrom
#define SYS_recvfrom 134
#endif

#define HEAD_BYTES 64
// 整帧落盘后体积会涨很多（一帧 40KB → 十六进制 120KB），48MB 撑不到两分钟。
// 抬到 256MB：按 4Mbps 实测码率算，够录六分钟以上；手机存储也扛得住。
#define MAX_BYTES  (256u * 1024u * 1024u)

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static FILE *gFile = NULL;
static unsigned long gWritten = 0;
static struct timespec gStart;
static char gPath[512];
static __thread int gInRecord = 0;
static volatile int gHttpStarted = 0;

// ── 直通层：syscall 绕过 libc 封装 ──
static inline ssize_t raw_read(int fd, void *b, size_t n) {
    return (ssize_t)syscall(SYS_read, fd, b, n);
}
static inline ssize_t raw_write(int fd, const void *b, size_t n) {
    return (ssize_t)syscall(SYS_write, fd, b, n);
}
static inline ssize_t raw_sendto(int fd, const void *b, size_t n, int f,
                                 const struct sockaddr *a, socklen_t al) {
    return (ssize_t)syscall(SYS_sendto, fd, b, n, f, a, (int)al);
}
static inline ssize_t raw_recvfrom(int fd, void *b, size_t n, int f,
                                   struct sockaddr *a, socklen_t *al) {
    return (ssize_t)syscall(SYS_recvfrom, fd, b, n, f, a, (int *)al);
}
static inline ssize_t raw_writev(int fd, const struct iovec *v, int c) {
    return (ssize_t)syscall(SYS_writev, fd, v, c);
}

static double nowMs(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (t.tv_sec - gStart.tv_sec) * 1000.0 + (t.tv_nsec - gStart.tv_nsec) / 1e6;
}

static int isSocket(int fd) {
    int type = 0; socklen_t l = sizeof(type);
    return getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &l) == 0;
}

static void endpoints(int fd, char *out, size_t n) {
    struct sockaddr_in6 p6; socklen_t l6 = sizeof(p6);
    struct sockaddr_in  p4; socklen_t l4 = sizeof(p4);
    char peer[64] = "?"; char local[64] = "?";
    if (getpeername(fd, (struct sockaddr *)&p6, &l6) == 0 && p6.sin6_family == AF_INET6) {
        char ip[INET6_ADDRSTRLEN] = "?";
        inet_ntop(AF_INET6, &p6.sin6_addr, ip, sizeof(ip));
        snprintf(peer, sizeof(peer), "%s:%u", ip, ntohs(p6.sin6_port));
    } else {
        l4 = sizeof(p4);
        if (getpeername(fd, (struct sockaddr *)&p4, &l4) == 0) {
            char ip[INET_ADDRSTRLEN] = "?";
            inet_ntop(AF_INET, &p4.sin_addr, ip, sizeof(ip));
            snprintf(peer, sizeof(peer), "%s:%u", ip, ntohs(p4.sin_port));
        }
    }
    l4 = sizeof(p4);
    if (getsockname(fd, (struct sockaddr *)&p4, &l4) == 0) {
        snprintf(local, sizeof(local), "%u", ntohs(p4.sin_port));
    }
    snprintf(out, n, "%s>%s", local, peer);
}

static void record(char dir, int fd, const void *buf, ssize_t len) {
    if (len <= 0 || !buf) return;
    if (gInRecord) return;                 // 写日志自己触发的 write/read，直接放过
    if (!isSocket(fd)) return;
    char ep[160]; endpoints(fd, ep, sizeof(ep));
    if (strncmp(ep, "9799>", 5) == 0) return;   // 别把导出通道自己记进去

    // 只把「手机→车机、10710 视频口」的包整帧落盘，其余仍只留前 64 字节。
    // 抓包行里 10710 是本地端口（手机 listen 10710，车机来连），所以前缀判定是 "10710>";
    // 再加 dir=='S'，避免把车机那 8 字节的 0x0072 请求也整条存进来。
    int videoFull = (dir == 'S') && (strncmp(ep, "10710>", 6) == 0);
    const unsigned char *p = (const unsigned char *)buf;
    size_t cap = videoFull ? (size_t)len : (size_t)HEAD_BYTES;
    if (cap > 131072) cap = 131072;          // 单包上限 128KB，防异常长度把内存吃穿
    size_t head = (size_t)len < cap ? (size_t)len : cap;
    size_t hcap = head * 3 + 4;
    char *hex = (char *)malloc(hcap);
    if (!hex) return;
    size_t k = 0;
    // 查表代替 snprintf：整帧落盘后一帧四万字节，逐字节调 snprintf 会拖慢宿主，
    // 推流一卡就漏帧，抓到的反而不是真实节奏。
    static const char HEX[] = "0123456789ABCDEF";
    for (size_t i = 0; i < head; i++) {
        unsigned char b = p[i];
        hex[k++] = HEX[b >> 4];
        hex[k++] = HEX[b & 0x0F];
        hex[k++] = ' ';
    }
    hex[k] = 0;

    gInRecord = 1;
    pthread_mutex_lock(&gLock);
    if (!gFile) {
        const char *home = getenv("HOME");
        if (home) {
            snprintf(gPath, sizeof(gPath), "%s/Documents/sniff.txt", home);
            gFile = fopen(gPath, "a");
            if (!gFile) {   // Documents 不可写就退回 tmp
                snprintf(gPath, sizeof(gPath), "%s/tmp/sniff.txt", home);
                gFile = fopen(gPath, "a");
            }
        }
        if (!gFile) {
            snprintf(gPath, sizeof(gPath), "/tmp/sniff.txt");
            gFile = fopen(gPath, "a");
        }
        if (gFile) {
            time_t now = time(NULL);
            fprintf(gFile, "# 驾驶伴侣抓包 v2 start=%ld\n", (long)now);
            fflush(gFile);
        }
    }
    if (gFile && gWritten < MAX_BYTES) {
        int n = fprintf(gFile, "%.1f %c %s len=%ld %s\n", nowMs(), dir, ep, (long)len, hex);
        if (n > 0) gWritten += (unsigned long)n;
        fflush(gFile);
    }
    free(hex);
    pthread_mutex_unlock(&gLock);
    gInRecord = 0;
}

// ── HTTP：Safari 打开 http://127.0.0.1:9799/ 直接下载 ──
static void *httpLoop(void *arg) {
    // socket/bind/listen/accept 没被 hook，直接调 libc 即可；
    // 只有 read/write/send/recv 才必须走 syscall。
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) return NULL;
    int on = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_ANY); a.sin_port = htons(9799);
    if (bind(srv, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(srv, 8) < 0) { close(srv); return NULL; }
    for (;;) {
        int c = accept(srv, NULL, NULL);
        if (c < 0) continue;
        char req[1024];
        raw_read(c, req, sizeof(req) - 1);   // 只丢弃请求头
        pthread_mutex_lock(&gLock);
        long total = 0;
        FILE *f = gPath[0] ? fopen(gPath, "r") : NULL;
        if (f) {
            fseek(f, 0, SEEK_END); total = ftell(f); fseek(f, 0, SEEK_SET);
        }
        pthread_mutex_unlock(&gLock);
        char hdr[256];
        int hl = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
            "Content-Disposition: attachment; filename=sniff.txt\r\nContent-Length: %ld\r\n"
            "Connection: close\r\n\r\n", total);
        raw_write(c, hdr, (size_t)hl);
        // 分块发，别整体 malloc：整帧落盘后文件能到几百 MB，
        // 一次性吃进内存会被系统杀掉，而且旧代码超过 64MB 就发空。
        if (f) {
            static char buf[65536];
            size_t rd;
            while ((rd = fread(buf, 1, sizeof(buf), f)) > 0) {
                size_t off = 0;
                while (off < rd) {
                    ssize_t w = raw_write(c, buf + off, rd - off);
                    if (w <= 0) break;          // 对端断开就别再空转
                    off += (size_t)w;
                }
                if (off < rd) break;
            }
            fclose(f);
        }
        close(c);
    }
    return NULL;
}

__attribute__((constructor)) static void sniffInit(void) {
    clock_gettime(CLOCK_MONOTONIC, &gStart);
    if (__sync_bool_compare_and_swap(&gHttpStarted, 0, 1)) {
        pthread_t t;
        if (pthread_create(&t, NULL, httpLoop, NULL) == 0) pthread_detach(t);
    }
}

// ── interpose：只换地址，不再 dlsym ──
#define REPLACE(fn, rep) \
    __attribute__((used)) static struct { const void *r; const void *o; } \
    _interpose_##fn __attribute__((section("__DATA,__interpose"))) = \
    { (const void *)(unsigned long)&rep, (const void *)(unsigned long)&fn };

static ssize_t my_send(int fd, const void *b, size_t n, int f) {
    ssize_t r = raw_sendto(fd, b, n, f, NULL, 0);
    record('S', fd, b, r); return r;
}
static ssize_t my_sendto(int fd, const void *b, size_t n, int f,
                         const struct sockaddr *a, socklen_t al) {
    ssize_t r = raw_sendto(fd, b, n, f, a, al);
    record('S', fd, b, r); return r;
}
static ssize_t my_recv(int fd, void *b, size_t n, int f) {
    ssize_t r = raw_recvfrom(fd, b, n, f, NULL, NULL);
    record('R', fd, b, r); return r;
}
static ssize_t my_recvfrom(int fd, void *b, size_t n, int f,
                           struct sockaddr *a, socklen_t *al) {
    ssize_t r = raw_recvfrom(fd, b, n, f, a, al);
    record('R', fd, b, r); return r;
}
static ssize_t my_write(int fd, const void *b, size_t n) {
    ssize_t r = raw_write(fd, b, n);
    record('S', fd, b, r); return r;
}
static ssize_t my_read(int fd, void *b, size_t n) {
    ssize_t r = raw_read(fd, b, n);
    record('R', fd, b, r); return r;
}
static ssize_t my_writev(int fd, const struct iovec *v, int c) {
    ssize_t r = raw_writev(fd, v, c);
    if (r > 0 && v && c > 0) {
        size_t first = v[0].iov_len < (size_t)r ? v[0].iov_len : (size_t)r;
        record('S', fd, v[0].iov_base, (ssize_t)first);
    }
    return r;
}

REPLACE(send, my_send)
REPLACE(sendto, my_sendto)
REPLACE(recv, my_recv)
REPLACE(recvfrom, my_recvfrom)
REPLACE(write, my_write)
REPLACE(read, my_read)
REPLACE(writev, my_writev)
