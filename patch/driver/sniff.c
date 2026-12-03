// libYLsniff.dylib v5 —— 驾驶伴侣 13.4.0 亿连抓包器（纯 C，无汇编、无符号解析、无 dlsym）
//
// 失败史（都记在这里，别再来一次）：
//   v2: dlsym(RTLD_NEXT,"read") 在 iOS16 dyld4 下返回 interpose 后的 my_read -> 自递归栈溢出 SIGBUS
//   v3: 手解析 shared cache 的 LC_SYMTAB，symoff 是相对缓存文件起点的，base+symoff 越界 -> SIGSEGV
//   v4: 原函数用 syscall(3/4) 直调内核，构造器只做 mkdir/open/syscall-write，没有任何指针运算。
//   v5: v4 只 interpose 了 read/write，UDP 走 sendto/sendmsg 全抓不到（10922/10710 之外的发现包从此漏光）。
//       补 sendto/recvfrom/sendmsg/recvmsg 四入口，UDP 无条件全收，并把对端地址写进日志行。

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

// 不依赖 SDK 头对 syscall 的声明（可能与自写声明冲突），直接按符号名绑定：
// Mach-O 里 "syscall" 的符号名是 _syscall，所以用 __asm__ 标签，一次绑定、永不冲突。
#ifdef __APPLE__
extern int yl_raw_syscall(int, ...) __asm__("_syscall");
#define YL_NR_READ  3
#define YL_NR_WRITE 4
#else
#include <sys/syscall.h>
extern long yl_raw_syscall(long, ...) __asm__("syscall");
#define YL_NR_READ  SYS_read
#define YL_NR_WRITE SYS_write
#endif

#ifdef __APPLE__
#define YL_NOW_MS() (clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000ULL)
#else
static unsigned long long yl_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (unsigned long long)ts.tv_sec * 1000ULL + (unsigned long long)ts.tv_nsec / 1000000ULL;
}
#define YL_NOW_MS() yl_now_ms()
#endif

static int g_out = -1;
static unsigned long long g_bytes = 0, g_lines = 0, g_vid = 0, g_watch = 0;
static int g_dir_ok = 0;
static int g_beat_started = 0;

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

// ---------- 原函数：直调内核，绕开 interpose ----------
static ssize_t raw_read(int fd, void *buf, size_t n) {
    return (ssize_t)yl_raw_syscall((int)YL_NR_READ, fd, buf, n);
}

static ssize_t raw_write(int fd, const void *buf, size_t n) {
    return (ssize_t)yl_raw_syscall((int)YL_NR_WRITE, fd, buf, n);
}

// ---------- v5：补 UDP 四入口（sendto/recvfrom/sendmsg/recvmsg） ----------
#ifndef SYS_sendto
#define SYS_sendto   133
#endif
#ifndef SYS_recvfrom
#define SYS_recvfrom 134
#endif
#ifndef SYS_sendmsg
#define SYS_sendmsg  28
#endif
#ifndef SYS_recvmsg
#define SYS_recvmsg  27
#endif

static ssize_t raw_sendto(int fd, const void *b, size_t n, int f,
                          const struct sockaddr *a, socklen_t al) {
    return (ssize_t)yl_raw_syscall(SYS_sendto, fd, b, n, f, a, (int)al);
}

static ssize_t raw_recvfrom(int fd, void *b, size_t n, int f,
                            struct sockaddr *a, socklen_t *al) {
    return (ssize_t)yl_raw_syscall(SYS_recvfrom, fd, b, n, f, a, (int *)al);
}

static int is_dgram(int fd) {
    int t = 0;
    socklen_t l = sizeof(t);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &t, &l) != 0) return 0;
    return t == SOCK_DGRAM;
}

// 当前这条 UDP 包对端是谁，record 时拼进日志行
static __thread char t_dst[64];
static signed char g_udp[FDMAX];

static void fmt_peer(const struct sockaddr *a, socklen_t al, int out) {
    t_dst[0] = 0;
    if (!a || al < (socklen_t)sizeof(struct sockaddr_in) || a->sa_family != AF_INET) return;
    const struct sockaddr_in *s = (const struct sockaddr_in *)a;
    char ip[24];
    if (!inet_ntop(AF_INET, &s->sin_addr, ip, sizeof(ip))) return;
    snprintf(t_dst, sizeof(t_dst), out ? " ->%s:%u" : " <-%s:%u", ip, ntohs(s->sin_port));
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
    if (g_out < 0 || s == NULL || n == 0) return;
    size_t off = 0;
    while (off < n) {
        ssize_t w = raw_write(g_out, s + off, n - off);
        if (w > 0) { off += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        break;
    }
}

static void probe(int fd) {
    if (fd < 0 || fd >= FDMAX) return;
    if (g_state[fd]) return;
    struct sockaddr_in a;
    socklen_t l = sizeof(a);
    int lp = -1, rp = -1;
    memset(&a, 0, sizeof(a));
    if (getsockname(fd, (struct sockaddr *)&a, &l) == 0 && a.sin_family == AF_INET)
        lp = ntohs(a.sin_port);
    l = sizeof(a);
    memset(&a, 0, sizeof(a));
    if (getpeername(fd, (struct sockaddr *)&a, &l) == 0 && a.sin_family == AF_INET)
        rp = ntohs(a.sin_port);
    g_lp[fd] = lp;
    g_rp[fd] = rp;
    g_udp[fd] = (signed char)is_dgram(fd);
    if (g_udp[fd] || want(lp) || want(rp)) {
        g_state[fd] = 1;
        g_watch++;
        char b[128];
        int k = snprintf(b, sizeof(b), "OPEN fd=%d %d>%d%s\n", fd, lp, rp, g_udp[fd] ? " UDP" : "");
        if (k > 0) emit(b, (size_t)k);
    } else {
        g_state[fd] = 2;
    }
}

static void record(int fd, int dir, const void *buf, size_t len) {
    if (len == 0 || buf == NULL) return;
    if (fd < 0 || fd >= FDMAX) return;
    if (!g_state[fd]) probe(fd);
    if (g_state[fd] != 1) return;
    if (g_bytes > (192ull << 20)) return;

    int lp = g_lp[fd], rp = g_rp[fd];
    size_t show = len;
    if (lp == 10710 || rp == 10710) {
        g_vid++;
        if (g_vid > 5) show = len < 96 ? len : 96;   // 只留前 5 帧全文，之后留帧头
    }
    if (show > 65536) show = 65536;

    char pre[224];
    int k = snprintf(pre, sizeof(pre), "+%llu %d>%d %s%s%s n=%zu ",
                     (unsigned long long)YL_NOW_MS(),
                     lp, rp, g_udp[fd] ? "UDP " : "",
                     dir ? "TX" : "RX", g_udp[fd] ? t_dst : "", len);
    if (k < 0) k = 0;
    if (k > (int)sizeof(pre) - 1) k = (int)sizeof(pre) - 1;

    char *line = (char *)malloc(show * 2 + 256);
    if (!line) return;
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
    g_bytes += (unsigned long long)len;
    g_lines++;
    free(line);
}

static void *beat(void *arg) {
    (void)arg;
    for (;;) {
        sleep(5);
        if (g_out < 0) continue;
        char b[200];
        int k = snprintf(b, sizeof(b), "BEAT watch=%llu lines=%llu bytes=%llu dir=%d\n",
                         g_watch, g_lines, g_bytes, g_dir_ok);
        if (k > 0) emit(b, (size_t)k);
    }
    return NULL;
}

static void start_beat(void) {
    if (g_beat_started) return;
    pthread_t t;
    if (pthread_create(&t, NULL, beat, NULL) == 0) {
        g_beat_started = 1;
        pthread_detach(t);
    }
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

// ---------- v5：UDP 入口 ----------
static void record_iov(int fd, int dir, const struct msghdr *m) {
    if (!m) return;
    int c = (int)m->msg_iovlen;
    if (c > 8) c = 8;
    for (int i = 0; i < c; i++) {
        if (m->msg_iov[i].iov_base && m->msg_iov[i].iov_len)
            record(fd, dir, m->msg_iov[i].iov_base, m->msg_iov[i].iov_len);
    }
}

static ssize_t my_sendto(int fd, const void *b, size_t n, int f,
                         const struct sockaddr *a, socklen_t al) {
    fmt_peer(a, al, 1);
    ssize_t r = raw_sendto(fd, b, n, f, a, al);
    if (r > 0) { record(fd, 1, b, (size_t)r); start_beat(); }
    t_dst[0] = 0;
    return r;
}

static ssize_t my_recvfrom(int fd, void *b, size_t n, int f,
                           struct sockaddr *a, socklen_t *al) {
    ssize_t r = raw_recvfrom(fd, b, n, f, a, al);
    if (r > 0) {
        fmt_peer(a, (al && *al) ? *al : 0, 0);
        record(fd, 0, b, (size_t)r);
        start_beat();
        t_dst[0] = 0;
    }
    return r;
}

static ssize_t my_sendmsg(int fd, const struct msghdr *m, int f) {
    if (m && m->msg_name) fmt_peer((const struct sockaddr *)m->msg_name, m->msg_namelen, 1);
    ssize_t r = (ssize_t)yl_raw_syscall(SYS_sendmsg, fd, m, f);
    if (r > 0) { record_iov(fd, 1, m); start_beat(); }
    t_dst[0] = 0;
    return r;
}

static ssize_t my_recvmsg(int fd, struct msghdr *m, int f) {
    ssize_t r = (ssize_t)yl_raw_syscall(SYS_recvmsg, fd, m, f);
    if (r > 0) {
        if (m && m->msg_name) fmt_peer((const struct sockaddr *)m->msg_name, m->msg_namelen, 0);
        record_iov(fd, 0, m);
        start_beat();
        t_dst[0] = 0;
    }
    return r;
}

#ifdef YL_TEST
#define YL_INTERPOSE(repl, orig) static int _yl_ip_##orig = 0;
#else
#define YL_INTERPOSE(repl, orig)                                              \
    __attribute__((used)) static struct {                                     \
        const void *replacement;                                              \
        const void *replacee;                                                 \
    } _yl_ip_##orig __attribute__((section("__DATA,__interpose"))) = {        \
        (const void *)(uintptr_t) & repl, (const void *)(uintptr_t) & orig    \
    };
#endif

YL_INTERPOSE(my_read, read)
YL_INTERPOSE(my_write, write)
YL_INTERPOSE(my_sendto, sendto)
YL_INTERPOSE(my_recvfrom, recvfrom)
YL_INTERPOSE(my_sendmsg, sendmsg)
YL_INTERPOSE(my_recvmsg, recvmsg)

__attribute__((constructor))
static void yl_init(void) {
    ensure_out();
    if (g_out >= 0) {
        char b[256];
        int k = snprintf(b, sizeof(b),
                         "===== libYLsniff v5 启动 pid=%d dir=%d mode=syscall%d/%d udp=1 =====\n",
                         (int)getpid(), g_dir_ok, (int)YL_NR_READ, (int)YL_NR_WRITE);
        if (k > 0) emit(b, (size_t)k);
    }
}
