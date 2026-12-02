// 抓包件：注入到「驾驶伴侣」，只记录不改行为。
// 拦 libsystem 的 send/recv/write/read/sendto/recvfrom/writev，
// 只记 socket fd（getsockopt SO_TYPE 判定），每条：时间 + 方向 + 端口 + 长度 + 前 64 字节。
// 日志落到沙盒 tmp/sniff.txt，同时起 9799 端口的 HTTP 让手机 Safari 直接下载。
//
// 两个必须小心的点：
// 1) __interpose 之后本镜像内再调同名函数会递归 → 一律走 dlsym(RTLD_NEXT) 拿到的原函数。
// 2) 写日志本身会落到 write → 又进 record → 持锁递归死锁 → 用线程局部重入标志挡掉。
#import <Foundation/Foundation.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <dlfcn.h>

#define HEAD_BYTES 64
#define MAX_BYTES  (48u * 1024u * 1024u)

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static FILE *gFile = NULL;
static unsigned long gWritten = 0;
static struct timespec gStart;
static char gPath[512];
static __thread int gInRecord = 0;

typedef ssize_t (*send_t)(int, const void *, size_t, int);
typedef ssize_t (*sendto_t)(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
typedef ssize_t (*recv_t)(int, void *, size_t, int);
typedef ssize_t (*recvfrom_t)(int, void *, size_t, int, struct sockaddr *, socklen_t *);
typedef ssize_t (*write_t)(int, const void *, size_t);
typedef ssize_t (*read_t)(int, void *, size_t);
typedef ssize_t (*writev_t)(int, const struct iovec *, int);

static send_t     o_send;
static sendto_t   o_sendto;
static recv_t     o_recv;
static recvfrom_t o_recvfrom;
static write_t    o_write;
static read_t     o_read;
static writev_t   o_writev;

// 原函数懒加载：constructor 之前若已有调用也不会崩
#define ORIG(name, type) \
    static inline type orig_##name(void) { \
        if (!o_##name) o_##name = (type)dlsym(RTLD_NEXT, #name); \
        return o_##name; \
    }
ORIG(send, send_t)
ORIG(sendto, sendto_t)
ORIG(recv, recv_t)
ORIG(recvfrom, recvfrom_t)
ORIG(write, write_t)
ORIG(read, read_t)
ORIG(writev, writev_t)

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
    char peer[64] = "?";
    char local[64] = "?";
    if (getpeername(fd, (struct sockaddr *)&p6, &l6) == 0 && p6.sin6_family == AF_INET6) {
        char ip[INET6_ADDRSTRLEN] = "?";
        inet_ntop(AF_INET6, &p6.sin6_addr, ip, sizeof(ip));
        snprintf(peer, sizeof(peer), "%s:%u", ip, ntohs(p6.sin6_port));
    } else if (getpeername(fd, (struct sockaddr *)&p4, &l4) == 0) {
        char ip[INET_ADDRSTRLEN] = "?";
        inet_ntop(AF_INET, &p4.sin_addr, ip, sizeof(ip));
        snprintf(peer, sizeof(peer), "%s:%u", ip, ntohs(p4.sin_port));
    }
    l4 = sizeof(p4);
    if (getsockname(fd, (struct sockaddr *)&p4, &l4) == 0) {
        snprintf(local, sizeof(local), "%u", ntohs(p4.sin_port));
    }
    snprintf(out, n, "%s->%s", local, peer);
}

static void record(char dir, int fd, const void *buf, ssize_t len) {
    if (len <= 0 || !buf) return;
    if (gInRecord) return;                 // 写日志自己触发的 write/read，直接放过
    if (!isSocket(fd)) return;
    char ep[128]; endpoints(fd, ep, sizeof(ep));
    if (strstr(ep, ":9799")) return;      // 别把导出通道自己记进去

    const unsigned char *p = (const unsigned char *)buf;
    size_t head = (size_t)len < HEAD_BYTES ? (size_t)len : HEAD_BYTES;
    char hex[HEAD_BYTES * 3 + 4]; size_t k = 0;
    for (size_t i = 0; i < head; i++) k += snprintf(hex + k, sizeof(hex) - k, "%02X ", p[i]);
    hex[k] = 0;

    gInRecord = 1;
    pthread_mutex_lock(&gLock);
    if (!gFile) {
        const char *home = getenv("HOME");
        snprintf(gPath, sizeof(gPath), "%s/tmp/sniff.txt", home ? home : "/tmp");
        gFile = fopen(gPath, "a");
        if (gFile) {
            time_t now = time(NULL);
            fprintf(gFile, "# 驾驶伴侣抓包 %s", ctime(&now));
            fflush(gFile);
        }
    }
    if (gFile && gWritten < MAX_BYTES) {
        int n = fprintf(gFile, "%.1f %c %s len=%ld %s\n", nowMs(), dir, ep, (long)len, hex);
        if (n > 0) gWritten += (unsigned long)n;
        fflush(gFile);
    }
    pthread_mutex_unlock(&gLock);
    gInRecord = 0;
}

// ── HTTP：Safari 打开 http://手机IP:9799/ 直接下载 ──
static void *httpLoop(void *arg) {
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) return NULL;
    int on = 1; setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_ANY); a.sin_port = htons(9799);
    if (bind(srv, (struct sockaddr *)&a, sizeof(a)) < 0 || listen(srv, 8) < 0) { close(srv); return NULL; }
    for (;;) {
        int c = accept(srv, NULL, NULL);
        if (c < 0) continue;
        char req[1024]; recv(c, req, sizeof(req) - 1, 0);
        pthread_mutex_lock(&gLock);
        long total = 0; char *body = NULL;
        FILE *f = gPath[0] ? fopen(gPath, "r") : NULL;
        if (f) {
            fseek(f, 0, SEEK_END); total = ftell(f); fseek(f, 0, SEEK_SET);
            if (total > 0 && total < 64 * 1024 * 1024) {
                body = malloc((size_t)total);
                if (body) { size_t rd = fread(body, 1, (size_t)total, f); total = (long)rd; }
            }
            fclose(f);
        }
        pthread_mutex_unlock(&gLock);
        char hdr[256];
        int hl = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
            "Content-Disposition: attachment; filename=sniff.txt\r\nContent-Length: %ld\r\n"
            "Connection: close\r\n\r\n", total);
        write(c, hdr, (size_t)hl);
        if (body) { write(c, body, (size_t)total); free(body); }
        close(c);
    }
    return NULL;
}

__attribute__((constructor)) static void sniffInit(void) {
    clock_gettime(CLOCK_MONOTONIC, &gStart);
    pthread_t t; pthread_create(&t, NULL, httpLoop, NULL);
}

// ── interpose ──
#define REPLACE(fn, rep) \
    __attribute__((used)) static struct { const void *r; const void *o; } \
    _interpose_##fn __attribute__((section("__DATA,__interpose"))) = \
    { (const void *)(unsigned long)&rep, (const void *)(unsigned long)&fn };

static ssize_t my_send(int fd, const void *b, size_t n, int f) {
    send_t fn = orig_send(); ssize_t r = fn ? fn(fd, b, n, f) : -1;
    record('S', fd, b, r); return r;
}
static ssize_t my_sendto(int fd, const void *b, size_t n, int f,
                         const struct sockaddr *a, socklen_t al) {
    sendto_t fn = orig_sendto(); ssize_t r = fn ? fn(fd, b, n, f, a, al) : -1;
    record('S', fd, b, r); return r;
}
static ssize_t my_recv(int fd, void *b, size_t n, int f) {
    recv_t fn = orig_recv(); ssize_t r = fn ? fn(fd, b, n, f) : -1;
    record('R', fd, b, r); return r;
}
static ssize_t my_recvfrom(int fd, void *b, size_t n, int f,
                           struct sockaddr *a, socklen_t *al) {
    recvfrom_t fn = orig_recvfrom(); ssize_t r = fn ? fn(fd, b, n, f, a, al) : -1;
    record('R', fd, b, r); return r;
}
static ssize_t my_write(int fd, const void *b, size_t n) {
    write_t fn = orig_write(); ssize_t r = fn ? fn(fd, b, n) : -1;
    record('S', fd, b, r); return r;
}
static ssize_t my_read(int fd, void *b, size_t n) {
    read_t fn = orig_read(); ssize_t r = fn ? fn(fd, b, n) : -1;
    record('R', fd, b, r); return r;
}
static ssize_t my_writev(int fd, const struct iovec *v, int c) {
    writev_t fn = orig_writev(); ssize_t r = fn ? fn(fd, v, c) : -1;
    // 返回值是总字节数，可能大于第一段：只按第一段实际长度记，避免越界读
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
