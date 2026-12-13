! mod_kpcommon.F - Fortran wrapper for libkpcommon (Kunpeng platform common library)
!
! ROMS/Utility/mod_kpcommon.F
! libkpcommon memory-NUMA feature: kp_alloc_hbm places pages on the HBM node
! paired with the current CPU node (DDR node + KP_HBM_NODE_OFFSET=16, flat
! topology node0-15 DDR <-> node16-31 HBM).  Automatic fallback to DDR on
! any failure (capacity / mbind / topology) - never fails, only degrades.
! See docs/libkpcommon_design.md.
!
! Usage at a ROMS allocation site (halo bounds kept by pointer remapping):
!
!   real(r8), pointer :: tclima1d(:)
!   real(r8), pointer :: tclima(:,:)
!   tclima1d => kp_alloc_hbm_r8 (nelm)          ! rank-1, lower bound 1
!   tclima(-2:N+3,0:N+1) => tclima1d            ! remap to tile bounds
!   ...
!   call kp_free_r8 (tclima1d)                  ! free via the rank-1 pointer
!
! Keep the rank-1 pointer around for freeing - the C side reads the
! allocation size from a 16-byte header located before the user area.

      module mod_kpcommon
!
      use mod_kinds, only: r8
      use iso_c_binding
      implicit none
!
      private
      public  :: kp_alloc_hbm_r8      ! HBM-paired allocation (r8 elements)
      public  :: kp_free_r8           ! free (single arg, size from header)
      public  :: kp_probe_hbm_r8      ! fraction of pages on paired HBM node
      public  :: kp_node_of_cpu       ! NUMA node of current CPU
      public  :: kp_hbm_node_of       ! DDR node -> paired HBM node
!
!-----------------------------------------------------------------------
!  bind(C) thin interfaces, mirror of Lib/libkpcommon/include/kpcommon.h
!-----------------------------------------------------------------------
!
      interface
        function kp_alloc_hbm_c (n) bind (C, name='kp_alloc_hbm')
          import c_size_t, c_ptr
          integer(c_size_t), value :: n
          type(c_ptr) :: kp_alloc_hbm_c
        end function kp_alloc_hbm_c
!
        subroutine kp_free_c (p) bind (C, name='kp_free')
          import c_ptr
          type(c_ptr), value :: p
        end subroutine kp_free_c
!
        function kp_node_of_cpu_c () bind (C, name='kp_node_of_cpu')
          import c_int
          integer(c_int) :: kp_node_of_cpu_c
        end function kp_node_of_cpu_c
!
        function kp_hbm_node_of_c (node) bind (C, name='kp_hbm_node_of')
          import c_int
          integer(c_int), value :: node
          integer(c_int) :: kp_hbm_node_of_c
        end function kp_hbm_node_of_c
!
        function kp_probe_locality_c (p, nbytes, per_node, max_nodes)   &
   &                 bind (C, name='kp_probe_locality')
          import c_ptr, c_size_t, c_int
          type(c_ptr), value :: p
          integer(c_size_t), value :: nbytes
          integer(c_int) :: per_node(*)
          integer(c_int), value :: max_nodes
          integer(c_int) :: kp_probe_locality_c
        end function kp_probe_locality_c
      end interface
!
      interface kp_alloc_hbm_r8
        module procedure kp_alloc_hbm_r8_1d
        module procedure kp_alloc_hbm_r8_2d
        module procedure kp_alloc_hbm_r8_3d
      end interface
!
      interface kp_free_r8
        module procedure kp_free_r8_1d
        module procedure kp_free_r8_2d
        module procedure kp_free_r8_3d
      end interface
!
      contains
!
!***********************************************************************
!  Allocate n elements of real(r8) on the paired HBM node (DDR on any  !
!  failure).  Rank-1 result, lower bound 1.  Kind-agnostic byte count  !
!  (storage_size) - correct for both 32-bit and 64-bit ROMS builds.    !
!***********************************************************************
!
      function kp_alloc_hbm_r8_1d (n) result (p)
        implicit none
        integer, intent(in) :: n
        real(r8), pointer :: p(:)
        type(c_ptr) :: cp
        integer(c_size_t) :: nbytes
!
        nullify (p)
        if (n <= 0) return
        nbytes = int(n, c_size_t) * int(storage_size(1.0_r8) / 8,       &
   &                                    c_size_t)
        cp = kp_alloc_hbm_c (nbytes)
        if (.not. c_associated(cp)) return
        call c_f_pointer (cp, p, (/ n /))
!
        return
      end function kp_alloc_hbm_r8_1d
!
!***********************************************************************
!  Rank-2 / rank-3 variants, lower bound 1 (remap at call site if the  !
!  array needs halo bounds).                                           !
!***********************************************************************
!
      function kp_alloc_hbm_r8_2d (n1, n2) result (p)
        implicit none
        integer, intent(in) :: n1, n2
        real(r8), pointer :: p(:,:)
        type(c_ptr) :: cp
        integer(c_size_t) :: nbytes
!
        nullify (p)
        if (n1 <= 0 .or. n2 <= 0) return
        nbytes = int(n1, c_size_t) * int(n2, c_size_t) *                &
   &             int(storage_size(1.0_r8) / 8, c_size_t)
        cp = kp_alloc_hbm_c (nbytes)
        if (.not. c_associated(cp)) return
        call c_f_pointer (cp, p, (/ n1, n2 /))
!
        return
      end function kp_alloc_hbm_r8_2d
!
      function kp_alloc_hbm_r8_3d (n1, n2, n3) result (p)
        implicit none
        integer, intent(in) :: n1, n2, n3
        real(r8), pointer :: p(:,:,:)
        type(c_ptr) :: cp
        integer(c_size_t) :: nbytes
!
        nullify (p)
        if (n1 <= 0 .or. n2 <= 0 .or. n3 <= 0) return
        nbytes = int(n1, c_size_t) * int(n2, c_size_t) *                &
   &             int(n3, c_size_t) *                                   &
   &             int(storage_size(1.0_r8) / 8, c_size_t)
        cp = kp_alloc_hbm_c (nbytes)
        if (.not. c_associated(cp)) return
        call c_f_pointer (cp, p, (/ n1, n2, n3 /))
!
        return
      end function kp_alloc_hbm_r8_3d
!
!***********************************************************************
!  Free - size comes from the 16-byte C header, single argument.       !
!***********************************************************************
!
      subroutine kp_free_r8_1d (p)
        implicit none
        real(r8), pointer :: p(:)
!
        if (associated(p)) then
          call kp_free_c (c_loc(p(lbound(p, 1))))
          nullify (p)
        end if
!
        return
      end subroutine kp_free_r8_1d
!
      subroutine kp_free_r8_2d (p)
        implicit none
        real(r8), pointer :: p(:,:)
!
        if (associated(p)) then
          call kp_free_c (c_loc(p(lbound(p, 1), lbound(p, 2))))
          nullify (p)
        end if
!
        return
      end subroutine kp_free_r8_2d
!
      subroutine kp_free_r8_3d (p)
        implicit none
        real(r8), pointer :: p(:,:,:)
!
        if (associated(p)) then
          call kp_free_c (c_loc(p(lbound(p, 1), lbound(p, 2),           &
   &                                 lbound(p, 3))))
          nullify (p)
        end if
!
        return
      end subroutine kp_free_r8_3d
!
!***********************************************************************
!  Fraction of pages [0,1] currently on the HBM node paired with the   !
!  CPU node of the calling task.  -1 on any failure (topology, probe). !
!  P1 iteration criterion: probe at runtime, expect close to 1.0.      !
!***********************************************************************
!
      function kp_probe_hbm_r8 (p, n) result (frac)
        implicit none
        integer, intent(in) :: n
        real(r8), pointer, intent(in) :: p(:)
        real(r8) :: frac
        integer(c_int) :: per_node(0:63)
        integer(c_int) :: hbm
        integer(c_size_t) :: nbytes
        integer :: total
!
        frac = -1.0_r8
        if (.not. associated(p)) return
        if (n <= 0) return
        per_node = 0
        nbytes = int(n, c_size_t) * int(storage_size(1.0_r8) / 8,       &
   &                                    c_size_t)
        total = kp_probe_locality_c (c_loc(p(lbound(p, 1))), nbytes,    &
   &                                 per_node, int(64, c_int))
        if (total <= 0) return
        hbm = kp_hbm_node_of_c (kp_node_of_cpu_c ())
        if (hbm < 0 .or. hbm > 63) return
!
        frac = real(per_node(hbm), r8) / real(total, r8)
!
        return
      end function kp_probe_hbm_r8
!
!***********************************************************************
!  Thin integer wrappers for logging (rank -> node printout, etc.).    !
!***********************************************************************
!
      function kp_node_of_cpu () result (node)
        implicit none
        integer :: node
!
        node = kp_node_of_cpu_c ()
!
        return
      end function kp_node_of_cpu
!
      function kp_hbm_node_of (node) result (hbm)
        implicit none
        integer, intent(in) :: node
        integer :: hbm
!
        hbm = kp_hbm_node_of_c (int(node, c_int))
!
        return
      end function kp_hbm_node_of
!
      end module mod_kpcommon
