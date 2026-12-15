/* kpcommon.h — Kunpeng 通用基础特性库 C API (KP920F / aarch64)
 * 特性一: 内存 NUMA 管理 — mmap+mbind 显式放页 (MPOL_BIND, fault 前绑定 VMA)
 * 见 docs/libkpcommon_design.md §4
 */
#ifndef KPCOMMON_H
#define KPCOMMON_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 分配 size 字节, 绑定到当前线程所在 NUMA 节点; 失败或拓扑不可得 → NULL */
void *kp_alloc(size_t size);

/* 分配并绑定到指定 NUMA 节点; node<0 退化为普通匿名 mmap(无绑定); node>=64 或失败 → NULL */
void *kp_alloc_on_node(size_t size, int node);

/* HBM 配对偏移: KP920F flat 拓扑 node0-15 DDR ↔ node16-31 HBM (P0 实测 2026-12-13);
 * 机型不同可 -DKP_HBM_NODE_OFFSET=<n> 覆盖 */
#ifndef KP_HBM_NODE_OFFSET
#define KP_HBM_NODE_OFFSET 16
#endif

/* HBM 配对分配 (开发原则 #7: HBM 容量小, 申请失败自动回退 DDR):
 * 1) 拓扑不可得 / 配对节点越界 → 回退 kp_alloc (DDR)
 * 2) 配对 HBM 节点 MemFree < size → 回退 kp_alloc (DDR)
 * 3) mbind 失败 (cache 队列 HBM 空壳 / 并发竞态) → 回退 kp_alloc (DDR)
 * 功能永不降级, 只是数据放 DDR */
void *kp_alloc_hbm(size_t size);

/* 对已分配、未(全)fault 的内存区间 bind-before-fault 到当前核配对 HBM (WRF 方案A
 * 原语, demo demos/mbind_vma 2533606 flat 8/8 PASS)。4KB 对齐后 mbind(MPOL_BIND);
 * 拓扑/容量/mbind 失败 → 静默回退 DDR 返回 -1; 0=已绑定。
 * 前置: 调用方先 mallopt(M_MMAP_THRESHOLD,128KB) 锁定(防大块走堆); glibc 块头
 * 首页已 fault 落 DDR (~4KB/块, frac≈0.996) 为已知例外。 */
int kp_mbind_vma(void *addr, size_t len);

/* DDR 节点 → 配对 HBM 节点号; 越界 → -1 */
int kp_hbm_node_of(int node);

/* 节点剩余内存 kB (/sys meminfo MemFree 实时读取, 不缓存); 文件缺失/解析失败 → -1 */
long kp_node_memfree_kb(int node);

/* 释放 kp_alloc/kp_alloc_on_node/kp_alloc_hbm 的指针; 内部 16B 头自动取 size, NULL 安全 */
void kp_free(void *p);

/* 当前 CPU 所在 NUMA 节点; 拓扑不可得 → -1 */
int kp_node_of_cpu(void);

/* 指定 CPU 编号所在 NUMA 节点; 越界/未知 → -1 */
int kp_node_of(int cpu);

/* 系统 NUMA 节点数 (/sys/devices/system/node); 解析失败 → 0 */
int kp_nnodes(void);

/* 逐页清点 [p, p+size) 每页所在节点 → per_node[node]++ (先清零, 长度 ≥ max_nodes).
 * 返回总页数; 失败 → -1. 未落页(status<0)不计入 per_node. */
int kp_probe_locality(const void *p, size_t size, int *per_node, int max_nodes);

#ifdef __cplusplus
}
#endif
#endif /* KPCOMMON_H */
