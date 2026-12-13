/* test_node0_hbm.c — node0(DDR) 进程: node0 + node16(HBM) 双段分配/写读校验/释放/重复分配
 * 运行环境: DSUB -rpn 1 + ppr:1:numa 保证绑在 node0
 * 块大小 = min(256MB, node16 MemTotal*0.1) — HBM 容量未知, 防整段吃满 OOM
 */
#define _GNU_SOURCE
#include "kpcommon.h"
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>

#define HBM_NODE  16
#define MAX_NODES 128
#define SPOT_N    1000

static int per[MAX_NODES];
static int nfail = 0;

static void pf(int ok, const char *fmt, ...)
{
    va_list ap;
    fputs(ok ? "[PASS] " : "[FAIL] ", stdout);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    putchar('\n');
    if (!ok) nfail++;
}

/* /sys/.../nodeN/meminfo 的 MemTotal(kB); 读不到 → -1 */
static long node_memtotal_kb(int node)
{
    char path[128], line[256], *p;
    long kb = -1;
    FILE *f;
    snprintf(path, sizeof path, "/sys/devices/system/node/node%d/meminfo", node);
    f = fopen(path, "r");
    if (!f) return -1;
    while (fgets(line, sizeof line, f))
        if ((p = strstr(line, "MemTotal:")) && sscanf(p, "MemTotal: %ld", &kb) == 1)
            break;
    fclose(f);
    return kb;
}

/* pattern: v[i] = i*base + off (A: 1.0/0.0, B: 2.0/1.0 — 整数值, double 精确表示) */
static void fill(double *v, size_t n, double base, double off)
{
    for (size_t i = 0; i < n; i++) v[i] = (double)i * base + off;
}
static size_t check(double *v, size_t n, double base, double off)
{
    size_t i, bad = 0;
    for (i = 0; i < n; i++)
        if (v[i] != (double)i * base + off) bad++;
    return bad;
}
static size_t memset_check(unsigned char *v, size_t bytes, unsigned char pat)
{
    memset(v, pat, bytes);
    size_t i, bad = 0;
    for (i = 0; i < bytes; i++)
        if (v[i] != pat) bad++;
    return bad;
}

int main(void)
{
    long psz = sysconf(_SC_PAGESIZE);
    if (psz <= 0) psz = 4096;
    long mkb = node_memtotal_kb(HBM_NODE);

    printf("kp_nnodes=%d psz=%ld node%d MemTotal=%ld kB\n",
           kp_nnodes(), psz, HBM_NODE, mkb);

    if (mkb <= 0) {
        pf(0, "read node%d meminfo MemTotal failed (mkb=%ld, %s)",
           HBM_NODE, mkb, mkb == 0 ? "MemTotal=0" : strerror(errno));
        printf("TEST_NODE0_HBM: FAIL\n");
        return 1;
    }

    size_t sz = (size_t)256 * 1024 * 1024;
    if ((size_t)mkb * 1024 / 10 < sz) sz = (size_t)mkb * 1024 / 10;
    sz &= ~((size_t)psz - 1);                      /* 页对齐, 探针页数确定 */
    if (sz == 0) {
        pf(0, "block size rounds to 0 (MemTotal=%ld kB)", mkb);
        printf("TEST_NODE0_HBM: FAIL\n");
        return 1;
    }
    printf("block sz=%zu MB (mix rounds use up to sz*4=%zu MB)\n",
           sz >> 20, (sz * 4) >> 20);

    size_t n = sz / sizeof(double);

    /* A1: 进程绑在 node0 */
    int cn = kp_node_of_cpu();
    pf(cn == 0, "A1 process on node0: kp_node_of_cpu=%d", cn);

    /* A2: node0 分配 + pattern A + 探针 100% node0 */
    errno = 0;
    double *a = kp_alloc_on_node(sz, 0);
    int e0 = errno;
    pf(a != NULL, "A2a alloc sz=%zu on node0 (errno=%d %s)",
       sz, e0, e0 ? strerror(e0) : "ok");
    if (a) {
        fill(a, n, 1.0, 0.0);
        int tot = kp_probe_locality(a, sz, per, MAX_NODES);
        pf(tot > 0 && per[0] == tot,
           "A2b node0 locality 100%%: total=%d on0=%d on16=%d",
           tot, per[0], per[HBM_NODE]);
    }

    /* A3: node16(HBM) 分配 + pattern B + 探针 100% node16 */
    errno = 0;
    double *b = kp_alloc_on_node(sz, HBM_NODE);
    int e16 = errno;
    pf(b != NULL, "A3a alloc sz=%zu on node%d (errno=%d %s)",
       sz, HBM_NODE, e16, e16 ? strerror(e16) : "ok");
    if (b) {
        fill(b, n, 2.0, 1.0);
        int tot = kp_probe_locality(b, sz, per, MAX_NODES);
        pf(tot > 0 && per[HBM_NODE] == tot,
           "A3b node%d locality 100%%: total=%d on0=%d on16=%d",
           HBM_NODE, tot, per[0], per[HBM_NODE]);
    }

    /* A4: 两段同时活着 — 抽查 + 双精度累加和 + 全量 memset 读回 */
    if (a && b) {
        size_t bad = 0;
        for (size_t k = 0; k < SPOT_N; k++) {
            size_t i = k * n / SPOT_N;
            if (a[i] != (double)i) bad++;
            if (b[i] != (double)i * 2.0 + 1.0) bad++;
        }
        pf(bad == 0, "A4a both alive: spot %d pts x2, bad=%zu", SPOT_N, bad);

        double sa = 0.0, sb = 0.0;
        for (size_t i = 0; i < n; i++) { sa += a[i]; sb += b[i]; }
        double ea = (double)n * (n - 1.0) / 2.0;   /* sum(i) */
        double eb = (double)n * n;                 /* sum(2i+1) */
        pf(fabs(sa - ea) < 0.5 && fabs(sb - eb) < 0.5,
           "A4b sums: A=%.0f (exp %.0f) B=%.0f (exp %.0f)", sa, ea, sb, eb);

        size_t mb = memset_check((unsigned char *)a, sz, 0xA5)
                  + memset_check((unsigned char *)b, sz, 0x5A);
        pf(mb == 0, "A4c memset+readback full: bad=%zu", mb);
    }

    /* A5: kp_free 后重复 alloc node16, 5 轮每轮写+探针+校验 (头 16B 错位必现坏点) */
    kp_free(a);
    kp_free(b);
    a = b = NULL;
    {
        int rounds_ok = 0;
        for (int r = 0; r < 5; r++) {
            errno = 0;
            double *c = kp_alloc_on_node(sz, HBM_NODE);
            int ec = errno;
            if (!c) {
                pf(0, "A5 round %d alloc node%d failed errno=%d(%s)",
                   r, HBM_NODE, ec, strerror(ec));
                continue;
            }
            fill(c, n, 3.0, (double)r);
            int tot = kp_probe_locality(c, sz, per, MAX_NODES);
            size_t bad = check(c, n, 3.0, (double)r);
            int ok = (tot > 0 && per[HBM_NODE] == tot && bad == 0);
            if (ok) rounds_ok++;
            pf(ok, "A5 round %d: locality total=%d on16=%d, pattern bad=%zu",
               r, tot, per[HBM_NODE], bad);
            kp_free(c);
        }
        pf(rounds_ok == 5, "A5 total %d/5 realloc rounds clean", rounds_ok);
    }

    /* A6: 大小混合 sz/sz*4, node0/node16 交替, 分配-使用-释放 */
    {
        int mix_ok = 0;
        for (int r = 0; r < 4; r++) {
            size_t ms = (r % 2) ? sz * 4 : sz;
            int nd   = (r % 2) ? HBM_NODE : 0;
            errno = 0;
            double *m = kp_alloc_on_node(ms, nd);
            int em = errno;
            if (!m) {
                pf(0, "A6 round %d alloc %zu on node%d failed errno=%d(%s)",
                   r, ms, nd, em, strerror(em));
                continue;
            }
            size_t mn = ms / sizeof(double);
            fill(m, mn, 1.0, (double)r);
            int tot = kp_probe_locality(m, ms, per, MAX_NODES);
            size_t bad = check(m, mn, 1.0, (double)r);
            int ok = (tot > 0 && per[nd] == tot && bad == 0);
            if (ok) mix_ok++;
            pf(ok, "A6 round %d: sz=%zu node=%d locality on%d=%d/%d bad=%zu",
               r, ms, nd, nd, per[nd], tot, bad);
            kp_free(m);
        }
        pf(mix_ok == 4, "A6 total %d/4 mixed-size rounds clean", mix_ok);
    }

    printf("TEST_NODE0_HBM: %s\n", nfail ? "FAIL" : "PASS");
    return nfail ? 1 : 0;
}
