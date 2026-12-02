// libYLsniff.dylib —— 驾驶伴侣 13.4.0 专用裸 TCP 记录器（纯 C，不依赖 Foundation）
// 只读不改：拦截 read/write/recv/send/sendto/recvfrom/readv/writev，把亿连通道原始字节原样落盘。
// 构造期只用 POSIX，不触碰 ObjC 运行时；不调用 syscall()（iOS SDK 无 sys/syscall.h）。

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <pthread.h>
#include <dlfcn.h>
#include <time.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <arpa/inet.h>

static ssize_t (*o_read)(int, void *, size_t) = NULL;
static ssize_t (*o_write)(int, const void *, size_t) = NULL;
static ssize_t (*o_recv)(int, void *, size_t, int) = NULL;
static ssize_t (*o_send)(int, const void *, size_t, int) = NULL;
static ssize_t (*o_recvfrom)(int, void *, size_t, int, struct sockaddr *, socklen_t *) = NULL;
static ssize_t (*o_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t) = NULL;
static ssize_t (*o_readv)(int, const struct iovec *, int) = NULL;
static ssize_t (*o_writev)(int, const struct iovec *, int) = NULL;

static __thread int t_in = 0;
static int g_out = -1;
static unsigned long long g_bytes = 0, g_lines = 0, g_vid = 0, g_watch = 0;
static int g_dir_ok = 0;

#define FDMAX 1024
static signed char g_state[FDMAX];
static int g_lp[FDMAX], g_rp[FDMAX];

static int want(int p) {
    switch (p) {
        case 10710: case 10711:
        case 10810: case 10811:
        case 10920: case 10921: case 10922:
        case 10930:
            return 1;
        default:
            return 0;
    }
}

static ssize_t raw_write(int fd, const void *b, size_t n) {
    if (o_write) return o_write(fd, b, n);
    return -1;
}

static int try_dir(const char *d, int idx) {
    mkdir(d, 0755);
    char p[512];
    snprintf(p, sizeof(p), "%s/driver_raw.txt", d);
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        g_out = fd;
        g_dir_ok = idx;
        return 1;
    }
    return 0;
}

static void ensure_out(void) {
    if (g_out >= 0) return;
    if (try_dir("/var/mobile/Media/YLsniff", 1)) return;
    const char *h = getenv("HOME");
    if (h && *h) {
        char d[400];
        snprintf(d, sizeof(d), "%s/Documents/YLsniff", h);
        if (try_dir(d, 2)) return;
    }
    try_dir("/tmp", 3);
}

static void emit(const char *s, size_t n) {
    if (g_out < 0) return;
    raw_write(g_out, s, n);
}

static void probe(int fd) {
    if (fd < 0 || fd >= FDMAX) return;
    if (g_state[fd]) return;
    struct sockaddr_in a;
    socklen_t l = sizeof(a);
    int lp = -1, rp = -1;
    if (getsockname(fd, (struct sockaddr *)&a, &l) == 0 && a.sin_family == AF_INET)
        lp = ntohs(a.sin_port);
    l = sizeof(a);
    if (getpeername(fd, (struct sockaddr *)&a, &l) == 0 && a.sin_family == AF_INET)
        rp = ntohs(a.sin_port);
    g_lp[fd] = lp;
    g_rp[fd] = rp;
    if (want(lp) || want(rp)) {
        g_state[fd] = 1;
        g_watch++;
        char b[128];
        int n = snprintf(b, sizeof(b), "OPEN fd=%d %d>%d\n", fd, lp, rp);
        if (n > 0) emit(b, (size_t)n);
    } else {
        g_state[fd] = 2;
    }
}

static void record(int fd, int dir, const void *buf, size_t len) {
    if (len == 0 || t_in) return;
    if (fd < 0 || fd >= FDMAX || buf == NULL) return;
    if (!g_state[fd]) probe(fd);
    if (g_state[fd] != 1) return;
    if (g_bytes > (128ull << 20)) return;

    t_in = 1;

    int lp = g_lp[fd], rp = g_rp[fd];
    size_t show = len;
    if (lp == 10710 || rp == 10710) {
        g_vid++;
        if (g_vid > 5) show = len < 64 ? len : 64;
    }
    if (show > 4096) show = 4096;

    char pre[128];
    int n = snprintf(pre, sizeof(pre), "+%llu %d>%d %s n=%zu ",
                     (unsigned long long)(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000ULL),
                     lp, rp, dir ? "TX" : "RX", len);
    if (n < 0) n = 0;
    if (n > (int)sizeof(pre) - 1) n = (int)sizeof(pre) - 1;

    char *line = (char *)malloc(show * 2 + 200);
    if (line) {
        memcpy(line, pre, (size_t)n);
        static const char H[] = "0123456789ABCDEF";
        const unsigned char *b = (const unsigned char *)buf;
        char *w = line + n;
        for (size_t i = 0; i < show; i++) {
            *w++ = H[b[i] >> 4];
            *w++ = H[b[i] & 0x0F];
        }
        if (show < len) {
            memcpy(w, "...", 3);
            w += 3;
        }
        *w++ = '\n';
        emit(line, (size_t)(w - line));
        g_bytes += len;
        g_lines++;
        free(line);
    }

    t_in = 0;
}

static ssize_t my_read(int fd, void *buf, size_t n) {
    if (!o_read) return -1;
    ssize_t r = o_read(fd, buf, n);
    if (r > 0) record(fd, 0, buf, (size_t)r);
    return r;
}

static ssize_t my_write(int fd, const void *buf, size_t n) {
    record(fd, 1, buf, n);
    if (!o_write) return -1;
    return o_write(fd, buf, n);
}

static ssize_t my_recv(int fd, void *buf, size_t n, int fl) {
    ssize_t r;
    if (o_recv) r = o_recv(fd, buf, n, fl);
    else if (o_read) r = o_read(fd, buf, n);
    else return -1;
    if (r > 0) record(fd, 0, buf, (size_t)r);
    return r;
}

static ssize_t my_send(int fd, const void *buf, size_t n, int fl) {
    record(fd, 1, buf, n);
    if (o_send) return o_send(fd, buf, n, fl);
    if (o_write) return o_write(fd, buf, n);
    return -1;
}

static ssize_t my_recvfrom(int fd, void *buf, size_t n, int fl, struct sockaddr *a, socklen_t *al) {
    ssize_t r;
    if (o_recvfrom) r = o_recvfrom(fd, buf, n, fl, a, al);
    else if (o_recv) r = o_recv(fd, buf, n, fl);
    else if (o_read) r = o_read(fd, buf, n);
    else return -1;
    if (r > 0) record(fd, 0, buf, (size_t)r);
    return r;
}

static ssize_t my_sendto(int fd, const void *buf, size_t n, int fl, const struct sockaddr *a, socklen_t al) {
    record(fd, 1, buf, n);
    if (o_sendto) return o_sendto(fd, buf, n, fl, a, al);
    if (o_send) return o_send(fd, buf, n, fl);
    if (o_write) return o_write(fd, buf, n);
    return -1;
}

static ssize_t my_readv(int fd, const struct iovec *iov, int cnt) {
    if (!o_readv) return -1;
    ssize_t r = o_readv(fd, iov, cnt);
    if (r > 0) {
        ssize_t left = r;
        for (int i = 0; i < cnt && left > 0; i++) {
            size_t c = (size_t)left < iov[i].iov_len ? (size_t)left : iov[i].iov_len;
            record(fd, 0, iov[i].iov_base, c);
            left -= (ssize_t)c;
        }
    }
    return r;
}

static ssize_t my_writev(int fd, const struct iovec *iov, int cnt) {
    for (int i = 0; i < cnt; i++) record(fd, 1, iov[i].iov_base, iov[i].iov_len);
    if (!o_writev) return -1;
    return o_writev(fd, iov, cnt);
}

#define YL_INTERPOSE(repl, orig)                                              \
    __attribute__((used)) static struct {                                     \
        const void *replacement;                                              \
        const void *replacee;                                                 \
    } _yl_ip_##orig __attribute__((section("__DATA,__interpose"))) = {        \
        (const void *)(uintptr_t) & repl, (const void *)(uintptr_t) & orig    \
    };

YL_INTERPOSE(my_read, read)
YL_INTERPOSE(my_write, write)
YL_INTERPOSE(my_recv, recv)
YL_INTERPOSE(my_send, send)
YL_INTERPOSE(my_recvfrom, recvfrom)
YL_INTERPOSE(my_sendto, sendto)
YL_INTERPOSE(my_readv, readv)
YL_INTERPOSE(my_writev, writev)

static void *beat(void *arg) {
    (void)arg;
    for (;;) {
        sleep(5);
        if (g_out < 0) continue;
        if (t_in == 0) {
            t_in = 1;
            char b[200];
            int n = snprintf(b, sizeof(b), "BEAT watch=%llu lines=%llu bytes=%llu dir=%d\n",
                             g_watch, g_lines, g_bytes, g_dir_ok);
            if (n > 0) emit(b, (size_t)n);
            t_in = 0;
        }
    }
    return NULL;
}

__attribute__((constructor))
static void yl_init(void) {
    o_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
    o_write = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
    o_recv = (ssize_t (*)(int, void *, size_t, int))dlsym(RTLD_NEXT, "recv");
    o_send = (ssize_t (*)(int, const void *, size_t, int))dlsym(RTLD_NEXT, "send");
    o_recvfrom = (ssize_t (*)(int, void *, size_t, int, struct sockaddr *, socklen_t *))dlsym(RTLD_NEXT, "recvfrom");
    o_sendto = (ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t))dlsym(RTLD_NEXT, "sendto");
    o_readv = (ssize_t (*)(int, const struct iovec *, int))dlsym(RTLD_NEXT, "readv");
    o_writev = (ssize_t (*)(int, const struct iovec *, int))dlsym(RTLD_NEXT, "writev");

    ensure_out();

    if (g_out >= 0) {
        char b[256];
        int n = snprintf(b, sizeof(b),
                         "===== libYLsniff 启动 pid=%d dir=%d r=%d w=%d rc=%d s=%d rf=%d st=%d rv=%d wv=%d =====\n",
                         (int)getpid(), g_dir_ok, o_read != NULL, o_write != NULL,
                         o_recv != NULL, o_send != NULL, o_recvfrom != NULL,
                         o_sendto != NULL, o_readv != NULL, o_writev != NULL);
        if (n > 0) emit(b, (size_t)n);
        pthread_t t;
        if (pthread_create(&t, NULL, beat, NULL) == 0) pthread_detach(t);
    }
}
