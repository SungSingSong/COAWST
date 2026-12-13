! ============================================================================
! kp_demo_numa.F90 — libkpcommon P0 探针 demo (demo-first ①)
! 目的:
!   1. 验证 Fortran→C 互操作方案 (mod_kpcommon.F90 将用的同一模式, 设计文档 §6):
!      bind(C) + ISO_C_BINDING + c_f_pointer 显形 reshape + c_loc/c_intptr_t 地址核对
!   2. 实测 mbind 放置率: kp_alloc(100MB) 触碰后本地化率 (P0 判据 ≥95%)
!   3. 全 NUMA 节点逐个 kp_alloc_on_node 盘点 (flat/cache 拓扑摸底)
! 判定: 每 rank 打印 verdict 行, 末行 KP_DEMO_GLOBAL: PASS/FAIL
! 编译/运行: job_demo_flat.sh / job_demo_cache.sh (DSUB 编译+运行一体)
! ============================================================================
program kp_demo_numa
  use, intrinsic :: iso_c_binding
  use mpi
  implicit none
  interface
    function kp_alloc_c(n) bind(C, name='kp_alloc')
      import :: c_size_t, c_ptr
      integer(c_size_t), value :: n
      type(c_ptr) :: kp_alloc_c
    end function
    function kp_alloc_on_node_c(n, node) bind(C, name='kp_alloc_on_node')
      import :: c_size_t, c_int, c_ptr
      integer(c_size_t), value :: n
      integer(c_int), value :: node
      type(c_ptr) :: kp_alloc_on_node_c
    end function
    subroutine kp_free_c(p) bind(C, name='kp_free')
      import :: c_ptr
      type(c_ptr), value :: p
    end subroutine
    function kp_node_of_cpu_c() bind(C, name='kp_node_of_cpu')
      import :: c_int
      integer(c_int) :: kp_node_of_cpu_c
    end function
    function kp_nnodes_c() bind(C, name='kp_nnodes')
      import :: c_int
      integer(c_int) :: kp_nnodes_c
    end function
    function kp_probe_locality_c(p, sz, dist, max_nodes) bind(C, name='kp_probe_locality')
      import :: c_ptr, c_size_t, c_int
      type(c_ptr), value :: p
      integer(c_size_t), value :: sz
      integer(c_int) :: dist(*)            ! assumed-size: bind(C) 合法 (不用 assumed-shape)
      integer(c_int), value :: max_nodes
      integer(c_int) :: kp_probe_locality_c
    end function
  end interface

  integer, parameter :: NEL = 13107200                       ! 100MB / 8B
  integer(c_size_t), parameter :: DEMO_BYTES = 104857600_c_size_t
  integer, parameter :: NEL_NODE = 2097152                   ! 16MB / 8B
  integer(c_size_t), parameter :: NODE_BYTES = 16777216_c_size_t
  integer, parameter :: MAXN = 64

  real(c_double), pointer :: a(:), a2(:,:), an(:), b(:)
  type(c_ptr) :: p, pn
  integer(c_int) :: dist(MAXN)
  integer(c_intptr_t) :: ad1, ad2
  integer :: ierr, myrank, nranks, nn, node, pg, i, rate, rate_alloc
  integer :: nbind_ok, nbind_fail
  logical :: pass_me, pass_all

  call mpi_init(ierr)
  call mpi_comm_rank(mpi_comm_world, myrank, ierr)
  call mpi_comm_size(mpi_comm_world, nranks, ierr)

  nn   = kp_nnodes_c()
  node = kp_node_of_cpu_c()
  write(*,'(a,i4,a,i3,a,i3,a,i4)') '[rank', myrank, '] nnodes=', nn, &
       ' node_of_cpu=', node, ' nranks=', nranks

  pass_me = .true.
  nbind_ok = 0;  nbind_fail = 0

  ! ---- 1. 基线: Fortran allocate + 首触 (first-touch, 预期随机落页) ----
  allocate(b(NEL))
  b = 1.0d0
  pg = kp_probe_locality_c(c_loc(b), DEMO_BYTES, dist, MAXN)
  call report('baseline allocate(first-touch)', node, dist, pg, rate)
  deallocate(b)

  ! ---- 2. kp_alloc + c_f_pointer 1D: 核心互操作路径 ----
  p = kp_alloc_c(DEMO_BYTES)
  if (.not. c_associated(p)) then
     write(*,'(a,i4,a)') '[rank', myrank, '] FAIL: kp_alloc 返回 NULL'
     pass_me = .false.
  else
     call c_f_pointer(p, a, [NEL])
     ad1 = transfer(c_loc(a), 1_c_intptr_t)
     ad2 = transfer(p,        1_c_intptr_t)
     if (ad1 /= ad2) then
        write(*,'(a,i4,a,i0,a)') '[rank', myrank, '] FAIL: c_f_pointer 地址偏移 ', &
             ad1-ad2, ' (期望 0)'
        pass_me = .false.
     end if
     a = 2.0d0                                ! 触碰全部页
     pg = kp_probe_locality_c(p, DEMO_BYTES, dist, MAXN)
     call report('kp_alloc + c_f_pointer', node, dist, pg, rate_alloc)
     if (node < 0) then
        pass_me = .false.
     else if (rate_alloc < 95) then
        pass_me = .false.                     ! P0 判据: 本地化率 ≥95%
     end if
     call kp_free_c(p)

     ! ---- 3. 2D reshape (P1 替换大数组的形状还原路径) ----
     p = kp_alloc_c(DEMO_BYTES)
     if (c_associated(p)) then
        call c_f_pointer(p, a2, [2560, 5120]) ! 2560*5120*8B = 100MB
        a2 = 3.0d0
        pg = kp_probe_locality_c(p, DEMO_BYTES, dist, MAXN)
        call report('kp_alloc 2D reshape', node, dist, pg, rate)
        call kp_free_c(p)
     else
        write(*,'(a,i4,a)') '[rank', myrank, '] FAIL: kp_alloc(2D) 返回 NULL'
        pass_me = .false.
     end if
  end if

  ! ---- 4. 全节点逐个 kp_alloc_on_node → 拓扑盘点 ----
  do i = 0, nn-1
     pn = kp_alloc_on_node_c(NODE_BYTES, int(i, c_int))
     if (.not. c_associated(pn)) then
        write(*,'(a,i4,a,i3,a)') '[rank', myrank, '] node', i, &
             ': mbind FAIL (不可绑定/无内存)'
        nbind_fail = nbind_fail + 1
     else
        call c_f_pointer(pn, an, [NEL_NODE])
        an = 1.0d0
        pg = kp_probe_locality_c(pn, NODE_BYTES, dist, MAXN)
        rate = -1
        if (pg > 0 .and. i < MAXN) rate = dist(i+1)*100/pg
        write(*,'(a,i4,a,i3,a,i5,a,i7,a)') '[rank', myrank, '] node', i, &
             ': 放置率 ', rate, '% (pg=', pg, ')'
        nbind_ok = nbind_ok + 1
        call kp_free_c(pn)
     end if
  end do

  ! ---- 5. free 后重分配 smoke ----
  p = kp_alloc_c(1048576_c_size_t)
  if (.not. c_associated(p)) pass_me = .false.
  call kp_free_c(p)

  write(*,'(a,i4,a,l1,a,i0,a,i0,a,i0)') '[rank', myrank, '] verdict=', pass_me, &
       ' bind_ok=', nbind_ok, '/nn=', nn, ' bind_fail=', nbind_fail

  call mpi_allreduce(pass_me, pass_all, 1, mpi_logical, mpi_land, mpi_comm_world, ierr)
  if (myrank == 0) then
     if (pass_all) then
        write(*,'(a)') 'KP_DEMO_GLOBAL: PASS'
     else
        write(*,'(a)') 'KP_DEMO_GLOBAL: FAIL'
     end if
  end if
  call mpi_finalize(ierr)

contains
  subroutine report(tag, exp_node, d_, pg_, rate_out)
    character(*), intent(in) :: tag
    integer, intent(in) :: exp_node
    integer(c_int), intent(in) :: d_(MAXN)
    integer, intent(in) :: pg_
    integer, intent(out) :: rate_out
    integer :: k
    rate_out = -1
    if (pg_ <= 0) then
       write(*,'(a,i4,3a)') '[rank', myrank, '] ', trim(tag), ': probe FAIL'
       pass_me = .false.
       return
    end if
    if (exp_node >= 0 .and. exp_node < MAXN) rate_out = d_(exp_node+1)*100/pg_
    write(*,'(a,i4,2a,a,i6,a,i3,a)', advance='no') '[rank', myrank, '] ', trim(tag), &
         ': pg=', pg_, ' node', exp_node, '='
    do k = 0, MAXN-1                              ! 页数分布
       if (d_(k+1) > 0) write(*,'(i0,a,i0,a)', advance='no') k, ':', d_(k+1), ' '
    end do
    write(*,'(a,i3,a)') '-> rate=', rate_out, '%'
  end subroutine report
end program kp_demo_numa
