/* kp_probe.c — move_pages 本地化探针 (P0 判据的测量手段, 设计文档 §5.3)
 * nodes=NULL ⇒ 只查询不改页; status[i]=第 i 页所在 node (负值=未落页)
 */
#define _GNU_SOURCE
#include "kpcommon.h"
#include <sys/syscall.h>
#include <unistd.h>            /* syscall() 声明 */
#include <stdlib.h>
#include <string.h>

#ifndef SYS_move_pages
#define SYS_move_pages 240     /* aarch64 asm-generic */
#endif

int kp_probe_locality(const void *p, size_t size, int *per_node, int max_nodes)
{
    long psz = sysconf(_SC_PAGESIZE);
    size_t npages, i;
    void **pages;
    int *status;
    long r;

    if (!p || size == 0 || psz <= 0) return -1;
    npages = (size + (size_t)psz - 1) / (size_t)psz;
    pages  = malloc(npages * sizeof(void *));
    status = malloc(npages * sizeof(int));
    if (!pages || !status) { free(pages); free(status); return -1; }
    for (i = 0; i < npages; i++) pages[i] = (char *)p + i * (size_t)psz;
    if (per_node && max_nodes > 0)
        memset(per_node, 0, (size_t)max_nodes * sizeof(int));

    r = syscall(SYS_move_pages, 0 /*self*/, npages, pages, NULL, status, 0);
    if (r == 0) {
        for (i = 0; i < npages; i++) {
            int n = status[i];
            if (n >= 0 && n < max_nodes) per_node[n]++;
        }
        r = (long)npages;
    }
    free(pages);
    free(status);
    return (int)r;
}
