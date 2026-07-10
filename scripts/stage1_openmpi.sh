#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage1_openmpi.sh — build OpenMPI 4.1.6 from source with gcc-11
#   Rationale (plan §2.3): the packaged libopenmpi-dev is 5.0.10 built with
#   gcc-15 -> its Fortran .mod files are unusable from gfortran-11, and 5.0
#   drops deprecated MPI-1 symbols. We build 4.1.6 ourselves for a consistent,
#   container-faithful MPI that everything downstream links against.
# Idempotent & checkpointed. No sudo needed (installs into $FEM_PREFIX).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage1_openmpi"
if ckpt_done "$CKPT"; then
  ok "Stage 1 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

ckpt_done "stage0_host_prep" || die "run ./stage0_host_prep.sh first (toolchain not prepared)"
stage_begin "$CKPT"
fem_prepare_dirs
require_cmd "$FEM_CC"; require_cmd "$FEM_FC"; require_cmd wget; require_cmd make

# --- 1.1 download ----------------------------------------------------------
SERIES="v${V_OPENMPI%.*}"                       # 4.1.6 -> v4.1
TARBALL="openmpi-${V_OPENMPI}.tar.bz2"
URL="https://download.open-mpi.org/release/open-mpi/${SERIES}/${TARBALL}"
# Official digest for openmpi-4.1.6.tar.bz2 (SHA256). MD5/SHA1 also valid:
#   MD5  c9b1c974cfc23c77c0fbdb965cd58a1c
#   SHA1 4c3b5472140df96e71d8ac4e20106a62bede20f6
# Algorithm is auto-detected by hash length; override via env if needed.
EXPECTED_HASH="${EXPECTED_HASH:-f740994485516deb63b5311af122c265179f5328a0d857a567b85db00b11e415}"

cd "$FEM_SRC"
if [ ! -f "$TARBALL" ]; then
  log "Stage 1.1 — downloading $TARBALL"
  run_logged "stage1_download" wget -O "$TARBALL" "$URL"
else
  log "Stage 1.1 — $TARBALL already present, skipping download"
fi

# Checksum verification is ON by default now that EXPECTED_HASH is set.
# Disable for a quick review run with VERIFY=0.
VERIFY="${VERIFY:-1}"
if [ "$VERIFY" = "1" ]; then
  [ "$EXPECTED_HASH" != "PUT_OFFICIAL_HASH_HERE" ] || die "VERIFY=1 but EXPECTED_HASH not set"
  # Pick the tool by hash length: 32=md5, 40=sha1, 64=sha256.
  hlen="${#EXPECTED_HASH}"
  case "$hlen" in
    32) htool=md5sum ;;
    40) htool=sha1sum ;;
    64) htool=sha256sum ;;
    *)  die "unrecognized hash length ($hlen) — expected 32/40/64 hex chars" ;;
  esac
  log "Stage 1.1 — verifying $TARBALL with $htool"
  actual="$($htool "$TARBALL" | awk '{print $1}')"
  if [ "${actual,,}" = "${EXPECTED_HASH,,}" ]; then
    ok "checksum verified ($htool)"
  else
    die "checksum mismatch ($htool)\n  expected: $EXPECTED_HASH\n  actual:   $actual"
  fi
else
  warn "checksum verification skipped (set VERIFY=1 and EXPECTED_HASH to enable)"
fi

# --- 1.2 extract -----------------------------------------------------------
SRCDIR="$FEM_SRC/openmpi-${V_OPENMPI}"
if [ ! -d "$SRCDIR" ]; then
  log "Stage 1.2 — extracting"
  run_logged "stage1_extract" tar -xjf "$TARBALL" -C "$FEM_SRC"
fi

# --- 1.3 configure (out-of-tree) ------------------------------------------
BUILDDIR="$FEM_BUILD/openmpi-${V_OPENMPI}"
mkdir -p "$BUILDDIR"; cd "$BUILDDIR"
if [ ! -f config.status ]; then
  log "Stage 1.3 — configuring OpenMPI $V_OPENMPI (gcc-11)"
  run_logged "stage1_configure" "$SRCDIR/configure" \
    --prefix="$P_OPENMPI" \
    CC="$FEM_CC" CXX="$FEM_CXX" FC="$FEM_FC" \
    --enable-mpi-fortran=all \
    --enable-shared --disable-static \
    --with-hwloc=internal \
    --with-libevent=internal \
    --with-pmix=internal \
    --without-verbs \
    --disable-mpi-cxx
else
  log "Stage 1.3 — already configured, skipping"
fi

# --- 1.4 build & install ---------------------------------------------------
log "Stage 1.4 — building (-j$FEM_NPROC)"
run_logged "stage1_make" make -j"$FEM_NPROC"
log "Stage 1.4 — installing to $P_OPENMPI"
run_logged "stage1_install" make install

# --- 1.5 validation --------------------------------------------------------
log "Stage 1.5 — validating OpenMPI install"
export PATH="$P_OPENMPI/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:${LD_LIBRARY_PATH:-}"

"$P_OPENMPI/bin/mpirun" --version | head -1
GOTVER="$("$P_OPENMPI/bin/mpirun" --version | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ "$GOTVER" = "$V_OPENMPI" ] || warn "mpirun reports $GOTVER, expected $V_OPENMPI"

# Confirm the Fortran wrapper uses gfortran-11 (the whole reason we build from source).
if "$P_OPENMPI/bin/mpif90" --showme 2>/dev/null | grep -q "$FEM_FC"; then
  ok "mpif90 wraps $FEM_FC"
else
  warn "mpif90 does not clearly reference $FEM_FC — check $FEM_LOGS/stage1_*.log"
fi

# 4-rank C hello-world.
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
cat > "$tmpd/hello.c" <<'EOF'
#include <mpi.h>
#include <stdio.h>
int main(int argc,char**argv){
  int r,s; MPI_Init(&argc,&argv);
  MPI_Comm_rank(MPI_COMM_WORLD,&r);
  MPI_Comm_size(MPI_COMM_WORLD,&s);
  printf("rank %d/%d\n",r,s); MPI_Finalize(); return 0;
}
EOF
"$P_OPENMPI/bin/mpicc" "$tmpd/hello.c" -o "$tmpd/hello"
# --oversubscribe keeps it safe on low core counts / WSL.
"$P_OPENMPI/bin/mpirun" --oversubscribe -np 4 "$tmpd/hello" | tee -a "$FEM_LOGS/stage1_run.log"

# Fortran 'use mpi' module compile (proves .mod compatibility with gfortran-11).
cat > "$tmpd/hello.f90" <<'EOF'
program hello
  use mpi
  integer :: ierr, rank, nprocs
  call MPI_Init(ierr)
  call MPI_Comm_rank(MPI_COMM_WORLD, rank, ierr)
  call MPI_Comm_size(MPI_COMM_WORLD, nprocs, ierr)
  print '(A,I0,A,I0)', 'F rank ', rank, '/', nprocs
  call MPI_Finalize(ierr)
end program hello
EOF
if "$P_OPENMPI/bin/mpif90" "$tmpd/hello.f90" -o "$tmpd/hellof" 2>>"$FEM_LOGS/stage1_run.log"; then
  "$P_OPENMPI/bin/mpirun" --oversubscribe -np 2 "$tmpd/hellof" | tee -a "$FEM_LOGS/stage1_run.log"
  ok "Fortran 'use mpi' module compiles & runs (gfortran-11 .mod compatibility confirmed)"
else
  die "Fortran 'use mpi' test failed — .mod compatibility problem, see $FEM_LOGS/stage1_run.log"
fi

stage_end "$CKPT"
ok "Stage 1 complete. OpenMPI $V_OPENMPI installed at $P_OPENMPI"
log "Next: Stage 2 (system OpenBLAS is already installed) then Stage 2b (ScaLAPACK)."
