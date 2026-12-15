/* ============================================================================
 * kp_mbind_demo.c — WRF 方案A前置 demo (demo-first ①): malloc 块上 mbind VMA
 *
 * 背景: WRF 域字段是 ALLOCATABLE + 生成的裸 ALLOCATE (tools/gen_allocs.c),
 *   方案A = ALLOCATE 与首触写之间插 mbind (bind-before-fault, 与 ROMS kp_alloc_hbm
 *   语义一致)。与 ROMS 的差异: 内存来自 glibc malloc, 不是自管 mmap —— 本 demo
 *   验证这条新路径的三个未知数:
 *     U1. mallopt(M_MMAP_THRESHOLD) 锁定后, WRF 场尺寸(~1.08MB)分配走独立匿名
 *         mmap VMA (非 [heap]) —— mbind 才不波及堆邻接
 *     U2. malloc 块上 mbind → 首触 → 页落配对 HBM (node+16)
 *     U3. 堆零污染: mbind 大块后, 堆分配 (<128KB) 仍落本地 DDR
 *   附加: 锁在 free(mmap块) 后仍有效; mbind 失败路径优雅降级。
 *
 * 已知误差源: glibc 在 malloc 时就写 mmap 块头部 (size 字段) → VMA 首页在 mbind
 *   之前已 fault 落 DDR, mbind 不迁移已 fault 页 → 每块有 1 页 (4KB/1.08MB ≈ 0.4%)
 *   落 DDR, frac 期望 ≈ 0.996 而非 1.000。判据取 frac ≥ 0.99。
 *
 * 判据 (每 rank 独立断言, 单进程 C 程序, 无 MPI 依赖):
 *   P1 [T1] 1.08MB 分配走匿名 mmap VMA (非 [heap])
 *   P2 [T2] 探针自证: 无 mbind 分配 100% 落本地 DDR 节点
 *   P3 [T3] 核心: mbind→首触→frac(HBM) ≥ 0.99
 *   P4 [T4] 堆零污染: 64KB 堆分配 100% 落本地 DDR
 *   P5 [T5] free(mmap块) 后锁仍有效: 再分配仍 mmap-backed 且 frac(HBM) ≥ 0.99
 *   T6 [信息] mbind 无效节点 → ret≠0, 内存可用落 DDR (优雅降级)
 *   总判: KP_MBIND_DEMO r<i>: PASS  (P1-P5 全过)
 * 运行: q_app_flat, mpirun -np 8 --map-by ppr:1:numa (8 个 NUMA 各 1 rank)
 * ============================================================================ */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <malloc.h>
#include <sched.h>
#include <sys/syscall.h>

#ifndef SYS_mbind
#define SYS_mbind 235           /* aarch64 asm-generic, kpcommon.h 同款 */
#endif
#ifndef SYS_move_pages
#define SYS_move_pages 239      /* aarch64 asm-generic, kp_probe.c 同款 */
#endif
#define MPOL_BIND 2
#define MAXNODES 64             /* trap #5: maxnode 必须 >= BITS_PER_LONG */
#define PAGE 4096UL
#define WRF_FIELD (1080000UL)   /* WRF 3D 场: 69.8x74.5x52x4B ≈ 1.08MB */
#define HBM_OFFSET 16           /* KP_HBM_NODE_OFFSET: DDR node + 16 */

/* ---- cpu→node (/sys 解析, 首调缓存; 与 kp_numa.c 同逻辑) ---- */
static signed char cpu2node_tbl[4096];
static int tbl_ready = 0;
static void load_cpu2node(void) {
    char path[128], buf[2048];
    for (int n = 0; n < MAXNODES; n++) {
        snprintf(path, sizeof path, "/sys/devices/system/node/node%d/cpulist", n);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        size_t got = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        buf[got] = '\0';                /* fread 不补 \0, strtok 会跑进栈垃圾 (2533293 r2/r3/r5 实证) */
        char *tok = strtok(buf, ",\n");
        while (tok) {
            int a, b;
            if (sscanf(tok, "%d-%d", &a, &b) == 2) {
                for (int c = a; c <= b && c < 4096; c++) cpu2node_tbl[c] = (signed char)n;
            } else if (sscanf(tok, "%d", &a) == 1 && a >= 0 && a < 4096) {
                cpu2node_tbl[a] = (signed char)n;
            }
            tok = strtok(NULL, ",\n");
        }
    }
    tbl_ready = 1;
}
static int node_of_cpu(int cpu) {
    if (!tbl_ready) load_cpu2node();
    return (cpu >= 0 && cpu < 4096) ? cpu2node_tbl[cpu] : -1;
}

static long node_memfree_kb(int node) {
    char path[128], line[256];
    snprintf(path, sizeof path, "/sys/devices/system/node/node%d/meminfo", node);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    long kb = -1;
    while (fgets(line, sizeof line, f))
        if (strstr(line, "MemFree") && sscanf(line, "Node %*d MemFree: %ld", &kb) == 1) break;
    fclose(f);
    return kb;
}

/* ---- VMA 分类: 含 [s,e) 的映射是 [heap] / 匿名 mmap / 文件映射 ---- */
static int vma_classify(const void *p, size_t n, char *out, size_t outsz) {
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) { snprintf(out, outsz, "maps读取失败"); return -1; }
    uintptr_t s = (uintptr_t)p, e = s + n;
    char line[512];
    int cls = -1;
    while (fgets(line, sizeof line, f)) {
        uintptr_t a, b;
        if (sscanf(line, "%lx-%lx", &a, &b) != 2) continue;
        if (s >= a && e <= b) {
            line[strcspn(line, "\n")] = 0;
            snprintf(out, outsz, "%s", line);
            if (strstr(line, "[heap]")) cls = 0;                 /* brk 堆 */
            else if (strchr(line, '/')) cls = 2;                 /* 文件映射 */
            else cls = 1;                                        /* 匿名 mmap */
            break;
        }
    }
    fclose(f);
    return cls;
}

/* ---- 方案A 核心原语 (验证通过后进 src/kp_alloc.c 作 kp_mbind_vma) ---- */
static int demo_mbind_hbm(void *p, size_t bytes, int hbm_node) {
    uintptr_t s = (uintptr_t)p & ~(PAGE - 1);
    uintptr_t e = ((uintptr_t)p + bytes + PAGE - 1) & ~(PAGE - 1);
    unsigned long mask = 1UL << hbm_node;
    return (int)syscall(SYS_mbind, (void *)s, (size_t)(e - s), MPOL_BIND,
                        &mask, (unsigned long)MAXNODES, 0);
}

/* ---- 探针: move_pages 逐页查询, 返回 expect 节点占比, hist 输出分布 ---- */
static double probe_frac(void *p, size_t bytes, int expect, long hist[MAXNODES], long *total) {
    uintptr_t s = (uintptr_t)p & ~(PAGE - 1);
    uintptr_t e = ((uintptr_t)p + bytes + PAGE - 1) & ~(PAGE - 1);
    long np = (long)((e - s) / PAGE);
    void **pages = malloc((size_t)np * sizeof(void *));
    int *status = malloc((size_t)np * sizeof(int));
    for (long i = 0; i < np; i++) { pages[i] = (void *)(s + (uintptr_t)i * PAGE); status[i] = -999; }
    long r = syscall(SYS_move_pages, 0, (unsigned long)np, pages, NULL, status, 0);
    memset(hist, 0, MAXNODES * sizeof(long));
    long ok = 0;
    if (r == 0) {
        for (long i = 0; i < np; i++) {
            int n = status[i];
            if (n >= 0 && n < MAXNODES) hist[n]++;
            if (n == expect) ok++;
        }
    }
    free(pages); free(status);
    *total = np;
    return (r == 0 && np > 0) ? (double)ok / (double)np : -1.0;
}

static void hist_str(const long hist[MAXNODES], char *out, size_t outsz) {
    out[0] = 0;
    for (int n = 0; n < MAXNODES; n++)
        if (hist[n]) {
            char one[32];
            snprintf(one, sizeof one, "%s%d:%ld", out[0] ? " " : "", n, hist[n]);
            strncat(out, one, outsz - strlen(out) - 1);
        }
}

int main(void) {
    char rankbuf[16] = "0";
    const char *rv = getenv("OMPI_COMM_WORLD_RANK");
    if (!rv) rv = getenv("PMI_RANK");
    if (rv) snprintf(rankbuf, sizeof rankbuf, "%s", rv);
    const char *tag = rankbuf;

    size_t N = WRF_FIELD;
    long hist[MAXNODES], total;
    char vma[512], h[128];
    int nfail = 0;

    int cpu = sched_getcpu();
    int node = node_of_cpu(cpu);
    int hbm = (node >= 0) ? node + HBM_OFFSET : -1;
    printf("r%s topo: cpu=%d cpu_node=%d hbm_node=%d memfree_local=%ldkB memfree_hbm=%ldkB\n",
           tag, cpu, node, hbm, node_memfree_kb(node), node_memfree_kb(hbm));
    if (node < 0 || hbm < 0 || hbm >= MAXNODES) {
        printf("r%s KP_MBIND_DEMO: FAIL (拓扑不可用)\n", tag);
        return 1;
    }
    FILE *tf = fopen("/sys/kernel/mm/transparent_hugepage/enabled", "r");
    char tbuf[64] = "?";
    if (tf) { size_t g = fread(tbuf, 1, sizeof tbuf - 1, tf); (void)g; fclose(tf); tbuf[strcspn(tbuf, "\n")] = 0; }
    printf("r%s env: THP=[%s]\n", tag, tbuf);

    /* 锁定 glibc 动态 mmap 阈值 (方案A 正确性命门, R7) */
    mallopt(M_MMAP_THRESHOLD, 128 * 1024);
    mallopt(M_TRIM_THRESHOLD, 128 * 1024);

    /* [T1] WRF 场尺寸分配 → 匿名 mmap VMA? */
    void *A = malloc(N);
    int c1 = vma_classify(A, N, vma, sizeof vma);
    printf("r%s T1: A=%p class=%s vma=%.160s\n", tag, A,
           c1 == 1 ? "匿名mmap" : (c1 == 0 ? "[heap]!" : (c1 == 2 ? "文件映射" : "未找到")),
           vma);
    if (c1 != 1) { printf("r%s P1 FAIL\n", tag); nfail++; }

    /* [T2] 探针自证: 不 mbind, 首触 → 全落本地 DDR */
    memset(A, 1, N);
    double f2 = probe_frac(A, N, node, hist, &total);
    hist_str(hist, h, sizeof h);
    printf("r%s T2: A 无mbind frac(local)=%.4f pages=%ld dist=[%s]\n", tag, f2, total, h);
    if (f2 < 0.999) { printf("r%s P2 FAIL\n", tag); nfail++; }
    free(A);                            /* 释放 mmap 块 → 若锁失效, 动态阈值会被抬高 */

    /* [T3] 核心: mbind → 首触 → frac(HBM) >= 0.99 */
    void *B = malloc(N);
    int ret = demo_mbind_hbm(B, N, hbm);
    memset(B, 2, N);                    /* 首触写 = WRF 生成代码的 init write 位点 */
    double f3 = probe_frac(B, N, hbm, hist, &total);
    hist_str(hist, h, sizeof h);
    printf("r%s T3: B=%p mbind ret=%d frac(hbm)=%.4f pages=%ld dist=[%s]\n",
           tag, B, ret, f3, total, h);
    if (ret != 0 || f3 < 0.99) { printf("r%s P3 FAIL\n", tag); nfail++; }

    /* [T4] 堆零污染: mbind(B) 之后, 堆分配 (<128KB) 仍落本地 DDR */
    void *S = malloc(64 * 1024);
    memset(S, 3, 64 * 1024);
    double f4 = probe_frac(S, 64 * 1024, node, hist, &total);
    hist_str(hist, h, sizeof h);
    int c4 = vma_classify(S, 64 * 1024, vma, sizeof vma);
    printf("r%s T4: S(64KB) class=%s frac(local)=%.4f pages=%ld dist=[%s]\n",
           tag, c4 == 0 ? "[heap]" : (c4 == 1 ? "匿名mmap" : "其他"), f4, total, h);
    if (f4 < 0.999) { printf("r%s P4 FAIL\n", tag); nfail++; }
    free(S);

    /* [T5] free(mmap块) 后锁仍有效: 再分配仍 mmap-backed 且 frac(HBM) >= 0.99 */
    free(B);                            /* 动态阈值压力源: 1.08MB mmap 块被 free */
    void *C = malloc(N);
    int c5 = vma_classify(C, N, vma, sizeof vma);
    ret = demo_mbind_hbm(C, N, hbm);
    memset(C, 4, N);
    double f5 = probe_frac(C, N, hbm, hist, &total);
    hist_str(hist, h, sizeof h);
    printf("r%s T5: C=%p class=%s mbind ret=%d frac(hbm)=%.4f pages=%ld dist=[%s]\n",
           tag, C, c5 == 1 ? "匿名mmap" : (c5 == 0 ? "[heap]!" : "其他"), ret, f5, total, h);
    if (c5 != 1 || ret != 0 || f5 < 0.99) { printf("r%s P5 FAIL\n", tag); nfail++; }
    free(C);

    /* [T6] 优雅降级: mbind 无效节点 (63, 本机无) → ret!=0, 内存可用落 DDR */
    void *D = malloc(N);
    ret = demo_mbind_hbm(D, N, MAXNODES - 1);
    memset(D, 5, N);
    double f6 = probe_frac(D, N, node, hist, &total);
    hist_str(hist, h, sizeof h);
    printf("r%s T6(信息): D mbind(node63) ret=%d frac(local)=%.4f dist=[%s] (ret!=0 且内存可用=降级正确)\n",
           tag, ret, f6, h);
    free(D);

    printf("r%s KP_MBIND_DEMO: %s (nfail=%d, P1-P5 核心判据)\n", tag, nfail ? "FAIL" : "PASS", nfail);
    return nfail ? 1 : 0;
}
