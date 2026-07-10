#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage3_partitioners.sh
#   Graph partitioners, built to EXACTLY match the salome_meca 2024 container
#   (verified spec in build-plan.md §2.4). The `_aster` prerequisite sources are
#   access-gated (repo 403) and the container keeps only built binaries, so we
#   reproduce from VANILLA upstream compiled with gcc-11 + our OpenMPI:
#
#     3.1 METIS   5.1.0  -> /opt/fem/metis     (idx_t 64-bit, real_t 32-bit)
#     3.2 ParMETIS 4.0.3 -> /opt/fem/parmetis  (idx_t 64-bit, vs our OpenMPI)
#     3.3 SCOTCH  7.0.4  -> /opt/fem/scotch     (SCOTCH_Num/Idx 64-bit, esmumps)
#
#   Container-confirmed facts baked in:
#     * 64-bit integers everywhere here (NOT 32-bit): METIS IDXTYPEWIDTH=64,
#       REALTYPEWIDTH=32; SCOTCH -DINTSIZE64 -DIDXSIZE64.
#     * SCOTCH built from the container's exact Makefile.inc (gcc->gcc-11).
#     * CMake 4.x rejects METIS/ParMETIS cmake_minimum_required(2.8) ->
#       CMAKE_POLICY_VERSION_MINIMUM=3.5.
#     * SCOTCH lib link order: esmumps scotch scotcherr ptscotch ptscotcherr.
#       The 'scotchmetis' variant is FORBIDDEN for code_aster (FICHE 016627) —
#       we do not install/link it.
#
# Idempotent & checkpointed. No sudo (installs into $FEM_PREFIX).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage3_partitioners"
if ckpt_done "$CKPT"; then
  ok "Stage 3 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

ckpt_done "stage2_scalapack" || die "run ./stage2_scalapack.sh first"
stage_begin "$CKPT"
fem_prepare_dirs

# Our OpenMPI must win over any system MPI.
export PATH="$P_OPENMPI/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:${LD_LIBRARY_PATH:-}"
MPICC="$P_OPENMPI/bin/mpicc"
MPICXX="$P_OPENMPI/bin/mpicxx"
# CMake 4.x compatibility for old projects (propagates to nested cmake too).
export CMAKE_POLICY_VERSION_MINIMUM=3.5

require_cmd cmake; require_cmd make; require_cmd "$FEM_CC"; require_cmd "$MPICC"
require_cmd flex; require_cmd bison

# fetch_verify <file> <url> <sha256>  — download if missing, then checksum.
fetch_verify() {
  local f="$1" url="$2" want="$3"
  cd "$FEM_SRC"
  if [ ! -f "$f" ]; then
    log "downloading $f"
    run_logged "stage3_dl_$f" wget -O "$f" "$url"
  fi
  if [ "${VERIFY:-1}" = "1" ]; then
    local got; got="$(sha256sum "$f" | awk '{print $1}')"
    [ "${got,,}" = "${want,,}" ] || die "checksum mismatch for $f\n  expected: $want\n  actual:   $got"
    ok "checksum verified: $f"
  fi
}

# ===========================================================================
# 3.1 METIS 5.1.0  (idx_t 64-bit, real_t 32-bit, shared)
# ===========================================================================
if [ ! -f "$P_METIS/lib/libmetis.so" ]; then
  log "Stage 3.1 — METIS $V_METIS"
  fetch_verify "metis-${V_METIS}.tar.gz" \
    "https://src.fedoraproject.org/repo/pkgs/metis/metis-5.1.0.tar.gz/5465e67079419a69e0116de24fce58fe/metis-5.1.0.tar.gz" \
    "76faebe03f6c963127dbb73c13eab58c9a3faeae48779f049066a21c087c5db2"
  MSRC="$FEM_SRC/metis-${V_METIS}"
  [ -f "$MSRC/include/metis.h" ] || run_logged "stage3_metis_extract" tar -xzf "metis-${V_METIS}.tar.gz" -C "$FEM_SRC"
  # Force 64-bit index / 32-bit real (reproduces the _aster4 default).
  sed -i 's/^#define IDXTYPEWIDTH .*/#define IDXTYPEWIDTH 64/'  "$MSRC/include/metis.h"
  sed -i 's/^#define REALTYPEWIDTH .*/#define REALTYPEWIDTH 32/' "$MSRC/include/metis.h"
  MBUILD="$FEM_BUILD/metis-${V_METIS}"; rm -rf "$MBUILD"
  run_logged "stage3_metis_cmake" cmake -S "$MSRC" -B "$MBUILD" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DGKLIB_PATH="$MSRC/GKlib" \
    -DSHARED=1 \
    -DCMAKE_C_COMPILER="$FEM_CC" \
    -DCMAKE_CXX_COMPILER="$FEM_CXX" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$P_METIS"
  run_logged "stage3_metis_make"    cmake --build "$MBUILD" -j"$FEM_NPROC"
  run_logged "stage3_metis_install" cmake --install "$MBUILD"
  ok "METIS installed at $P_METIS"
else
  log "Stage 3.1 — METIS already installed, skipping"
fi

# ===========================================================================
# 3.2 ParMETIS 4.0.3  (idx_t 64-bit, vs our OpenMPI, shared)
# ===========================================================================
if [ ! -f "$P_PARMETIS/lib/libparmetis.so" ]; then
  log "Stage 3.2 — ParMETIS $V_PARMETIS"
  fetch_verify "parmetis-${V_PARMETIS}.tar.gz" \
    "https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/parmetis/4.0.3-7build1/parmetis_4.0.3.orig.tar.gz" \
    "f2d9a231b7cf97f1fee6e8c9663113ebf6c240d407d3c118c55b3633d6be6e5f"
  PSRC="$FEM_SRC/parmetis-${V_PARMETIS}"
  [ -f "$PSRC/include/parmetis.h" ] || run_logged "stage3_parmetis_extract" tar -xzf "parmetis-${V_PARMETIS}.tar.gz" -C "$FEM_SRC"
  # Match METIS int widths in the bundled metis used by ParMETIS.
  sed -i 's/^#define IDXTYPEWIDTH .*/#define IDXTYPEWIDTH 64/'  "$PSRC/metis/include/metis.h"
  sed -i 's/^#define REALTYPEWIDTH .*/#define REALTYPEWIDTH 32/' "$PSRC/metis/include/metis.h"
  PBUILD="$FEM_BUILD/parmetis-${V_PARMETIS}"; rm -rf "$PBUILD"
  run_logged "stage3_parmetis_cmake" cmake -S "$PSRC" -B "$PBUILD" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DGKLIB_PATH="$PSRC/metis/GKlib" \
    -DMETIS_PATH="$PSRC/metis" \
    -DSHARED=1 \
    -DCMAKE_C_COMPILER="$MPICC" \
    -DCMAKE_CXX_COMPILER="$MPICXX" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$P_PARMETIS"
  run_logged "stage3_parmetis_make"    cmake --build "$PBUILD" -j"$FEM_NPROC"
  run_logged "stage3_parmetis_install" cmake --install "$PBUILD"
  ok "ParMETIS installed at $P_PARMETIS"
else
  log "Stage 3.2 — ParMETIS already installed, skipping"
fi

# ===========================================================================
# 3.3 SCOTCH 7.0.4  (SCOTCH_Num/Idx 64-bit, container Makefile.inc, esmumps)
# ===========================================================================
if [ ! -f "$P_SCOTCH/lib/libesmumps.so" ]; then
  log "Stage 3.3 — SCOTCH $V_SCOTCH"
  fetch_verify "scotch-${V_SCOTCH}.tar.gz" \
    "https://gitlab.inria.fr/scotch/scotch/-/archive/v${V_SCOTCH}/scotch-v${V_SCOTCH}.tar.gz" \
    "8ef4719d6a3356e9c4ca7fefd7e2ac40deb69779a5c116f44da75d13b3d2c2c3"
  SSRC="$FEM_SRC/scotch-v${V_SCOTCH}"
  [ -f "$SSRC/src/Makefile" ] || run_logged "stage3_scotch_extract" tar -xzf "scotch-${V_SCOTCH}.tar.gz" -C "$FEM_SRC"
  # Container's exact Makefile.inc, with gcc -> gcc-11 for the serial/archive
  # steps; CCP/CCD stay mpicc (our OpenMPI is first on PATH).
  cat > "$SSRC/src/Makefile.inc" <<EOF
EXE		=
LIB		= .so
OBJ		= .o
MAKE		= make
AR		= ${FEM_CC}
ARFLAGS		= -shared -o
CAT		= cat
CCS		= ${FEM_CC}
CCP		= mpicc
CCD		= mpicc
CFLAGS		= -Wl,--no-as-needed -DINTSIZE64 -O3 -fPIC -DCOMMON_FILE_COMPRESS_GZ -DCOMMON_PTHREAD -DCOMMON_PTHREAD_AFFINITY_LINUX -DCOMMON_RANDOM_FIXED_SEED -DSCOTCH_MPI_ASYNC_COLL -DSCOTCH_RENAME -Drestrict=__restrict -DIDXSIZE64
CLIBFLAGS	= -shared -fPIC
LDFLAGS		= -lz -lm -lrt -pthread -Xlinker --no-as-needed
CP		= cp
FLEX		= flex
LN		= ln
MKDIR		= mkdir -p
MV		= mv
RANLIB		= echo
BISON		= bison
EOF
  # SCOTCH parallel make is race-prone; build targets serially (it is fast).
  cd "$SSRC/src"
  run_logged "stage3_scotch_clean"     make realclean
  run_logged "stage3_scotch_scotch"    make scotch
  run_logged "stage3_scotch_ptscotch"  make ptscotch
  run_logged "stage3_scotch_esmumps"   make esmumps
  run_logged "stage3_scotch_ptesmumps" make ptesmumps
  rm -rf "$P_SCOTCH"; mkdir -p "$P_SCOTCH"
  run_logged "stage3_scotch_install"   make install prefix="$P_SCOTCH"
  ok "SCOTCH installed at $P_SCOTCH"
else
  log "Stage 3.3 — SCOTCH already installed, skipping"
fi

# ===========================================================================
# 3.4 validation — presence, integer widths, and functional runs
# ===========================================================================
log "Stage 3.4 — validating partitioners"
export LD_LIBRARY_PATH="$P_METIS/lib:$P_PARMETIS/lib:$P_SCOTCH/lib:$LD_LIBRARY_PATH"
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT

# -- presence --
for f in "$P_METIS/lib/libmetis.so" "$P_METIS/include/metis.h" "$P_METIS/bin/gpmetis" \
         "$P_PARMETIS/lib/libparmetis.so" "$P_PARMETIS/include/parmetis.h" \
         "$P_SCOTCH/lib/libscotch.so" "$P_SCOTCH/lib/libptscotch.so" \
         "$P_SCOTCH/lib/libesmumps.so" "$P_SCOTCH/include/scotch.h" \
         "$P_SCOTCH/include/ptscotch.h"; do
  [ -e "$f" ] || die "expected artifact missing: $f"
done
ok "all expected artifacts present"

# -- METIS int widths (idx_t must be 8, real_t must be 4) --
cat > "$tmpd/m.c" <<'EOF'
#include <stdio.h>
#include <metis.h>
int main(void){ printf("idx=%zu real=%zu\n",sizeof(idx_t),sizeof(real_t));
  return (sizeof(idx_t)==8 && sizeof(real_t)==4)?0:1; }
EOF
"$FEM_CC" "$tmpd/m.c" -I"$P_METIS/include" -L"$P_METIS/lib" -lmetis -o "$tmpd/m" \
  || die "cannot link against -lmetis"
"$tmpd/m" && ok "METIS idx_t=8 real_t=4 (64-bit index confirmed)" \
  || die "METIS integer widths do NOT match container (need idx_t=8, real_t=4)"

# -- ParMETIS int width (idx_t must be 8) --
cat > "$tmpd/p.c" <<'EOF'
#include <stdio.h>
#include <mpi.h>
#include <parmetis.h>
int main(void){ printf("idx=%zu\n",sizeof(idx_t)); return sizeof(idx_t)==8?0:1; }
EOF
"$MPICC" "$tmpd/p.c" -I"$P_PARMETIS/include" -I"$P_METIS/include" \
  -L"$P_PARMETIS/lib" -L"$P_METIS/lib" -lparmetis -lmetis -o "$tmpd/p" \
  || die "cannot link against -lparmetis"
"$tmpd/p" && ok "ParMETIS idx_t=8 (64-bit index confirmed)" \
  || die "ParMETIS integer width does NOT match container (need idx_t=8)"

# -- SCOTCH int widths (SCOTCH_Num and SCOTCH_Idx must be 8) --
cat > "$tmpd/s.c" <<'EOF'
#include <stdio.h>
#include <stdint.h>
#include <scotch.h>
int main(void){ SCOTCH_Num n; SCOTCH_Idx i;
  printf("num=%zu idx=%zu\n",sizeof(n),sizeof(i));
  return (sizeof(n)==8 && sizeof(i)==8)?0:1; }
EOF
"$FEM_CC" "$tmpd/s.c" -I"$P_SCOTCH/include" -L"$P_SCOTCH/lib" \
  -lscotch -lscotcherr -lz -lm -lrt -pthread -o "$tmpd/s" \
  || die "cannot link against -lscotch"
"$tmpd/s" && ok "SCOTCH_Num=8 SCOTCH_Idx=8 (64-bit confirmed)" \
  || die "SCOTCH integer widths do NOT match container (need 8/8)"

# -- METIS functional: partition a 4-node cycle into 2 parts --
cat > "$tmpd/cycle.graph" <<'EOF'
4 4
2 4
1 3
2 4
1 3
EOF
"$P_METIS/bin/gpmetis" "$tmpd/cycle.graph" 2 >/dev/null 2>&1 \
  && [ -f "$tmpd/cycle.graph.part.2" ] \
  && ok "gpmetis partitioned a sample graph" \
  || die "gpmetis functional test failed"

# -- PT-SCOTCH functional: init a distributed graph over our OpenMPI (2 ranks) --
cat > "$tmpd/pt.c" <<'EOF'
#include <mpi.h>
#include <stdio.h>
#include <stdint.h>
#include <ptscotch.h>
int main(int argc,char**argv){
  int rank; MPI_Init(&argc,&argv);
  MPI_Comm_rank(MPI_COMM_WORLD,&rank);
  SCOTCH_Dgraph g;
  int rc = SCOTCH_dgraphInit(&g, MPI_COMM_WORLD);
  if(rank==0) printf("ptscotch dgraphInit rc=%d ver=%d.%d.%d\n",
                     rc, SCOTCH_VERSION, SCOTCH_RELEASE, SCOTCH_PATCHLEVEL);
  SCOTCH_dgraphExit(&g);
  MPI_Finalize(); return rc;
}
EOF
"$MPICC" "$tmpd/pt.c" -I"$P_SCOTCH/include" -L"$P_SCOTCH/lib" \
  -lptscotch -lscotch -lptscotcherr -lscotcherr -lz -lm -lrt -pthread -o "$tmpd/pt" \
  || die "cannot link against -lptscotch (PT-SCOTCH)"
"$P_OPENMPI/bin/mpirun" --oversubscribe -np 2 "$tmpd/pt" | tee -a "$FEM_LOGS/stage3_run.log"
grep -q "dgraphInit rc=0 ver=7.0.4" "$FEM_LOGS/stage3_run.log" \
  && ok "PT-SCOTCH 7.0.4 initialised a distributed graph over our OpenMPI" \
  || die "PT-SCOTCH runtime test failed — see $FEM_LOGS/stage3_run.log"

stage_end "$CKPT"
ok "Stage 3 complete. METIS/ParMETIS/SCOTCH (64-bit) installed under $FEM_PREFIX"
log "Next: Stage 4 (MUMPS $V_MUMPS vs OpenMPI+OpenBLAS+ScaLAPACK+ParMETIS+SCOTCH)."
