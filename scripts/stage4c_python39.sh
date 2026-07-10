#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage4c_python39.sh
#   Container-matched Python 3.9 runtime — prerequisite for petsc4py (Stage 5)
#   and, later, code_aster. Ubuntu 26.04 ships Python 3.14 only; the working
#   salome_meca 2024 container runs **Python 3.9.2** (Debian bullseye) with:
#       numpy 1.19.5 | Cython 0.29.21 | mpi4py 3.1.5 (built vs its OpenMPI).
#   Binding petsc4py/slepc4py against 3.14 would make them unusable by a
#   3.9-based code_aster/SALOME, so we provision CPython 3.9.2 ourselves.
#
#     4c.1 apt: CPython build headers (ssl/ffi/readline/sqlite/gdbm/...)
#     4c.2 build CPython 3.9.2 (shared) -> /opt/fem/python39
#     4c.3 pip: numpy==1.19.5, Cython==0.29.21 (cp39 wheels), then build
#          mpi4py==3.1.5 from sdist against OUR OpenMPI 4.1.6
#     4c.4 validate: version 3.9.2; imports; mpi4py Bcast on 2 ranks
#
#   Idempotent & checkpointed. The apt step (4c.1) needs sudo and may prompt
#   for a password; everything else installs under $FEM_PREFIX (no sudo).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage4c_python39"
if ckpt_done "$CKPT"; then
  ok "Stage 4c already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

ckpt_done "stage1_openmpi" || die "run ./stage1_openmpi.sh first (mpi4py needs our OpenMPI)"
stage_begin "$CKPT"
fem_prepare_dirs

# Our OpenMPI must win (mpi4py links against it).
export PATH="$P_OPENMPI/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:${LD_LIBRARY_PATH:-}"
MPIRUN="$P_OPENMPI/bin/mpirun"
require_cmd make; require_cmd "$FEM_CC"; require_cmd wget
require_cmd "$P_OPENMPI/bin/mpicc"

PYBIN="$P_PYTHON/bin/python3.9"

# fetch_verify <file> <url> <sha256>
fetch_verify() {
  local f="$1" url="$2" want="$3"
  cd "$FEM_SRC"
  if [ ! -f "$f" ]; then
    log "downloading $f"
    run_logged "stage4c_dl_$f" wget -O "$f" "$url"
  fi
  if [ "${VERIFY:-1}" = "1" ]; then
    local got; got="$(sha256sum "$f" | awk '{print $1}')"
    [ "${got,,}" = "${want,,}" ] || die "checksum mismatch for $f\n  expected: $want\n  actual:   $got"
    ok "checksum verified: $f"
  fi
}

# ===========================================================================
# 4c.1 CPython build headers (apt) — only the ones missing on this host.
# Stage 0 (host prep) now installs these up front (APT_PYBUILD); this remains a
# self-sufficient fallback for hosts whose stage0 predates that addition.
# ===========================================================================
APT_PKGS=(libssl-dev zlib1g-dev libffi-dev libbz2-dev libreadline-dev \
          libsqlite3-dev liblzma-dev libncurses-dev uuid-dev libgdbm-dev tk-dev)
MISSING=()
for p in "${APT_PKGS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if [ "${#MISSING[@]}" -gt 0 ]; then
  log "Stage 4c.1 — installing CPython build headers: ${MISSING[*]}"
  run_logged "stage4c_apt" sudo apt-get install -y "${MISSING[@]}"
  ok "CPython build headers installed"
else
  log "Stage 4c.1 — all CPython build headers already present"
fi

# ===========================================================================
# 4c.2 build CPython 3.9.2 (shared) -> /opt/fem/python39
# ===========================================================================
PSRC="$FEM_SRC/Python-${V_PYTHON}"
if [ ! -x "$PYBIN" ]; then
  log "Stage 4c.2 — CPython ${V_PYTHON}"
  fetch_verify "Python-${V_PYTHON}.tgz" \
    "https://www.python.org/ftp/python/${V_PYTHON}/Python-${V_PYTHON}.tgz" \
    "7899e8a6f7946748830d66739f2d8f2b30214dad956e56b9ba216b3de5581519"
  [ -f "$PSRC/configure" ] || run_logged "stage4c_py_extract" tar -xzf "Python-${V_PYTHON}.tgz" -C "$FEM_SRC"
  PBUILD="$FEM_BUILD/Python-${V_PYTHON}"; rm -rf "$PBUILD"; mkdir -p "$PBUILD"
  # --enable-shared so petsc4py / code_aster can dlopen libpython3.9; rpath so
  # the interpreter finds its own libpython without LD_LIBRARY_PATH.
  ( cd "$PBUILD" && run_logged "stage4c_py_configure" "$PSRC/configure" \
      --prefix="$P_PYTHON" \
      --enable-shared \
      --enable-optimizations \
      --with-ensurepip=install \
      CC="$FEM_CC" CXX="$FEM_CXX" \
      LDFLAGS="-Wl,-rpath,$P_PYTHON/lib" )
  run_logged "stage4c_py_make"    make -C "$PBUILD" -j"$FEM_NPROC"
  # altinstall keeps 'python3.9' (never clobbers a system 'python3').
  run_logged "stage4c_py_install" make -C "$PBUILD" altinstall
  ok "CPython ${V_PYTHON} installed at $P_PYTHON"
else
  log "Stage 4c.2 — CPython already installed, skipping"
fi
[ -x "$PYBIN" ] || die "python3.9 not found at $PYBIN after build"
export LD_LIBRARY_PATH="$P_PYTHON/lib:$LD_LIBRARY_PATH"

# ===========================================================================
# 4c.3 Python packages (container-pinned): numpy, Cython, mpi4py-vs-our-OpenMPI
# ===========================================================================
log "Stage 4c.3 — pip packages (numpy $V_NUMPY, Cython $V_CYTHON, mpi4py $V_MPI4PY)"
# NOTE: mpi4py 3.1.5's mpidistutils.py calls distutils new_compiler(dry_run=,
# force=), which setuptools >= 72.2.0 removed -> "new_compiler() got an
# unexpected keyword argument 'dry_run'". Pin setuptools < 72 so the legacy
# signature survives (container matches this era).
run_logged "stage4c_pip_up" "$PYBIN" -m pip install --upgrade \
  "pip" "setuptools<72" "wheel"

# numpy + Cython come as cp39 wheels (no compile).
"$PYBIN" -c "import numpy" 2>/dev/null \
  || run_logged "stage4c_pip_numpy"  "$PYBIN" -m pip install "numpy==$V_NUMPY"
"$PYBIN" -c "import Cython" 2>/dev/null \
  || run_logged "stage4c_pip_cython" "$PYBIN" -m pip install "Cython==$V_CYTHON"

# mpi4py MUST be built from source so it links OUR OpenMPI (mpicc on PATH).
# --no-build-isolation forces the build to reuse the env's pinned setuptools
# (<72); otherwise pip's isolated overlay re-installs the latest setuptools and
# the new_compiler(dry_run=) crash returns.
if ! "$PYBIN" -c "import mpi4py" 2>/dev/null; then
  run_logged "stage4c_pip_mpi4py" env MPICC="$P_OPENMPI/bin/mpicc" \
    "$PYBIN" -m pip install --no-build-isolation --no-binary=mpi4py \
    "mpi4py==$V_MPI4PY"
fi
ok "Python packages installed"

# ===========================================================================
# 4c.4 validate
# ===========================================================================
log "Stage 4c.4 — validating Python 3.9 runtime"

VER="$("$PYBIN" -c 'import platform;print(platform.python_version())')"
[ "$VER" = "$V_PYTHON" ] && ok "python == $VER (matches container)" \
  || die "python version mismatch: got $VER, want $V_PYTHON"

"$PYBIN" - <<'PY' || die "package import/version check failed"
import numpy, Cython, mpi4py
want = {"numpy": "1.19.5", "Cython": "0.29.21", "mpi4py": "3.1.5"}
got = {"numpy": numpy.__version__, "Cython": Cython.__version__, "mpi4py": mpi4py.__version__}
print("versions:", got)
bad = {k: (got[k], v) for k, v in want.items() if got[k] != v}
if bad:
    raise SystemExit(f"version mismatch: {bad}")
print("[ OK ] numpy/Cython/mpi4py versions match container")
PY
ok "numpy/Cython/mpi4py present at container versions"

# mpi4py must actually run over our OpenMPI on 2 ranks.
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
cat > "$tmpd/mpitest.py" <<'PY'
from mpi4py import MPI
c = MPI.COMM_WORLD
val = c.bcast(42 if c.rank == 0 else None, root=0)
tot = c.allreduce(c.rank, op=MPI.SUM)
if c.rank == 0:
    print(f"mpi4py OK: size={c.size} bcast={val} rank_sum={tot} mpi={MPI.Get_library_version().splitlines()[0]}")
PY
: > "$FEM_LOGS/stage4c_run.log"
"$MPIRUN" --oversubscribe -np 2 "$PYBIN" "$tmpd/mpitest.py" | tee -a "$FEM_LOGS/stage4c_run.log"
grep -q "mpi4py OK: size=2 bcast=42 rank_sum=1" "$FEM_LOGS/stage4c_run.log" \
  && ok "mpi4py ran a 2-rank Bcast/Allreduce over our OpenMPI" \
  || die "mpi4py runtime test failed — see $FEM_LOGS/stage4c_run.log"

stage_end "$CKPT"
ok "Stage 4c complete. Python ${V_PYTHON} (+numpy/Cython/mpi4py) at $P_PYTHON"
log "Next: Stage 5 (PETSc $V_PETSC) — configure with --with-python=$PYBIN --with-petsc4py=1."
