! ============================================================================
! module_kp_wrf_hbm.F — WRF 方案A HBM 放置 wrapper (KP_MEM_WRF_ON_HBM 门控)
!
! 机制: 生成的 allocs_N.F (tools/gen_allocs.c) 在每个场的 ALLOCATE 与首触写
!   (IF setinitval==1/3 grid%<f>=initial_data_value) 之间发射
!     CALL kp_wrf_hbm_bind_<T>(grid%<f>, nba, '<f>')   [T=R/D/I, nba=该场字节数 KIND=8]
!   并在首触写之后发射 CALL kp_wrf_hbm_probe_<T>(...)  (页驻留 frac 判读证据)。
!   本模块按 FIELD_LIST 名单过滤, 名单外字段零操作; 名单内 bind = kp_mbind_vma
!   (fault 前 mbind VMA, demo demos/mbind_vma 2533606 flat 8/8 PASS 语义) →
!   首触写直接落配对 HBM。无迁移、无 numa_balancing 依赖; DEALLOCATE 正常 free。
!
! 为什么是类型特定名而非泛型: gfortran 12 的泛型解析对 "非 TARGET 实参 →
!   TARGET 形参" 拒绝匹配 (allocs_N.F 里 grid 是无 TARGET 的 POINTER 形参,
!   其组件实参不带 TARGET → "no specific subroutine", /tmp/t1/t3 复现实测),
!   直接调用则宽容。c_loc 需要 TARGET 形参, 故保持 TARGET dummy + 直接调用。
!
! mallopt(M_MMAP_THRESHOLD) 阈值的边界 (2026-12-13 实测): 128KB 锁定把全部
!   74 场 (~105MB/rank) 推进独立 mmap → WRF ×2.9 慢 (11.5 vs 3.96s, 二分实验
!   bind=0 + 同节点早段基线互证) —— brk 堆布局是性能资产不许打散。
!   定值 4MB: 名单字段 moist(6.5MB) 仍 mmap 化可 mbind, 其余 73 场回 brk=基线。
!   kp_wrf_hbm_init 幂等, 由 module_domain.F 在 #include "allocs_calls.inc" 前调用。
!
! 名单(批1): moist —— WSM6 4D 表 6 成员一次分配, ~6.5MB/rank, 流量 142MB/步
!   (wrf_memory_analysis_hj576.md §3.2 #1, 占 20%)。后续批次只改 FIELD_LIST。
! 批2(方案B twin, 2026-12-13): u/v/t/ph/w_2 各 1.08MB POINTER 场, mallopt 阈值
!   内不可 bind → gen_allocs.c kp_twin_list 发射 kp_alloc_hbm 重映射 (ROMS 移植),
!   流量 222MB/步 (密度 35-42 全表最高); 容量 +5.4MB/rank, moist+twins ≈12% HBM。
!   A/B: moist 单独 −1.5% (3.96→3.90, 2540355); twins 预期再 −3~4% (覆盖 51%)。
! 已知例外: glibc 在 malloc 时即写 mmap 块头 → 每场首页(~4KB)落 DDR, frac≈0.996。
! 判读注意: probe 在首触写后执行, 冷启动(setinitval=1/3)时 frac 真实;
!   restart(setinitval=0) 路径页面未触, frac 无意义。
! ============================================================================
MODULE module_kp_wrf_hbm
  USE ISO_C_BINDING
  IMPLICIT NONE
  PRIVATE
  PUBLIC :: kp_wrf_hbm_init,                                     &
            kp_wrf_hbm_bind_R, kp_wrf_hbm_bind_D, kp_wrf_hbm_bind_I, &
            kp_wrf_hbm_probe_R, kp_wrf_hbm_probe_D, kp_wrf_hbm_probe_I, &
            kp_wrf_hbm_alloc_R, kp_wrf_hbm_free_R

  INTEGER, PARAMETER :: MAXNODES = 64
  INTEGER, PARAMETER :: NFIELDS  = 40
  ! 批1 moist (方案A bind) + 批2 twins u/v/t/ph/w_2 (方案B kp_alloc, 名单仅为
  ! probe 取 frac 证据; twin 的 bind 调用生成器已跳过, 名单外 bind 零操作机制不变)
  ! 批3 (2026-12-14): P0-A 余量 21 场加入 (与 gen_allocs.c kp_twin_list 同步)
  ! 批4 (2026-12-14): P1-C 7 场 + P1-D 6 场加入 (th_phy_m_t0 最长 11 字符定宽)
  ! 注意: LEN=* 构造器要求等长字面量 (gfortran 12 实测), 全部补齐到 11
  CHARACTER(LEN=*), PARAMETER :: FIELD_LIST(NFIELDS) = (/                        &
      'moist      ', 'u_2        ', 'v_2        ', 't_2        ',              &
      'ph_2       ', 'w_2        ',                                            &
      'u_1        ', 'v_1        ', 'w_1        ', 't_1        ',              &
      'ph_1       ',                                                            &
      'ww         ', 'rw         ', 'ru         ', 'rv         ',              &
      'ru_tend    ', 'rv_tend    ',                                            &
      'u_save     ', 'v_save     ', 't_save     ',                             &
      'p          ', 'pb         ', 'al         ', 'alb        ',              &
      'alt        ', 'php        ', 'phb        ',                             &
      'rho        ', 't_phy      ', 'z          ', 'z_at_w     ',              &
      'p_hyd      ', 'p_hyd_w    ', 'th_phy_m_t0',                             &
      'rublten    ', 'rvblten    ', 'rthblten   ', 'rqvblten   ',              &
      'rqcblten   ', 'rqiblten   ' /)
  ! 2026-12-13 定案: 与 mallopt(M_MMAP_THRESHOLD=4MB) 对齐。do_bind 只对
  !   >=4MB (独立 mmap VMA) 场生效; <4MB 场嵌在 brk 堆里, mbind 会撕裂堆
  !   (×2.9 毒化实测)。do_probe 不受此闸 (被动读 pagemap, 无放置副作用)。
  INTEGER(KIND=8), PARAMETER :: MMAP_MIN_BYTES = 4194304_8
  LOGICAL, SAVE :: mallopt_locked = .FALSE.

  INTERFACE
    FUNCTION kp_mbind_vma_c(addr, ln) BIND(C, name='kp_mbind_vma')
      IMPORT c_ptr, c_size_t, c_int
      TYPE(c_ptr)       , VALUE :: addr
      INTEGER(c_size_t) , VALUE :: ln
      INTEGER(c_int)            :: kp_mbind_vma_c
    END FUNCTION
    FUNCTION kp_probe_locality_c(addr, ln, per_node, max_nodes)                &
        BIND(C, name='kp_probe_locality')
      IMPORT c_ptr, c_size_t, c_int
      TYPE(c_ptr)       , VALUE :: addr
      INTEGER(c_size_t) , VALUE :: ln
      INTEGER(c_int)            :: per_node(*)
      INTEGER(c_int)    , VALUE :: max_nodes
      INTEGER(c_int)            :: kp_probe_locality_c
    END FUNCTION
    FUNCTION kp_node_of_cpu_c() BIND(C, name='kp_node_of_cpu')
      IMPORT c_int
      INTEGER(c_int) :: kp_node_of_cpu_c
    END FUNCTION
    FUNCTION kp_hbm_node_of_c(node) BIND(C, name='kp_hbm_node_of')
      IMPORT c_int
      INTEGER(c_int), VALUE :: node
      INTEGER(c_int) :: kp_hbm_node_of_c
    END FUNCTION
    FUNCTION mallopt_c(param, value) BIND(C, name='mallopt')
      IMPORT c_int
      INTEGER(c_int), VALUE :: param, value
      INTEGER(c_int) :: mallopt_c
    END FUNCTION
    FUNCTION kp_alloc_hbm_c(sz) BIND(C, name='kp_alloc_hbm')
      IMPORT c_ptr, c_size_t
      TYPE(c_ptr)              :: kp_alloc_hbm_c
      INTEGER(c_size_t), VALUE :: sz
    END FUNCTION
    SUBROUTINE kp_free_c(p) BIND(C, name='kp_free')
      IMPORT c_ptr
      TYPE(c_ptr), VALUE :: p
    END SUBROUTINE
  END INTERFACE

CONTAINS

  SUBROUTINE kp_wrf_hbm_init()
    ! 幂等; 必须先于名单内字段 ALLOCATE 执行
    ! 2026-12-13 晚: 128KB 锁定 = 定罪 (二分实验 bind=0 仍 ×2.9 慢 11.5s, 同节点
    !   cn23298 早段基线 3.96s 互证): 74 场 (~105MB/rank) 全部从 brk 堆改独立 mmap。
    !   brk 堆布局本身是性能资产, 不许打散。定值 4MB: 只有 moist(6.5MB) 走 mmap
    !   (可 mbind), 其余 73 场回 brk 堆 = 基线布局; 动态调整锁死在 4MB 不回落。
    INTEGER(c_int) :: r
    IF (mallopt_locked) RETURN
    r = mallopt_c(-3_c_int, 4194304_c_int)   ! M_MMAP_THRESHOLD = 4MB
    mallopt_locked = .TRUE.
    ! 审查 F4 哨兵: 此行无条件打印 (bind/probe 行会随名单/宏消失), 上线 grep
    !   'kp_hbm_wrf: init' 确认宏真进了 cpp; ret=1 mallopt 生效, 0 = 失败
    PRINT '(a,i4,a,i1)', 'kp_hbm_wrf: init node=', kp_node_of_cpu_c(),        &
      ' mallopt(4MB) ret=', r
  END SUBROUTINE

  LOGICAL FUNCTION in_list(fname)
    CHARACTER(LEN=*), INTENT(IN) :: fname
    INTEGER :: i
    in_list = .FALSE.
    DO i = 1, NFIELDS
      IF (TRIM(fname) .EQ. TRIM(FIELD_LIST(i))) THEN
        in_list = .TRUE.
        RETURN
      END IF
    END DO
  END FUNCTION

  SUBROUTINE do_bind(addr, nbytes, fname)
    TYPE(c_ptr)     , INTENT(IN) :: addr
    INTEGER(KIND=8) , INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    INTEGER(c_int) :: ret
    IF (.NOT. in_list(fname)) RETURN             ! FIELD_LIST 名单外零操作 (批1: moist)
    IF (nbytes .LT. MMAP_MIN_BYTES) RETURN       ! <4MB 走 brk 堆, mbind 会毒化堆 (twin 场不走此路径)
    CALL kp_wrf_hbm_init()
    ret = kp_mbind_vma_c(addr, INT(nbytes, c_size_t))
    IF (ret .EQ. 0) THEN
      PRINT '(a,i4,a,a,a,i12)', 'kp_hbm_wrf: bind ok node=', kp_node_of_cpu_c(), &
        ' field=', TRIM(fname), ' bytes=', nbytes
    ELSE
      PRINT '(a,a,a,i4)', 'kp_hbm_wrf: field=', TRIM(fname),                    &
        ' mbind failed -> DDR node=', kp_node_of_cpu_c()
    END IF
  END SUBROUTINE

  SUBROUTINE do_probe(addr, nbytes, fname)
    TYPE(c_ptr)     , INTENT(IN) :: addr
    INTEGER(KIND=8) , INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    INTEGER(c_int) :: per_node(MAXNODES), npages, hbm, nlocal
    IF (.NOT. in_list(fname)) RETURN             ! FIELD_LIST 名单外零操作 (批1: moist)
    ! 无 MMAP_MIN_BYTES 闸: probe 被动读 pagemap 无放置副作用, twin 场(1.08MB)
    ! 也要出 frac 证据; bind 的 4MB 闸在 do_bind 里, 不在此。
    per_node = 0
    npages = kp_probe_locality_c(addr, INT(nbytes, c_size_t), per_node, MAXNODES)
    hbm = kp_hbm_node_of_c(kp_node_of_cpu_c())
    nlocal = 0
    IF (hbm .GE. 0 .AND. hbm .LT. MAXNODES) nlocal = per_node(hbm + 1)
    IF (npages .GT. 0) THEN
      PRINT '(a,i4,a,a,a,i4,a,i4,a,f6.4)', 'kp_hbm_wrf: node=', kp_node_of_cpu_c(), &
        ' field=', TRIM(fname), ' hbm=', hbm, ' pages=', npages,                    &
        ' frac=', REAL(nlocal) / REAL(npages)
    ELSE
      PRINT '(a,a)', 'kp_hbm_wrf: field=', TRIM(fname) // ' probe failed'
    END IF
  END SUBROUTINE

  ! ----------------------------------------------------------------------------
  ! kp 方案B twin (2026-12-13, gen_allocs.c kp_twin_list): C 侧 kp_alloc_hbm
  !   新 mmap + fault 前 mbind → 指针重映射给名单场 (u/v/t/ph/w_2 各 1.08MB,
  !   mallopt 阈值内不可走方案A bind, 必须 C 侧新 mmap)。ROMS mod_grid 模式移植。
  !   失败返回未关联指针 → 生成代码紧跟 IF (.NOT. ASSOCIATED(...)) wrf_error_fatal。
  !   kp_alloc_hbm 三条回退链 (拓扑越界/MemFree 不足/mbind 失败) 全部仍走
  !   mmap+16B 头 (kp_alloc_on_node), 故 kp_free 对任何返回值都正确。
  ! ----------------------------------------------------------------------------
  FUNCTION kp_wrf_hbm_alloc_R(nbytes, nelm) RESULT(p)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    INTEGER        , INTENT(IN) :: nelm
    REAL, POINTER, DIMENSION(:) :: p
    REAL :: elem
    TYPE(c_ptr) :: cp
    NULLIFY(p)
    IF (nelm .LE. 0 .OR. nbytes .LE. 0_8) RETURN
    ! 审查 F3 kind 防御: c_f_pointer 按本模块编译期 REAL 尺寸映射, 若构建配置
    !   (RWORDSIZE/编译选项) 与 nbytes/nelm 推算不符, 放弃映射 → 生成代码
    !   ASSOCIATED 检查 wrf_error_fatal, 而非越界写
    IF (INT(STORAGE_SIZE(elem), KIND=8) / 8_8 .NE. nbytes / INT(nelm, KIND=8)) RETURN
    cp = kp_alloc_hbm_c(INT(nbytes, c_size_t))
    IF (.NOT. C_ASSOCIATED(cp)) RETURN
    CALL c_f_pointer(cp, p, (/ nelm /))
  END FUNCTION

  ! kp_alloc/kp_alloc_hbm 的配对释放: C 侧读 16B 头整段 munmap。DEALLOCATE 会
  !   free() C mmap 内部指针 (堆破坏), twin 场生成代码里一律走本过程。NULL 安全。
  SUBROUTINE kp_wrf_hbm_free_R(field)
    REAL, TARGET :: field(*)
    CALL kp_free_c(c_loc(field(1)))
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_bind_R(field, nbytes, fname)
    REAL           , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_bind(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_bind_D(field, nbytes, fname)
    REAL(KIND=8)   , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_bind(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_bind_I(field, nbytes, fname)
    INTEGER        , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_bind(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_probe_R(field, nbytes, fname)
    REAL           , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_probe(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_probe_D(field, nbytes, fname)
    REAL(KIND=8)   , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_probe(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

  SUBROUTINE kp_wrf_hbm_probe_I(field, nbytes, fname)
    INTEGER        , TARGET :: field(*)
    INTEGER(KIND=8), INTENT(IN) :: nbytes
    CHARACTER(LEN=*), INTENT(IN) :: fname
    CALL do_probe(c_loc(field(1)), nbytes, fname)
  END SUBROUTINE

END MODULE module_kp_wrf_hbm
