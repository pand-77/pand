// libYLsniff.dylib —— 驾驶伴侣 13.4.0 专用裸 TCP 记录器
// 只读不改：拦截 read/write/recv/send，把亿连通道上的原始字节原样落盘。
// 不参与任何业务逻辑，不改包、不改流程，保证宿主仍能正常连车机。

#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <sys/fcntl.h>
#import <sys/syscall.h>
#import <dlfcn.h>
#import <unistd.h>
#import <pthread.h>
#import <string.h>
#import <stdlib.h>
#import <stdint.h>
#import <time.h>

static ssize_t (*o_read)(int, void *, size_t) = NULL;
static ssize_t (*o_write)(int, const void *, size_t) = NULL;
static ssize_t (*o_recv)(int, void *, size_t, int) = NULL;
static ssize_t (*o_send)(int, const void *, size_t, int) = NULL;

static __thread int t_in = 0;
static int g_out = -1;
static uint64_t g_bytes = 0, g_lines = 0, g_vid = 0, g_watch = 0;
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
    return (ssize_t)syscall(SYS_write, fd, b, n);
}

static int try_dir(NSString *d, int idx) {
    [[NSFileManager defaultManager] createDirectoryAtPath:d
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSString *p = [d stringByAppendingPathComponent:@"driver_raw.txt"];
    int fd = open(p.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        g_out = fd;
        g_dir_ok = idx;
        return 1;
    }
    return 0;
}

static void ensure_out(void) {
    if (g_out >= 0) return;
    if (try_dir(@"/var/mobile/Media/YLsniff", 1)) return;
    NSString *home = NSHomeDirectory();
    if (home.length) {
        NSString *alt = [home stringByAppendingPathComponent:@"Documents/YLsniff"];
        if (try_dir(alt, 2)) return;
    }
    try_dir(NSTemporaryDirectory(), 3);
}

static void emit(const char *s, size_t n) {
    if (g_out < 0) return;
    raw_write(g_out, s, n);
}

static void probe(int fd, int from_read) {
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
        char buf[160];
        int n = snprintf(buf, sizeof(buf), "OPEN fd=%d %d>%d read=%d\n", fd, lp, rp, from_read);
        emit(buf, (size_t)n);
    } else {
        g_state[fd] = 2;
    }
}

static void record(int fd, int dir, const void *buf, size_t len) {
    if (len == 0 || t_in) return;
    if (fd < 0 || fd >= FDMAX) return;
    if (!g_state[fd]) probe(fd, dir == 0);
    if (g_state[fd] != 1) return;
    if (g_bytes > (128ull << 20)) return;

    t_in = 1;

    int lp = g_lp[fd], rp = g_rp[fd];
    size_t show = len;
    int isVid = (lp == 10710 || rp == 10710);
    if (isVid) {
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

    char *line = (char *)malloc(show * 2 + 160);
    if (line) {
        memcpy(line, pre, (size_t)n);
        static const char H[] = "0123456789ABCDEF";
        const uint8_t *b = (const uint8_t *)buf;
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
    ssize_t r = o_read ? o_read(fd, buf, n) : (ssize_t)syscall(SYS_read, fd, buf, n);
    if (r > 0) record(fd, 0, buf, (size_t)r);
    return r;
}

static ssize_t my_write(int fd, const void *buf, size_t n) {
    record(fd, 1, buf, n);
    return o_write ? o_write(fd, buf, n) : (ssize_t)syscall(SYS_write, fd, buf, n);
}

static ssize_t my_recv(int fd, void *buf, size_t n, int fl) {
    ssize_t r = o_recv ? o_recv(fd, buf, n, fl)
                       : (ssize_t)syscall(SYS_recvfrom, fd, buf, n, fl, NULL, NULL);
    if (r > 0) record(fd, 0, buf, (size_t)r);
    return r;
}

static ssize_t my_send(int fd, const void *buf, size_t n, int fl) {
    record(fd, 1, buf, n);
    return o_send ? o_send(fd, buf, n, fl)
                  : (ssize_t)syscall(SYS_sendto, fd, buf, n, fl, NULL, 0);
}

#define YL_INTERPOSE(repl, orig)                                                  \
    __attribute__((used)) static struct {                                         \
        const void *replacement;                                                  \
        const void *replacee;                                                     \
    } _yl_ip_##orig __attribute__((section("__DATA,__interpose"))) = {            \
        (const void *)(uintptr_t) & repl, (const void *)(uintptr_t) & orig        \
    };

YL_INTERPOSE(my_read, read)
YL_INTERPOSE(my_write, write)
YL_INTERPOSE(my_recv, recv)
YL_INTERPOSE(my_send, send)

static void *beat(void *arg) {
    (void)arg;
    for (;;) {
        sleep(5);
        if (g_out < 0) continue;
        char b[200];
        int n = snprintf(b, sizeof(b), "BEAT watch=%llu lines=%llu bytes=%llu dir=%d\n",
                         (unsigned long long)g_watch, (unsigned long long)g_lines,
                         (unsigned long long)g_bytes, g_dir_ok);
        if (t_in == 0) {
            t_in = 1;
            emit(b, (size_t)n);
            t_in = 0;
        }
    }
    return NULL;
}

__attribute__((constructor))
static void yl_init(void) {
    @autoreleasepool {
        o_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
        o_write = (ssize_t (*)(int, const void *, size_t))dlsym(RTLD_NEXT, "write");
        o_recv = (ssize_t (*)(int, void *, size_t, int))dlsym(RTLD_NEXT, "recv");
        o_send = (ssize_t (*)(int, const void *, size_t, int))dlsym(RTLD_NEXT, "send");

        ensure_out();

        if (g_out >= 0) {
            char b[256];
            int n = snprintf(b, sizeof(b),
                             "===== libYLsniff 启动 pid=%d dir=%d read=%d write=%d recv=%d send=%d =====\n",
                             getpid(), g_dir_ok, o_read != NULL, o_write != NULL,
                             o_recv != NULL, o_send != NULL);
            emit(b, (size_t)n);
            pthread_t t;
            pthread_create(&t, NULL, beat, NULL);
        }
    }
}
