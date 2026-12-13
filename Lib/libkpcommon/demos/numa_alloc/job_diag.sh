#!/bin/bash
#DSUB -n kp_mbind_diag
#DSUB --mpi hmpi
#DSUB -q q_app_flat
#DSUB -nn 1
#DSUB -rpn 4
#DSUB -o kp_diag_out_%J.log
#DSUB -e kp_diag_err_%J.log
#DSUB -x job
# ============================================================================
# mbind 全挂诊断: SYS_ 号 / cpuset / 每节点 cpulist + errno(maxnode 三语义) /
#                 落页验证 / set_mempolicy 交叉验证
# ============================================================================
set -o pipefail
module purge
module use /work_ssd/software/modulefile/modules
source /home/share/test_app/sungsingsong/HJ_COAWST/scripts/env_gcc_v2.sh || exit 1

KC=/home/share/test_app/sungsingsong/HJ_COAWST/SRC_COAWST_GCC_V2/Lib/libkpcommon
D=$KC/demos/numa_alloc
cd "$D" || exit 1

echo "=== compile diag $(date) ==="
gcc -O2 -mcpu=hip11 kp_mbind_diag.c -o kp_mbind_diag || exit 1

echo "=== run: 1 rank, ppr:1:numa $(date) ==="
mpirun -np 1 --map-by ppr:1:numa --bind-to core \
  -x UCX_TLS=self,sm \
  -x UCX_RC_VERBS_ROCE_LOCAL_SUBNET=y -x UCX_UD_VERBS_ROCE_LOCAL_SUBNET=y \
  -x PATH -x LD_LIBRARY_PATH -x OPAL_PREFIX \
  ./kp_mbind_diag
echo "mpirun exit=$? $(date)"
echo "== DONE"
