/* kp_numa.c — cpu→NUMA node 映射 (/sys 解析, 首调缓存, 之后只读 → 并发安全)
 * cpulist 两种形态都处理: range "0-71" 与 list "0-71,144-215" (设计文档 §5.2)
 */
#define _GNU_SOURCE
#include "kpcommon.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <sched.h>

#define KP_MAX_CPU 4096

static signed char kp_tbl[KP_MAX_CPU];   /* cpu→node, -1=未知 */
static int kp_tbl_ready = 0;
static int kp_nnodes_val = 0;

static void kp_numa_init(void)
{
    int i;
    for (i = 0; i < KP_MAX_CPU; i++) kp_tbl[i] = -1;

    DIR *d = opendir("/sys/devices/system/node");
    if (!d) { kp_tbl_ready = 1; return; }
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        int node;
        if (sscanf(e->d_name, "node%d", &node) != 1 || node < 0 || node > 127)
            continue;
        kp_nnodes_val++;
        char path[256];
        snprintf(path, sizeof path, "/sys/devices/system/node/%s/cpulist", e->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        char line[128];
        if (!fgets(line, sizeof line, f)) { fclose(f); continue; }
        fclose(f);
        /* 解析 "0-71,144-215" */
        char *save = NULL;
        for (char *tok = strtok_r(line, ",\n", &save); tok;
             tok = strtok_r(NULL, ",\n", &save)) {
            int lo = -1, hi = -1;
            if (sscanf(tok, "%d-%d", &lo, &hi) != 2) {
                if (sscanf(tok, "%d", &lo) != 1) continue;
                hi = lo;
            }
            for (int c = lo; c <= hi && c < KP_MAX_CPU; c++)
                if (c >= 0) kp_tbl[c] = (signed char)node;
        }
    }
    closedir(d);
    kp_tbl_ready = 1;
}

int kp_node_of_cpu(void)
{
    if (!kp_tbl_ready) kp_numa_init();
    int cpu = sched_getcpu();
    if (cpu < 0 || cpu >= KP_MAX_CPU) return -1;
    return kp_tbl[cpu];
}

int kp_node_of(int cpu)
{
    if (!kp_tbl_ready) kp_numa_init();
    if (cpu < 0 || cpu >= KP_MAX_CPU) return -1;
    return kp_tbl[cpu];
}

int kp_nnodes(void)
{
    if (!kp_tbl_ready) kp_numa_init();
    return kp_nnodes_val;
}

long kp_node_memfree_kb(int node)
{
    if (node < 0 || node > 63) return -1;
    char path[256];
    snprintf(path, sizeof path, "/sys/devices/system/node/node%d/meminfo", node);
    FILE *f = fopen(path, "r");
    if (!f) return -1;                        /* cache 队列 HBM 空壳 → -1 → 上层回退 DDR */
    char line[256];
    long kb = -1;
    /* 行格式: "Node 16 MemFree:      4194304 kB" */
    while (fgets(line, sizeof line, f)) {
        char *p = strstr(line, "MemFree:");
        if (p && sscanf(p, "MemFree: %ld", &kb) == 1) break;
        kb = -1;
    }
    fclose(f);
    return kb;
}
