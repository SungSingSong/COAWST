/* kp_alloc.c — mmap+mbind 分配器 (设计文档 §5.1)
 * - mbind 作用于未 fault 的匿名映射 → 页未落定前 VMA 已带 MPOL_BIND, 落页确定性
 * - 头 16B 存 size, kp_free 单参数; 整段 munmap 无碎片
 * - 每次调用独立 mmap, 无共享可变状态 → 线程安全
 */
#define _GNU_SOURCE
#include "kpcommon.h"
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>            /* syscall() 声明 */

#ifndef MPOL_BIND
#define MPOL_BIND 2
#endif
#ifndef SYS_mbind
#define SYS_mbind 236          /* aarch64 asm-generic */
#endif

void *kp_alloc_on_node(size_t size, int node)
{
    size_t total = size + 16;
    void *base;

    if (size == 0 || total < size) return NULL;   /* 0 长度 / 溢出 */
    if (node >= 64) return NULL;                  /* mask 为单个 unsigned long */

    base = mmap(NULL, total, PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (base == MAP_FAILED) return NULL;

    if (node >= 0) {
        unsigned long mask = 1UL << node;
        /* 陷阱(实测 2026-12-13, Kylin 5.10 ky10p aarch64): maxnode=node+1 → EINVAL 全节点;
         * 必传 ≥ BITS_PER_LONG(64)。mask 单 long, 节点号 <64 时语义等价。 */
        if (syscall(SYS_mbind, base, total, MPOL_BIND, &mask,
                    sizeof(unsigned long) * 8, 0) != 0) {
            munmap(base, total);
            return NULL;
        }
    }
    *(size_t *)base = size;
    return (char *)base + 16;
}

void *kp_alloc(size_t size)
{
    /* 拓扑不可得(node=-1) → 普通匿名 mmap, 功能不降级只失去放置 */
    return kp_alloc_on_node(size, kp_node_of_cpu());
}

int kp_hbm_node_of(int node)
{
    if (node < 0 || node + KP_HBM_NODE_OFFSET >= 64) return -1;
    return node + KP_HBM_NODE_OFFSET;
}

void *kp_alloc_hbm(size_t size)
{
    int hbm = kp_hbm_node_of(kp_node_of_cpu());

    /* 开发原则 #7: HBM 容量小(4GB/节点), 申请失败自动回退 DDR —— 三条回退链:
     * 拓扑/配对越界、MemFree 不足或未知、mbind 失败, 全部落回 kp_alloc(DDR) */
    if (hbm < 0) return kp_alloc(size);
    if (kp_node_memfree_kb(hbm) < (long)(size / 1024)) return kp_alloc(size);

    void *p = kp_alloc_on_node(size, hbm);
    return p ? p : kp_alloc(size);
}

void kp_free(void *p)
{
    char *base;
    size_t sz;
    if (!p) return;
    base = (char *)p - 16;
    sz = *(size_t *)base;
    munmap(base, sz + 16);
}

/* kp_mbind_vma — 对"已分配、未(全)fault"的内存区间 bind-before-fault 到当前核配对
 * HBM 节点 (WRF 方案A 原语; demo demos/mbind_vma, job 2533606 flat 8/8 PASS):
 * glibc malloc 大块 → 独立 mmap VMA → mbind(MPOL_BIND) 设策略 → 首触落 HBM。
 * 前置条件(调用方负责): 先 mallopt(M_MMAP_THRESHOLD,128*1024) 锁定, 否则动态阈值
 * 可能把 >128KB 块塞进 brk 堆, mbind 波及堆邻接 (demo P1/P4 实证)。
 * 守卫与 kp_alloc_hbm 同纪律: 拓扑不可得/配对越界/MemFree 不足/mbind 失败 →
 * 静默回退 (不绑定, 页落 DDR), 返回 -1; 0 = 已绑定。
 * 已知例外: glibc 在 malloc 时即写 mmap 块头 → VMA 首页(~4KB)先 fault 落 DDR,
 * mbind 不迁已 fault 页 → frac≈0.996 而非 1.000 (demo T3/T5 实测 0.9962)。 */
int kp_mbind_vma(void *addr, size_t len)
{
    unsigned long s, e, mask;

    if (!addr || len == 0) return -1;
    int hbm = kp_hbm_node_of(kp_node_of_cpu());
    if (hbm < 0) return -1;
    if (kp_node_memfree_kb(hbm) < (long)(len / 1024)) return -1;

    s = (unsigned long)addr & ~(4096UL - 1);
    e = ((unsigned long)addr + len + 4096UL - 1) & ~(4096UL - 1);
    mask = 1UL << hbm;
    if (syscall(SYS_mbind, (void *)s, (size_t)(e - s), MPOL_BIND, &mask,
                sizeof(unsigned long) * 8, 0) != 0) return -1;
    return 0;
}
