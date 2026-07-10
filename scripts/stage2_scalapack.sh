#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage2_scalapack.sh
#   Stage 2  — BLAS/LAPACK: re-validate the *system* OpenBLAS 0.3.32 (the
#              container-faithful serial BLAS; no source build needed, plan §2).
#   Stage 2b — ScaLAPACK 2.2.0 built FROM SOURCE against our OpenMPI 4.1.6 +
#              system OpenBLAS -> /opt/fem/scalapack. The packaged
#              libscalapack-openmpi-dev links OpenMPI 5.0, so we cannot reuse
#              it (plan §2.3). Required later by parallel MUMPS + PETSc.
#
#   Notes baked in from source inspection (would otherwise hard-fail):
#     * CMake 4.x rejects ScaLAPACK's cmake_minimum_required(3.2/2.8)
#       -> pass CMAKE_POLICY_VERSION_MINIMUM=3.5.
#     * ScaLAPACK's CMakeLists does NOT set CMAKE_Fortran_COMPILER from the MPI
#       wrapper -> we set it explicitly to our mpif90.
#     * Force system OpenBLAS via BLAS/LAPACK_LIBRARIES=-lopenblas (the dgesv
#       probe passes, so the reference LAPACK/BLAS download is skipped).
#     * gfortran-11 + BLACS/MPI interfaces need -fallow-argument-mismatch.
#
# Idempotent & checkpointed. No sudo needed (installs into $FEM_PREFIX).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage2_scalapack"
if ckpt_done "$CKPT"; then
  ok "Stage 2 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

ckpt_done "stage1_openmpi" || die "run ./stage1_openmpi.sh first (OpenMPI not built)"
stage_begin "$CKPT"
fem_prepare_dirs

# Our OpenMPI must win over any system MPI for both build and validation.
export PATH="$P_OPENMPI/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:${LD_LIBRARY_PATH:-}"
MPICC="$P_OPENMPI/bin/mpicc"
MPIF90="$P_OPENMPI/bin/mpif90"

require_cmd cmake; require_cmd make; require_cmd wget
require_cmd "$MPICC"; require_cmd "$MPIF90"

# ===========================================================================
# Stage 2 — validate system OpenBLAS (serial BLAS/LAPACK, plan §2)
# ===========================================================================
log "Stage 2 — validating system OpenBLAS (-lopenblas dgemm)"
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
cat > "$tmpd/dgemm.c" <<'EOF'
#include <stdio.h>
/* Fortran BLAS dgemm; column-major. Compute C = A*B for 2x2 identity*A. */
extern void dgemm_(const char*,const char*,const int*,const int*,const int*,
                   const double*,const double*,const int*,const double*,
                   const int*,const double*,double*,const int*);
int main(void){
  int n=2; double one=1.0,zero=0.0;
  double A[4]={1,0,0,1};            /* identity */
  double B[4]={1,2,3,4};            /* col-major */
  double C[4]={0,0,0,0};
  dgemm_("N","N",&n,&n,&n,&one,A,&n,B,&n,&zero,C,&n);
  if(C[0]==1&&C[1]==2&&C[2]==3&&C[3]==4){ printf("dgemm ok\n"); return 0; }
  printf("dgemm WRONG: %g %g %g %g\n",C[0],C[1],C[2],C[3]); return 1;
}
EOF
"$FEM_CC" "$tmpd/dgemm.c" -o "$tmpd/dgemm" -lopenblas \
  || die "cannot link against system -lopenblas (install libopenblas-dev / rerun stage0)"
"$tmpd/dgemm" | grep -q "dgemm ok" \
  && ok "system OpenBLAS dgemm validated (-lopenblas)" \
  || die "OpenBLAS dgemm produced wrong result"

# ===========================================================================
# Stage 2b — build ScaLAPACK 2.2.0 from source vs our OpenMPI + OpenBLAS
# ===========================================================================
TARBALL="scalapack-${V_SCALAPACK}.tgz"
URL="https://www.netlib.org/scalapack/${TARBALL}"
# Official netlib SHA256 for scalapack-2.2.0.tgz (verified on download).
EXPECTED_HASH="${EXPECTED_HASH:-40b9406c20735a9a3009d863318cb8d3e496fb073d201c5463df810e01ab2a57}"

cd "$FEM_SRC"
if [ ! -f "$TARBALL" ]; then
  log "Stage 2b.1 — downloading $TARBALL"
  run_logged "stage2_download" wget -O "$TARBALL" "$URL"
else
  log "Stage 2b.1 — $TARBALL already present, skipping download"
fi

VERIFY="${VERIFY:-1}"
if [ "$VERIFY" = "1" ]; then
  log "Stage 2b.1 — verifying $TARBALL with sha256sum"
  actual="$(sha256sum "$TARBALL" | awk '{print $1}')"
  if [ "${actual,,}" = "${EXPECTED_HASH,,}" ]; then
    ok "checksum verified (sha256)"
  else
    die "checksum mismatch (sha256)\n  expected: $EXPECTED_HASH\n  actual:   $actual"
  fi
else
  warn "checksum verification skipped (VERIFY=0)"
fi

SRCDIR="$FEM_SRC/scalapack-${V_SCALAPACK}"
if [ ! -f "$SRCDIR/CMakeLists.txt" ]; then
  log "Stage 2b.2 — extracting"
  run_logged "stage2_extract" tar -xzf "$TARBALL" -C "$FEM_SRC"
else
  log "Stage 2b.2 — source tree already extracted, skipping"
fi

# CMake 4.x compatibility for the old cmake_minimum_required in this project
# (also propagated to any nested cmake invocations via the environment).
export CMAKE_POLICY_VERSION_MINIMUM=3.5

BUILDDIR="$FEM_BUILD/scalapack-${V_SCALAPACK}"
mkdir -p "$BUILDDIR"; cd "$BUILDDIR"
if [ ! -f CMakeCache.txt ]; then
  log "Stage 2b.3 — configuring ScaLAPACK $V_SCALAPACK (gcc-11 + our OpenMPI + OpenBLAS)"
  run_logged "stage2_configure" cmake "$SRCDIR" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_INSTALL_PREFIX="$P_SCALAPACK" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=ON \
    -DCMAKE_C_COMPILER="$MPICC" \
    -DCMAKE_Fortran_COMPILER="$MPIF90" \
    -DMPI_C_COMPILER="$MPICC" \
    -DMPI_Fortran_COMPILER="$MPIF90" \
    -DBLAS_LIBRARIES="-lopenblas" \
    -DLAPACK_LIBRARIES="-lopenblas" \
    -DCMAKE_Fortran_FLAGS="$FEM_FCFLAGS_LEGACY" \
    -DSCALAPACK_BUILD_TESTS=OFF
else
  log "Stage 2b.3 — already configured, skipping"
fi

# --- build & install -------------------------------------------------------
log "Stage 2b.4 — building (-j$FEM_NPROC)"
run_logged "stage2_make" cmake --build . -j"$FEM_NPROC"
log "Stage 2b.4 — installing to $P_SCALAPACK"
run_logged "stage2_install" cmake --install .

# ===========================================================================
# Stage 2b — validation: link + run BLACS grid + ScaLAPACK numroc on 4 ranks
# ===========================================================================
log "Stage 2b.5 — validating ScaLAPACK install"
LIBDIR="$P_SCALAPACK/lib"
[ -f "$LIBDIR/libscalapack.so" ] || [ -f "$LIBDIR/libscalapack.a" ] \
  || die "libscalapack not found under $LIBDIR"
export LD_LIBRARY_PATH="$LIBDIR:$LD_LIBRARY_PATH"

cat > "$tmpd/sltest.f90" <<'EOF'
program sltest
  implicit none
  integer :: iam, nprocs, isys, ictxt, nprow, npcol, myrow, mycol, nloc
  integer, external :: numroc          ! pulls in a ScaLAPACK tool symbol
  call blacs_pinfo(iam, nprocs)
  if (nprocs < 4) then
     if (iam == 0) print '(A,I0)', 'ERROR need >=4 ranks, got ', nprocs
     call blacs_exit(0); stop 1
  end if
  nprow = 2; npcol = 2
  call blacs_get(-1, 0, isys)
  ictxt = isys
  call blacs_gridinit(ictxt, 'Row-major', nprow, npcol)
  call blacs_gridinfo(ictxt, nprow, npcol, myrow, mycol)
  ! local row count of a 100-row / block-size-16 distribution on this grid
  nloc = numroc(100, 16, myrow, 0, nprow)
  write(*,'(A,I0,A,I0,A,I0,A,I0)') 'rank ', iam, ' grid(', myrow, ',', mycol, &
        ') local_rows=', nloc
  call blacs_gridexit(ictxt)
  call blacs_exit(0)
end program sltest
EOF
"$MPIF90" "$tmpd/sltest.f90" -o "$tmpd/sltest" \
  -L"$LIBDIR" -lscalapack -lopenblas \
  || die "cannot link a program against -lscalapack (see $STAGE_LOG)"
"$P_OPENMPI/bin/mpirun" --oversubscribe -np 4 "$tmpd/sltest" \
  | tee -a "$FEM_LOGS/stage2_run.log"
if [ "$(grep -c 'grid(' "$FEM_LOGS/stage2_run.log")" -ge 4 ]; then
  ok "ScaLAPACK/BLACS 2x2 grid + numroc ran on 4 ranks over our OpenMPI"
else
  die "ScaLAPACK BLACS grid test did not report 4 ranks — see $FEM_LOGS/stage2_run.log"
fi

stage_end "$CKPT"
ok "Stage 2 complete. System OpenBLAS validated; ScaLAPACK $V_SCALAPACK at $P_SCALAPACK"
log "Next: Stage 3 (METIS 5.1.0_aster4 / ParMETIS 4.0.3_aster3 / SCOTCH 7.0.4, 32-bit)."
