// libYLsniff.dylib —— 驾驶伴侣 13.4.0 抓包器（纯 C）
// 关键修正：不用 dlsym(RTLD_NEXT) 取原函数（iOS 16 dyld4 会返回 interpose 后的自己，
// 导致 my_read 自递归栈溢出 SIGBUS）。改为直接解析 libsystem_kernel 的 Mach-O 符号表拿真地址。
// 另加自指保险：万一解析失败，检测到自指就直接返回 -1，宁可读失败也不让进程崩。

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <pthread.h>
#include <time.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

static ssize_t (*p_read)(int, void *, size_t) = NULL;
static ssize_t (*p_write)(int, const void *, size_t) = NULL;

static __thread int t_in = 0;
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

// ---------- Mach-O 符号解析 ----------
static void *sym_from_image(const char *needle, const char *name) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *img = _dyld_get_image_name(i);
        if (!img || !strstr(img, needle)) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const uint8_t *base = (const uint8_t *)mh;
        const struct load_command *lc = (const struct load_command *)(base + sizeof(struct mach_header_64));
        for (uint32_t c = 0; c < mh->ncmds; c++) {
            if (lc->cmd == LC_SYMTAB) {
                const struct symtab_command *st = (const struct symtab_command *)lc;
                if (st->nsyms && st->symoff && st->stroff) {
                    const struct nlist_64 *nl = (const struct nlist_64 *)(base + st->symoff);
                    const char *str = (const char *)(base + st->stroff);
                    for (uint32_t k = 0; k < st->nsyms; k++) {
                        uint32_t ni = nl[k].n_un.n_strx;
                        if (!ni) continue;
                        const char *s = str + ni;
                        if (s[0] == '_' && strcmp(s + 1, name) == 0 && nl[k].n_value)
                            return (void *)(uintptr_t)(nl[k].n_value + slide);
                    }
                }
            }
            lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
        }
    }
    return NULL;
}

static void *resolve(const char *name) {
    static const char *libs[] = {
        "libsystem_kernel", "libsystem_c", "libSystem", "libsystem_pthread", NULL
    };
    for (int i = 0; libs[i]; i++) {
        void *p = sym_from_image(libs[i], name);
        if (p) return p;
    }
    return NULL;
}

// ---------- 落盘 ----------
static ssize_t raw_write(int fd, const void *b, size_t n) {
    if (!p_write) return -1;
    return p_write(fd, b, n);
}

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

// ---------- 被拦截的入口 ----------
static ssize_t my_read(int fd, void *buf, size_t n) {
    if (!p_read || (void *)p_read == (void *)my_read) return -1;
    ssize_t r = p_read(fd, buf, n);
    if (r > 0) { record(fd, 0, buf, (size_t)r); start_beat(); }
    return r;
}

static ssize_t my_write(int fd, const void *buf, size_t n) {
    if (!p_write || (void *)p_write == (void *)my_write) return -1;
    record(fd, 1, buf, n);
    start_beat();
    return p_write(fd, buf, n);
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
    p_read = (ssize_t (*)(int, void *, size_t))resolve("read");
    p_write = (ssize_t (*)(int, const void *, size_t))resolve("write");

    ensure_out();

    if (g_out >= 0) {
        char b[320];
        int k = snprintf(b, sizeof(b),
                         "===== libYLsniff 启动 pid=%d dir=%d read=%p write=%p selfr=%d selfw=%d =====\n",
                         (int)getpid(), g_dir_ok, (void *)p_read, (void *)p_write,
                         (void *)p_read == (void *)my_read, (void *)p_write == (void *)my_write);
        if (k > 0) emit(b, (size_t)k);
    }
}
