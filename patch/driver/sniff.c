// libYLsniff.dylib v4 —— 驾驶伴侣抓包器
// 前两版失败的教训：
//   v2: dlsym(RTLD_NEXT,"read") 在 iOS16 dyld4 上返回 interpose 后的自己 -> 自递归栈溢出
//   v3: 手动解析 shared cache 的 LC_SYMTAB，symoff 是相对缓存起点的，base+symoff 越界 -> SIGSEGV
// v4: 彻底不解析符号、不调 dlsym。原函数直接用 svc #0x80 发系统调用实现（read=3, write=4）。
//     constructor 里只做 mkdir/open/write 三件事，没有任何指针运算。

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>
#include <time.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#if defined(__arm64__) || defined(__aarch64__)
#define YL_HAVE_SVC 1
#else
#define YL_HAVE_SVC 0
#endif

static __thread int t_in = 0;
static int g_out = -1;
static unsigned long long g_bytes = 0, g_lines = 0, g_vid = 0, g_watch = 0;
static int g_dir_ok = 0;
static int g_beat_started = 0;
static int g_svc_ok = 0;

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

// ---------- 裸系统调用 ----------
#if YL_HAVE_SVC
static inline long yl_svc3(long nr, long a, long b, long c) {
    register long x0 __asm__("x0") = a;
    register long x1 __asm__("x1") = b;
    register long x2 __asm__("x2") = c;
    register long x16 __asm__("x16") = nr;
    long failed;
    __asm__ volatile(
        "svc #0x80\n\t"
        "cset %w0, cs"
        : "=r"(failed), "+r"(x0)
        : "r"(x1), "r"(x2), "r"(x16)
        : "memory", "cc");
    if (failed) {
        errno = (int)x0;
        return -1;
    }
    return x0;
}
#endif

static ssize_t raw_read(int fd, void *buf, size_t n) {
#if YL_HAVE_SVC
    return (ssize_t)yl_svc3(3, fd, (long)buf, (long)n);
#else
    (void)fd; (void)buf; (void)n;
    return -1;
#endif
}

static ssize_t raw_write(int fd, const void *buf, size_t n) {
#if YL_HAVE_SVC
    return (ssize_t)yl_svc3(4, fd, (long)buf, (long)n);
#else
    (void)fd; (void)buf; (void)n;
    return -1;
#endif
}

// ---------- 落盘 ----------
static int try_dir(const char *d, int idx) {
    mkdir(d, 0755);
    char p[512];
    snprintf(p, sizeof(p), "%s/driver_raw.txt", d);
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) { g_out = fd; g_dir_ok = idx; return 1; }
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
        int k = snprintf(b, sizeof(b), "OPEN fd=%d %d>%d\n", fd, lp, rp);
        if (k > 0) emit(b, (size_t)k);
    } else {
        g_state[fd] = 2;
    }
}

static void record(int fd, int dir, const void *buf, size_t len) {
    if (len == 0 || t_in) return;
    if (fd < 0 || fd >= FDMAX || buf == NULL) return;
    if (!g_state[fd]) probe(fd);
    if (g_state[fd] != 1) return;
    if (g_bytes > (192ull << 20)) return;

    t_in = 1;

    int lp = g_lp[fd], rp = g_rp[fd];
    size_t show = len;
    if (lp == 10710 || rp == 10710) {
        g_vid++;
        if (g_vid > 5) show = len < 96 ? len : 96;
    }
    if (show > 8192) show = 8192;

    char pre[160];
    int k = snprintf(pre, sizeof(pre), "+%llu %d>%d %s n=%zu ",
                     (unsigned long long)(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000ULL),
                     lp, rp, dir ? "TX" : "RX", len);
    if (k < 0) k = 0;
    if (k > (int)sizeof(pre) - 1) k = (int)sizeof(pre) - 1;

    char *line = (char *)malloc(show * 2 + 256);
    if (line) {
        memcpy(line, pre, (size_t)k);
        static const char H[] = "0123456789ABCDEF";
        const unsigned char *b = (const unsigned char *)buf;
        char *w = line + k;
        for (size_t i = 0; i < show; i++) {
            *w++ = H[b[i] >> 4];
            *w++ = H[b[i] & 0x0F];
        }
        if (show < len) { memcpy(w, "...", 3); w += 3; }
        *w++ = '\n';
        emit(line, (size_t)(w - line));
        g_bytes += len;
        g_lines++;
        free(line);
    }

    t_in = 0;
}

static void *beat(void *arg) {
    (void)arg;
    for (;;) {
        sleep(5);
        if (g_out < 0) continue;
        if (t_in == 0) {
            t_in = 1;
            char b[200];
            int k = snprintf(b, sizeof(b), "BEAT watch=%llu lines=%llu bytes=%llu dir=%d\n",
                             g_watch, g_lines, g_bytes, g_dir_ok);
            if (k > 0) emit(b, (size_t)k);
            t_in = 0;
        }
    }
    return NULL;
}

static void start_beat(void) {
    if (g_beat_started) return;
    g_beat_started = 1;
    pthread_t t;
    if (pthread_create(&t, NULL, beat, NULL) == 0) pthread_detach(t);
}

// ---------- 拦截入口 ----------
static ssize_t my_read(int fd, void *buf, size_t n) {
    ssize_t r = raw_read(fd, buf, n);
    if (r > 0) { record(fd, 0, buf, (size_t)r); start_beat(); }
    return r;
}

static ssize_t my_write(int fd, const void *buf, size_t n) {
    record(fd, 1, buf, n);
    start_beat();
    return raw_write(fd, buf, n);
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

__attribute__((constructor))
static void yl_init(void) {
    g_svc_ok = YL_HAVE_SVC;
    ensure_out();
    if (g_out >= 0) {
        char b[256];
        int k = snprintf(b, sizeof(b),
                         "===== libYLsniff v4 启动 pid=%d dir=%d mode=%s =====\n",
                         (int)getpid(), g_dir_ok, g_svc_ok ? "svc" : "no-svc");
        if (k > 0) emit(b, (size_t)k);
    }
}
