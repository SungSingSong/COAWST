#!/bin/bash
#DSUB -n kp_test_n0hbm
#DSUB --mpi hmpi
#DSUB -q q_app_flat
#DSUB -nn 1
#DSUB -rpn 1
#DSUB -o kp_test_out_%J.log
#DSUB -e kp_test_err_%J.log
#DSUB -x job
# ============================================================================
# node0(DDR) 进程: node0 + node16(HBM) 分配/写读校验/释放/重复分配
# 判据: TEST_NODE0_HBM: PASS (所有 [PASS] 行, 零 [FAIL])
# ============================================================================
set -o pipefail
module purge
module use /work_ssd/software/modulefile/modules
source /home/share/test_app/sungsingsong/HJ_COAWST/scripts/env_gcc_v2.sh || exit 1

KC=/home/share/test_app/sungsingsong/HJ_COAWST/SRC_COAWST_GCC_V2/Lib/libkpcommon
D=$KC/demos/numa_alloc
cd "$D" || exit 1

echo "=== compile test_node0_hbm $(date) ==="
gcc -O2 -mcpu=hip11 -I../../include \
    test_node0_hbm.c ../../src/kp_numa.c ../../src/kp_alloc.c ../../src/kp_probe.c \
    -o test_node0_hbm -lm || exit 1

echo "=== 断言: kp_ 符号 ==="
echo "nm kp_ symbols: $(nm test_node0_hbm | grep -c ' T kp_')  (应 ≥5)"
ldd test_node0_hbm

echo "=== run: 1 rank, ppr:1:numa (绑 node0) $(date) ==="
mpirun -np 1 --map-by ppr:1:numa --bind-to core \
  -x UCX_TLS=self,sm \
  -x UCX_RC_VERBS_ROCE_LOCAL_SUBNET=y -x UCX_UD_VERBS_ROCE_LOCAL_SUBNET=y \
  -x PATH -x LD_LIBRARY_PATH -x OPAL_PREFIX \
  ./test_node0_hbm
echo "mpirun exit=$? $(date)"
echo "== DONE"
