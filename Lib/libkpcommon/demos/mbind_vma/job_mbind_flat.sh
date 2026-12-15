#!/bin/bash
#DSUB -n kp_mbind_flat
#DSUB --mpi hmpi
#DSUB -q q_app_flat
#DSUB -nn 1
#DSUB -rpn 8
#DSUB -o kp_mbind_out_%J.log
#DSUB -e kp_mbind_err_%J.log
#DSUB -x job
# ============================================================================
# WRF 方案A前置 demo (demo-first ①): malloc 块上 mbind VMA — 只运行
#   编译已在登陆节点完成 (见下), 本脚本只跑。判据:
#   KP_MBIND_DEMO r0-7 全 PASS (P1-P5: mallopt 锁/mmap VMA/frac>=0.99/堆零污染)
# ============================================================================
set -o pipefail
module purge
module use /work_ssd/software/modulefile/modules
source /home/share/test_app/sungsingsong/HJ_COAWST/scripts/env_gcc_v2.sh || exit 1

D=/home/share/test_app/sungsingsong/HJ_COAWST/SRC_COAWST_GCC_V2/Lib/libkpcommon/demos/mbind_vma
cd "$D" || exit 1

echo "=== run: 8 ranks, ppr:1:numa $(date) ==="
mpirun -np 8 --map-by ppr:1:numa --bind-to core \
  -x UCX_TLS=self,sm \
  -x UCX_RC_VERBS_ROCE_LOCAL_SUBNET=y -x UCX_UD_VERBS_ROCE_LOCAL_SUBNET=y \
  -x PATH -x LD_LIBRARY_PATH -x OPAL_PREFIX \
  ./kp_mbind_demo 2>&1 | tee kp_mbind_run.log
NPASS=$(grep -c 'KP_MBIND_DEMO.*PASS' kp_mbind_run.log || true)
echo "== SUMMARY: PASS ranks = ${NPASS}/8  $(date)"
[ "${NPASS}" -eq 8 ] || exit 1
echo "== DONE"
