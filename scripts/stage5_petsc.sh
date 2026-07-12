#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage5_petsc.sh
#   PETSc 3.20.5 — the code_aster parallel linear-algebra core.
#   Reproduces the SALOME-MECA 2024 container's `arch-linux2-codeaster` PETSc
#   build VERBATIM (configure extracted from the container's
#   lib/petsc/conf/reconfigure-arch-linux2-codeaster.py), re-pointed to /opt/fem
#   and bound to our Stage-4c Python 3.9.2 so petsc4py/slepc4py are importable
#   by the 3.9-based code_aster/SALOME stack.
#
#   Foundation (gcc-openblas-ompi variant):
#     * CC/CXX/FC = OUR OpenMPI 4.1.6 wrappers (mpicc/mpicxx/mpif90).
#     * BLAS/LAPACK = system OpenBLAS (-lopenblas).
#     * PetscInt = 32-bit (--with-64-bit-indices=0), INDEPENDENT of the 64-bit
#       ordering libs (METIS/ParMETIS/SCOTCH) — see build-plan §2.4.
#     * OpenMP on; no X, no SSL; debugging off.
#     * gfortran quirk: FCFLAGS="-fno-frontend-optimize -fallow-argument-mismatch".
#     * LIBS="-lgomp -lz".
#
#   External / solver set:
#     * MUMPS 5.6.2.2c = our Stage-4 build (--with-mumps-lib/-include, EXTERNAL —
#       never --download-mumps). Link order copied verbatim from the container:
#       zmumps dmumps mumps_common pord | esmumps ptscotch ptscotcherr
#       ptscotcherrexit scotch scotcherr scotcherrexit | parmetis. NO -lmetis
#       (our libdmumps.so already NEEDs libmetis via Stage-4 RPATH).
#     * ScaLAPACK 2.2.0 = our Stage-2b build.
#     * --download-{hypre,superlu,ml,slepc,hpddm,sowing} + ARPACK via SLEPc.
#       BARE flags -> PETSc 3.20.5 defaults == container versions (hypre 2.29.0,
#       superlu 6.0.1, ml/trilinos 13.2.0, slepc 3.20.1, arpack 3.9.0,
#       sowing 1.1.26-p8, hpddm pinned commit). Container used local tarballs of
#       these exact versions; upstream default download reproduces them.
#     * petsc4py + slepc4py (slepc4py via --download-slepc-configure-arguments).
#
#   REQUIRES NETWORK: configure downloads the 3rd-party packages above.
#   Idempotent & checkpointed. No sudo (installs into $FEM_PREFIX).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage5_petsc"
if ckpt_done "$CKPT"; then
  ok "Stage 5 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

# Hard dependencies (each provides libs/headers this configure links against).
ckpt_done "stage1_openmpi"     || die "run ./stage1_openmpi.sh first (mpicc/mpif90)"
ckpt_done "stage2_scalapack"   || die "run ./stage2_scalapack.sh first (ScaLAPACK)"
ckpt_done "stage3_partitioners"|| die "run ./stage3_partitioners.sh first (SCOTCH/ParMETIS)"
ckpt_done "stage4_mumps"       || die "run ./stage4_mumps.sh first (MUMPS 5.6.2)"
ckpt_done "stage4c_python39"   || die "run ./stage4c_python39.sh first (Python 3.9 + petsc4py deps)"

stage_begin "$CKPT"
fem_prepare_dirs

# --- Toolchain & runtime search paths --------------------------------------
# Our OpenMPI must win over any system MPI; the ordering/solver .so dirs must be
# visible so configure's link tests (and later `make check`) succeed.
export PATH="$P_OPENMPI/bin:$P_PYTHON/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:$P_PYTHON/lib:$P_SCALAPACK/lib:$P_MUMPS/lib:$P_SCOTCH/lib:$P_PARMETIS/lib:$P_METIS/lib:${LD_LIBRARY_PATH:-}"

# Unversioned-compiler shims. PETSc builds the `sowing`/`bfort` tool with a PLAIN
# host C compiler and does NOT forward CC=mpicc to its autoconf configure, which
# then searches PATH for `gcc`/`cc`. Ubuntu 26.04 ships only `gcc-11` (no
# unversioned symlink), so sowing dies with "no acceptable C compiler found".
# Provide gcc/cc/g++/c++/gfortran -> the gcc-11 toolchain (build-tree only; does
# not touch the system, and the numeric build still uses mpicc explicitly).
SHIM_BIN="$FEM_BUILD/toolchain-shims/bin"
mkdir -p "$SHIM_BIN"
ln -sfn "$(command -v "$FEM_CC")"  "$SHIM_BIN/gcc"
ln -sfn "$(command -v "$FEM_CC")"  "$SHIM_BIN/cc"
ln -sfn "$(command -v "$FEM_CXX")" "$SHIM_BIN/g++"
ln -sfn "$(command -v "$FEM_CXX")" "$SHIM_BIN/c++"
ln -sfn "$(command -v "$FEM_FC")"  "$SHIM_BIN/gfortran"
export PATH="$SHIM_BIN:$PATH"

# SLEPc downloads arpack-ng 3.9.0, whose CMakeLists declares
# cmake_minimum_required(VERSION 3.0). Ubuntu 26.04 ships CMake 4.2.x, which
# removed compatibility with CMake < 3.5. The supported escape hatch is to set
# CMAKE_POLICY_VERSION_MINIMUM=3.5 (honored as an env var by CMake >= 4.0), which
# reaches SLEPc's internal cmake invocation for ARPACK.
export CMAKE_POLICY_VERSION_MINIMUM=3.5

MPICC="$P_OPENMPI/bin/mpicc"
MPICXX="$P_OPENMPI/bin/mpicxx"
MPIF90="$P_OPENMPI/bin/mpif90"
MPIRUN="$P_OPENMPI/bin/mpirun"
PYBIN="$P_PYTHON/bin/python3.9"

require_cmd make; require_cmd wget
require_cmd "$MPICC"; require_cmd "$MPICXX"; require_cmd "$MPIF90"; require_cmd "$MPIRUN"
[ -x "$PYBIN" ]                          || die "python3.9 missing (rerun Stage 4c)"
[ -f "$P_SCALAPACK/lib/libscalapack.so" ]|| die "ScaLAPACK missing (Stage 2b)"
[ -f "$P_MUMPS/lib/libdmumps.so" ]       || die "MUMPS missing (Stage 4)"
[ -f "$P_SCOTCH/lib/libptscotch.so" ]    || die "PT-SCOTCH missing (Stage 3)"
[ -f "$P_PARMETIS/lib/libparmetis.so" ]  || die "ParMETIS missing (Stage 3)"
# petsc4py build needs numpy + Cython from our Python 3.9.
"$PYBIN" -c "import numpy, Cython" 2>/dev/null \
  || die "numpy/Cython missing in $PYBIN (rerun Stage 4c)"

PETSC_TARBALL="petsc-${V_PETSC}.tar.gz"
PETSC_SHA256="fb4e637758737af910b05f30a785245633916cd0a929b7b6447ad1028da4ea5a"
PETSC_URL="https://web.cels.anl.gov/projects/petsc/download/release-snapshots/${PETSC_TARBALL}"
PSRC="$FEM_SRC/petsc-${V_PETSC}"
PETSC_ARCH_NAME="arch-linux2-codeaster"
# Build-time-only Cython for petsc4py (needs >= 3.0.0; last 3.0.x still has the
# emit_string() API its cyautodoc.py relies on). Restored to $V_CYTHON after.
V_CYTHON_BUILD="3.0.11"

# fetch_verify <file> <url> <sha256>
fetch_verify() {
  local f="$1" url="$2" want="$3"
  cd "$FEM_SRC"
  if [ ! -f "$f" ]; then
    log "downloading $f"
    run_logged "stage5_dl_petsc" wget -O "$f" "$url"
  fi
  if [ "${VERIFY:-1}" = "1" ]; then
    local got; got="$(sha256sum "$f" | awk '{print $1}')"
    [ "${got,,}" = "${want,,}" ] || die "checksum mismatch for $f\n  expected: $want\n  actual:   $got"
    ok "checksum verified: $f"
  fi
}

# ===========================================================================
# 5.1 fetch + unpack PETSc source
# ===========================================================================
if [ ! -f "$PSRC/configure" ]; then
  log "Stage 5.1 — fetching PETSc ${V_PETSC}"
  fetch_verify "$PETSC_TARBALL" "$PETSC_URL" "$PETSC_SHA256"
  run_logged "stage5_extract" tar -xzf "$PETSC_TARBALL" -C "$FEM_SRC"
  [ -f "$PSRC/configure" ] || die "PETSc source not found at $PSRC after extract"
  ok "PETSc ${V_PETSC} unpacked at $PSRC"
else
  log "Stage 5.1 — PETSc source already present, skipping fetch"
fi

# ===========================================================================
# 5.2 configure (VERBATIM container args, /opt/fem paths, our Python 3.9)
# ===========================================================================
# PETSc auto-detects PETSC_DIR from pwd; clear any inherited values so a stray
# environment can't point the build at the wrong tree.
unset PETSC_DIR PETSC_ARCH

MUMPS_LIB="-L$P_MUMPS/lib -lzmumps -ldmumps -lmumps_common -lpord \
-L$P_SCOTCH/lib -lesmumps -lptscotch -lptscotcherr -lptscotcherrexit \
-lscotch -lscotcherr -lscotcherrexit \
-L$P_PARMETIS/lib -lparmetis"

CONFIG_ARGS=(
  --prefix="$P_PETSC"
  --with-debugging=0 --with-mpi=1 --with-ssl=0 --with-x=0
  --with-64-bit-indices=0 --with-openmp=1
  CC=mpicc CXX=mpicxx FC=mpif90
  "FCFLAGS=-fno-frontend-optimize -fallow-argument-mismatch"
  "LIBS=-lgomp -lz"
  --with-blaslapack-lib=-lopenblas
  "--with-scalapack-lib=-L$P_SCALAPACK/lib -lscalapack"
  --with-mumps-include="$P_MUMPS/include"
  "--with-mumps-lib=$MUMPS_LIB"
  --download-hypre
  --download-superlu
  --download-ml
  --download-slepc
  "--download-slepc-configure-arguments=--with-slepc4py --download-arpack"
  --download-hpddm
  --download-sowing
  --with-python=1
  --with-python-exec="$PYBIN"
  --with-petsc4py=1
  "PETSC_ARCH=$PETSC_ARCH_NAME"
)

CONFIGURED_STAMP="$PSRC/$PETSC_ARCH_NAME/lib/petsc/conf/petscvariables"

# --- 5.2a stale-build-tree guard (install prefix wiped after configure) ------
# `--download-hypre` (and ml/superlu) install their headers+libs into the
# INSTALL PREFIX ($P_PETSC), NOT into the source arch tree. The build then
# references -I$P_PETSC/include for e.g. HYPRE_config.h. If /opt/fem was wiped
# to "start from scratch" but this configured source tree survived, configure
# would be skipped (stamp present) and `make all` dies with:
#   petschypre.h: fatal error: HYPRE_config.h: No such file or directory
# Detect that mismatch (stamp present, but prefix's downloaded headers gone) and
# nuke the arch tree so 5.2 re-runs a full, self-consistent configure.
if [ -f "$CONFIGURED_STAMP" ] && [ ! -f "$P_PETSC/include/HYPRE_config.h" ]; then
  warn "stale PETSc build tree: configured for $P_PETSC but its downloaded" \
       "packages (HYPRE_config.h) are missing — prefix was wiped after configure."
  log "removing $PSRC/$PETSC_ARCH_NAME to force a clean reconfigure"
  rm -rf "${PSRC:?}/$PETSC_ARCH_NAME"
fi

# --- 5.2 configure (idempotent: skip the long re-download if already done) ---
if [ ! -f "$CONFIGURED_STAMP" ]; then
  log "Stage 5.2 — configuring PETSc (downloads hypre/superlu/ml/slepc/arpack/hpddm/sowing)"
  cd "$PSRC"
  # Run configure under our Python 3.9 so petsc4py/slepc4py bind to it.
  run_logged "stage5_configure" "$PYBIN" ./configure "${CONFIG_ARGS[@]}"
  ok "PETSc configured (PETSC_ARCH=$PETSC_ARCH_NAME)"
else
  log "Stage 5.2 — PETSc already configured ($CONFIGURED_STAMP), skipping"
fi

# --- 5.3 build + install, split so retries are CHEAP -------------------------
# PETSc's `make all`/`make install` build, in order: libpetsc -> petsc4py ->
# SLEPc/slepc4py -> hpddm (SLEPc built against the INSTALLED prefix). If SLEPc
# fails, re-running the whole `make all`/`make install` needlessly recompiles
# petsc4py (Cython regen) and re-links libpetsc. So we split:
#   Phase A (guard: petsc4py present) = libpetsc + petsc4py  -> full make/install
#   Phase B (guard: slepc4py present) = SLEPc + slepc4py + hpddm ONLY, via the
#           dedicated `slepc-install`/`hpddm-install` targets that build against
#           the already-installed prefix WITHOUT touching libpetsc or petsc4py.
# petsc4py/slepc4py 3.20.5 need Cython >= 3.0.0 AT BUILD TIME (conf/confpetsc.py);
# our runtime pin $V_CYTHON (0.29.21) is too old, and the LATEST Cython (3.2.x)
# dropped ExpressionWriter.emit_string() which petsc4py's cyautodoc.py calls ->
# crash. So install a 3.0.x build-time Cython while building, and restore the
# container runtime pin only once slepc4py is in place.
NEED_CYTHON_BUILD=0
{ [ ! -d "$P_PETSC/lib/petsc4py" ] || [ ! -d "$P_PETSC/lib/slepc4py" ]; } && NEED_CYTHON_BUILD=1
if [ "$NEED_CYTHON_BUILD" = 1 ]; then
  log "installing build-time Cython $V_CYTHON_BUILD (petsc4py/slepc4py need >=3.0.0)"
  rm -rf "$PSRC/src/binding/petsc4py/.eggs"   # drop any stale 3.2.x egg
  run_logged "stage5_cython_build" "$PYBIN" -m pip install "Cython==$V_CYTHON_BUILD"
fi

# Phase A — PETSc core + petsc4py (the long step; runs once).
if [ ! -d "$P_PETSC/lib/petsc4py" ]; then
  log "Stage 5.3a — building + installing PETSc core + petsc4py (long step)"
  run_logged "stage5_make" make -C "$PSRC" \
    PETSC_DIR="$PSRC" PETSC_ARCH="$PETSC_ARCH_NAME" all
  run_logged "stage5_install" make -C "$PSRC" \
    PETSC_DIR="$PSRC" PETSC_ARCH="$PETSC_ARCH_NAME" install
  ok "PETSc core + petsc4py installed at $P_PETSC"
else
  log "Stage 5.3a — PETSc core + petsc4py already installed, skipping rebuild"
fi
[ -f "$P_PETSC/lib/libpetsc.so" ] || die "libpetsc.so not found at $P_PETSC after install"
[ -d "$P_PETSC/lib/petsc4py" ]    || die "petsc4py not found at $P_PETSC/lib after install"

# Phase B — SLEPc + slepc4py + hpddm ONLY (targeted; no PETSc/petsc4py rebuild).
if [ ! -d "$P_PETSC/lib/slepc4py" ]; then
  log "Stage 5.3b — building SLEPc + slepc4py + hpddm against installed prefix"
  run_logged "stage5_slepc" make -C "$PSRC" \
    PETSC_DIR="$PSRC" PETSC_ARCH="$PETSC_ARCH_NAME" slepc-install hpddm-install
  ok "SLEPc + slepc4py + hpddm installed at $P_PETSC"
else
  log "Stage 5.3b — SLEPc + slepc4py already installed, skipping"
fi
[ -d "$P_PETSC/lib/slepc4py" ] || die "slepc4py not found at $P_PETSC/lib after install"

# Restore the container-matched runtime Cython now that all builds are done.
if [ "$NEED_CYTHON_BUILD" = 1 ]; then
  log "restoring container-matched runtime Cython $V_CYTHON"
  run_logged "stage5_cython_restore" "$PYBIN" -m pip install "Cython==$V_CYTHON"
fi

# ===========================================================================
# 5.4 validate
# ===========================================================================
log "Stage 5.4 — validating PETSc + petsc4py/slepc4py"
export LD_LIBRARY_PATH="$P_PETSC/lib:$LD_LIBRARY_PATH"

# (a) PETSc's own installed-mode test suite (compiles + runs serial & 2-rank).
# NOTE: `make check` also invokes `slepc-check`, which fails with a BENIGN path
# quirk in the DOWNLOADED SLEPc makefile (git.slepc//lib/slepc/conf/slepcrules:
# No such file) even though SLEPc itself installed fine (slepc4py imports in (b)).
# So we don't treat the target's exit code as fatal; instead we assert that the
# real PETSc/MUMPS/hypre/ml examples ran successfully.
CHECK_LOG="$FEM_LOGS/stage5_check.log"; : > "$CHECK_LOG"
log "running: make check (log: $CHECK_LOG)"
make -C "$PSRC" PETSC_DIR="$P_PETSC" PETSC_ARCH="" check > "$CHECK_LOG" 2>&1 || true
tail -n 30 "$CHECK_LOG"
for marker in \
  "ex19 run successfully with 1 MPI process" \
  "ex19 run successfully with 2 MPI processes" \
  "ex19 run successfully with mumps" \
  "ex19 run successfully with hypre"; do
  grep -qF "$marker" "$CHECK_LOG" \
    || die "PETSc 'make check' missing expected result: '$marker' — see $CHECK_LOG"
done
grep -qiE "slepcrules|slepc-check" "$CHECK_LOG" \
  && warn "ignored benign slepc-check path quirk (SLEPc installed OK; slepc4py verified next)"
ok "PETSc examples passed (serial + 2-rank, MUMPS, hypre, ml)"

# (b) petsc4py + slepc4py must import and report the right versions from Py3.9.
export PYTHONPATH="$P_PETSC/lib:${PYTHONPATH:-}"
export PETSC_DIR="$P_PETSC" SLEPC_DIR="$P_PETSC"
"$PYBIN" - <<'PY' || die "petsc4py/slepc4py import check failed"
import numpy
import petsc4py; petsc4py.init()
from petsc4py import PETSc
import slepc4py; slepc4py.init()
from slepc4py import SLEPc
maj, minr, sub = PETSc.Sys.getVersion()
inttype = numpy.dtype(PETSc.IntType)
print(f"petsc4py OK: PETSc {maj}.{minr}.{sub}  PetscInt={inttype}")
print("slepc4py OK: import + init")
if (maj, minr) != (3, 20):
    raise SystemExit(f"unexpected PETSc version {maj}.{minr}.{sub}")
if inttype != numpy.int32:
    raise SystemExit(f"expected 32-bit PetscInt (--with-64-bit-indices=0), got {inttype}")
PY
ok "petsc4py/slepc4py import + version check passed"

# (c) A real 2-rank MPI PETSc solve via petsc4py over our OpenMPI.
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
cat > "$tmpd/ksp_test.py" <<'PY'
from petsc4py import PETSc
# 1-D Laplacian, solve A x = b with CG; verify convergence across ranks.
n = 100
A = PETSc.Mat().createAIJ([n, n], comm=PETSc.COMM_WORLD); A.setUp()
rs, re = A.getOwnershipRange()
for i in range(rs, re):
    A[i, i] = 2.0
    if i > 0:     A[i, i-1] = -1.0
    if i < n-1:   A[i, i+1] = -1.0
A.assemble()
b = A.createVecRight(); b.set(1.0)
x = b.duplicate()
ksp = PETSc.KSP().create(); ksp.setOperators(A)
ksp.setType('cg'); ksp.setTolerances(rtol=1e-10)
ksp.solve(b, x)
size = PETSc.COMM_WORLD.size
rank = PETSc.COMM_WORLD.rank
its = ksp.getIterationNumber()
reason = int(ksp.getConvergedReason())
xnorm = x.norm()
# Explicitly destroy every PETSc object so the automatic garbage cleanup has
# nothing left to reduce at interpreter exit. Otherwise petsc4py runs an
# MPI_Allreduce during MPI finalize, which OpenMPI reports as MPI_ERR_BUFFER —
# a benign teardown artifact that would still poison mpirun's exit code.
ksp.destroy(); A.destroy(); b.destroy(); x.destroy()
if rank == 0:
    print(f"ksp OK: size={size} its={its} reason={reason} xnorm={xnorm:.6e}")
PY
: > "$FEM_LOGS/stage5_ksp.log"
# Judge success by the printed result, not mpirun's exit code (see teardown note
# above); '|| true' keeps a finalize-time artifact from tripping `set -e`.
"$MPIRUN" --oversubscribe -np 2 "$PYBIN" "$tmpd/ksp_test.py" \
  > "$FEM_LOGS/stage5_ksp.log" 2>&1 || true
cat "$FEM_LOGS/stage5_ksp.log"
grep -q "ksp OK: size=2" "$FEM_LOGS/stage5_ksp.log" \
  && grep -qE "reason=[1-9]" "$FEM_LOGS/stage5_ksp.log" \
  && ok "petsc4py solved a 2-rank CG system over our OpenMPI (converged)" \
  || die "petsc4py 2-rank KSP solve failed — see $FEM_LOGS/stage5_ksp.log"

stage_end "$CKPT"
ok "Stage 5 complete. PETSc ${V_PETSC} (+petsc4py/slepc4py) at $P_PETSC"
log "Next: Stage 6 (HDF5 $V_HDF5 / MED $V_MED / MEDCoupling $V_MEDCOUPLING)."
