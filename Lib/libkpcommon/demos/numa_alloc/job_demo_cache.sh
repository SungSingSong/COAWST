#!/bin/bash
#DSUB -n kp_demo_cache
#DSUB --mpi hmpi
#DSUB -q q_app_cache
#DSUB -nn 1
#DSUB -rpn 8
#DSUB -o kp_demo_out_%J.log
#DSUB -e kp_demo_err_%J.log
#DSUB -x job
# ============================================================================
# 同 job_demo_flat.sh, 队列 q_app_cache: cache 模式 NUMA 拓扑盘点
#   (cache 模式 HBM 对内核透明, 预期节点数/绑定行为与 flat 不同 — 本作业摸清它)
# ============================================================================
set -o pipefail
module purge
module use /work_ssd/software/modulefile/modules
source /home/share/test_app/sungsingsong/HJ_COAWST/scripts/env_gcc_v2.sh || exit 1
export OMP_NUM_THREADS=1

KC=/home/share/test_app/sungsingsong/HJ_COAWST/SRC_COAWST_GCC_V2/Lib/libkpcommon
D=$KC/demos/numa_alloc
cd "$D" || exit 1

echo "=== compile (gcc 12.3.1, -mcpu=hip11) $(date) ==="
gcc -O3 -mcpu=hip11 -I"$KC/include" -c "$KC/src/kp_numa.c" "$KC/src/kp_alloc.c" "$KC/src/kp_probe.c" || exit 1
ar rcs libkpcommon_demo.a kp_numa.o kp_alloc.o kp_probe.o || exit 1
mpif90 -O3 -mcpu=hip11 kp_demo_numa.F90 libkpcommon_demo.a -o kp_demo_numa || exit 1

echo "=== 断言: kp_ 符号与库血统 ==="
echo "nm kp_ symbols: $(nm kp_demo_numa | grep -c ' T kp_')  (应 ≥6)"
echo "ldd flang/bsmath 残留: $(ldd kp_demo_numa | grep -icE 'flang|bsmath')  (应为 0)"

echo "=== run: 8 ranks, ppr:1:numa $(date) ==="
mpirun -np 8 --map-by ppr:1:numa --bind-to core \
  -x UCX_TLS=self,sm \
  -x UCX_RC_VERBS_ROCE_LOCAL_SUBNET=y -x UCX_UD_VERBS_ROCE_LOCAL_SUBNET=y \
  -x PATH -x LD_LIBRARY_PATH -x OPAL_PREFIX \
  ./kp_demo_numa
echo "mpirun exit=$? $(date)"
echo "== DONE"
