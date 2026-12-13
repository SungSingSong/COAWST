/* kp_mbind_diag.c — mbind 失败诊断 (flat 机, 单进程)
 * 输出: SYS_ 号 / cpuset 允许列表 / 每节点 cpulist + mbind errno(maxnode 三种语义) /
 *       成功时 move_pages 落页验证 / set_mempolicy 交叉验证
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <dirent.h>

#ifndef MPOL_BIND
#define MPOL_BIND 2
#endif
#ifndef MPOL_PREFERRED
#define MPOL_PREFERRED 1
#endif

int main(void)
{
    printf("SYS_mbind=%d SYS_get_mempolicy=%d SYS_set_mempolicy=%d SYS_move_pages=%d\n",
           SYS_mbind, SYS_get_mempolicy, SYS_set_mempolicy, SYS_move_pages);

    FILE *f = fopen("/proc/self/status", "r");
    char line[256];
    while (f && fgets(line, sizeof line, f))
        if (!strncmp(line, "Cpus_allowed_list", 17) ||
            !strncmp(line, "Mems_allowed_list", 17))
            fputs(line, stdout);
    if (f) fclose(f);

    DIR *d = opendir("/sys/devices/system/node");
    struct dirent *e;
    while (d && (e = readdir(d))) {
        int node;
        if (sscanf(e->d_name, "node%d", &node) != 1 || node < 0 || node > 63)
            continue;
        char path[256];
        snprintf(path, sizeof path, "/sys/devices/system/node/%s/cpulist", e->d_name);
        FILE *cf = fopen(path, "r");
        char cl[128] = "-";
        if (cf && fgets(cl, sizeof cl, cf)) cl[strcspn(cl, "\n")] = 0;
        if (cf) fclose(cf);

        void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) { printf("node %2d cpulist=%s: mmap FAIL\n", node, cl); continue; }
        unsigned long mask = 1UL << node;
        long r = syscall(SYS_mbind, p, 4096, MPOL_BIND, &mask, node + 1, 0);
        int e1 = errno;
        if (r == 0) {
            *(volatile int *)p = 1;
            void *pg = p; int st = -99;
            long m = syscall(SYS_move_pages, 0, 1, &pg, NULL, &st, 0);
            printf("node %2d cpulist=%-20s mbind OK(maxnode=%d) 落页 node=%d (mv r=%ld)\n",
                   node, cl, node + 1, st, m);
        } else {
            /* 备选语义: maxnode=BITS_PER_LONG / 1024 */
            long r2 = syscall(SYS_mbind, p, 4096, MPOL_BIND, &mask, 64, 0);
            int e2 = errno;
            long r3 = -1; int e3 = 0;
            if (r2 != 0) {
                errno = 0;
                r3 = syscall(SYS_mbind, p, 4096, MPOL_BIND, &mask, 1024, 0);
                e3 = errno;
            }
            long rp = syscall(SYS_mbind, p, 4096, MPOL_PREFERRED, &mask, node + 1, 0);
            int ep = errno;
            printf("node %2d cpulist=%-20s mbind(n+1)=%ld e=%d(%s) mbind(64)=%ld e=%d "
                   "mbind(1024)=%ld e=%d preferred=%ld e=%d(%s)\n",
                   node, cl, r, e1, strerror(e1), r2, e2, r3, e3, rp, ep,
                   rp ? strerror(ep) : "-");
        }
        munmap(p, 4096);
    }
    if (d) closedir(d);

    unsigned long mask = 1UL;
    errno = 0;
    long r = syscall(SYS_set_mempolicy, MPOL_BIND, &mask, 1);
    printf("set_mempolicy(node0,BIND,maxnode=1): r=%ld errno=%d(%s)\n",
           r, errno, r ? strerror(errno) : "-");
    return 0;
}
