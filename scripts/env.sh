#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# env.sh — shared configuration for the FEM/CFD native build stack
# Source this from every stage script:  source "$(dirname "$0")/env.sh"
# Nothing here runs a build; it only defines paths, versions, and helpers.
# ---------------------------------------------------------------------------

set -euo pipefail

# --- Prefixes & work tree --------------------------------------------------
export FEM_PREFIX="${FEM_PREFIX:-/opt/fem}"          # install root (decided)
export FEM_ROOT="${FEM_ROOT:-$HOME/FEM-compilation}" # sources/build/logs/state
export FEM_SRC="$FEM_ROOT/src"
export FEM_BUILD="$FEM_ROOT/build"
export FEM_LOGS="$FEM_ROOT/logs"
export FEM_STATE="$FEM_ROOT/state"                   # checkpoint stamps

# --- Toolchain (gcc-10 unavailable on 26.04 -> gcc-11, see plan §2.3) -------
export FEM_CC="${FEM_CC:-gcc-11}"
export FEM_CXX="${FEM_CXX:-g++-11}"
export FEM_FC="${FEM_FC:-gfortran-11}"
# Legacy-Fortran safety flag used by MUMPS/PETSc/old code:
export FEM_FCFLAGS_LEGACY="-fallow-argument-mismatch"

# --- Confirmed component versions (from SALOME-MECA 2024.1.0 container) -----
export V_OPENMPI="4.1.6"          # source build (system pkg is 5.0.10 — rejected)
export V_SCALAPACK="2.2.0"        # source build vs our OpenMPI
export V_METIS="5.1.0"            # _aster4 patch (int width 32)
export V_PARMETIS="4.0.3"         # _aster3 patch
export V_SCOTCH="7.0.4"           # 32-bit ints
export V_MUMPS="5.6.2.2c"         # consortium/testing
export V_PETSC="3.20.5"           # --with-64-bit-indices=0
export V_HDF5="1.10.9"
export V_MED="4.1.1"
export V_MEDCOUPLING="9.11.0"     # V9_11_0
export V_TFEL="4.2.0"
export V_MGIS="2.2"
export V_ASTER="17.3.2"           # testing_mpi
export V_SATURNE="9.1.0"
export V_SALOME="9.15.0"

# --- Container-matched Python runtime (petsc4py/code_aster bind to this) ---
export V_PYTHON="3.9.2"            # container system python (Debian bullseye)
export V_NUMPY="1.19.5"            # container usr/lib/python3/dist-packages
export V_CYTHON="0.29.21"          # container venv Cython
export V_MPI4PY="3.1.5"            # container venv mpi4py (built vs our OpenMPI)

# --- Build parallelism -----------------------------------------------------
export FEM_NPROC="${FEM_NPROC:-$(nproc)}"

# --- Per-prefix install locations (one dir per tool) -----------------------
export P_OPENMPI="$FEM_PREFIX/openmpi"
export P_SCALAPACK="$FEM_PREFIX/scalapack"
export P_METIS="$FEM_PREFIX/metis"
export P_PARMETIS="$FEM_PREFIX/parmetis"
export P_SCOTCH="$FEM_PREFIX/scotch"
export P_MUMPS="$FEM_PREFIX/mumps"
export P_PETSC="$FEM_PREFIX/petsc"
export P_PYTHON="$FEM_PREFIX/python39"
export P_HDF5="$FEM_PREFIX/hdf5"
export P_MED="$FEM_PREFIX/med"
export P_MEDCOUPLING="$FEM_PREFIX/medcoupling"
export P_MFRONT="$FEM_PREFIX/mfront"
export P_MGIS="$FEM_PREFIX/mgis"
# code_aster source at $P_CODEASTER/src; waf default install at $P_CODEASTER/install/mpi
export P_CODEASTER="$FEM_PREFIX/codeaster"
export P_SATURNE="$FEM_PREFIX/code_saturne"
# SALOME: self-contained application directory (appli extracted from tarball)
export P_SALOME="$FEM_PREFIX/salome"
export P_CFDSTUDY="$FEM_PREFIX/cfdstudy"    # CFDSTUDY extension install prefix

# --- Logging & checkpoint helpers ------------------------------------------
# Colors only when attached to a TTY.
if [ -t 1 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_OK=""; C_WARN=""; C_ERR=""; C_DIM=""; C_RST=""
fi

log()  { printf '%s[%(%H:%M:%S)T] %s%s\n' "$C_DIM" -1 "$*" "$C_RST"; }
ok()   { printf '%s[ OK ] %s%s\n' "$C_OK" "$*" "$C_RST"; }
warn() { printf '%s[WARN] %s%s\n' "$C_WARN" "$*" "$C_RST" >&2; }
die()  { printf '%s[FAIL] %s%s\n' "$C_ERR" "$*" "$C_RST" >&2; _fail_digest; exit 1; }

# ckpt_done <name>   -> true if that checkpoint stamp already exists
ckpt_done() { [ -f "$FEM_STATE/$1.done" ]; }
# ckpt_mark <name>   -> record a checkpoint as complete
ckpt_mark() { mkdir -p "$FEM_STATE"; date -u +%FT%TZ > "$FEM_STATE/$1.done"; ok "checkpoint: $1"; }

# run_logged <logname> <cmd...>  -> run a command, tee to a per-step log file
run_logged() {
  local name="$1"; shift
  mkdir -p "$FEM_LOGS"
  local logf="$FEM_LOGS/$name.log"
  log "running: $* ${C_DIM}(log: $logf)${C_RST}"
  if "$@" > >(tee -a "$logf") 2> >(tee -a "$logf" >&2); then
    return 0
  else
    die "step '$name' failed — see $logf"
  fi
}

# require_cmd <cmd> -> abort if a command is missing
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }

# Create the work tree (safe to call repeatedly).
fem_prepare_dirs() {
  mkdir -p "$FEM_SRC" "$FEM_BUILD" "$FEM_LOGS" "$FEM_STATE"
}

# ---------------------------------------------------------------------------
# Stage lifecycle: master logging + auto failure digest
# ---------------------------------------------------------------------------
# Error keywords used to extract the token-cheap failure digest.
FEM_ERR_KEYWORDS='error:|[Ee]rror |ERROR|undefined reference|fatal|cannot find|No such file|failed|configure: error|make.*\*\*\*|Permission denied|command not found|not found|Segmentation'

# _fail_digest -> write logs/<stage>.FAIL.txt with only the useful bits.
# Safe to call multiple times; no-op if no stage/log is active.
_fail_digest() {
  [ -n "${STAGE:-}" ] && [ -n "${STAGE_LOG:-}" ] && [ -f "${STAGE_LOG:-/nonexistent}" ] || return 0
  local dig="$FEM_LOGS/${STAGE}.FAIL.txt"
  {
    echo "STAGE : $STAGE"
    echo "TIME  : $(date -u +%FT%TZ)"
    echo "LOG   : $STAGE_LOG"
    echo "===== matched error lines (last 40) ====="
    grep -nE "$FEM_ERR_KEYWORDS" "$STAGE_LOG" 2>/dev/null | tail -40
    echo "===== last 80 lines of log ====="
    tail -80 "$STAGE_LOG" 2>/dev/null
  } > "$dig" 2>/dev/null || true
  printf '%s[FAIL] %s failed \u2014 read the digest: %s%s\n' "$C_ERR" "$STAGE" "$dig" "$C_RST" >&2
}

# stage_begin <stage_name>
#   - tees ALL stdout/stderr to a timestamped master log (+ .latest symlink)
#   - installs an ERR trap so uncaught failures also produce a digest
# Call AFTER any early 'already done' checkpoint exit (no need to log those).
stage_begin() {
  STAGE="$1"; export STAGE
  mkdir -p "$FEM_LOGS" "$FEM_STATE"
  # Clear any stale failure digest from a previous attempt.
  rm -f "$FEM_LOGS/${STAGE}.FAIL.txt"
  STAGE_LOG="$FEM_LOGS/${STAGE}.$(date -u +%Y%m%dT%H%M%SZ).log"
  ln -sfn "$(basename "$STAGE_LOG")" "$FEM_LOGS/${STAGE}.latest.log"
  # Redirect everything from here on through tee into the master log.
  exec > >(tee -a "$STAGE_LOG") 2> >(tee -a "$STAGE_LOG" >&2)
  trap '_fail_digest' ERR
  log "===== BEGIN $STAGE ====="
  log "master log: $STAGE_LOG"
}

# stage_end <stage_name>
#   - writes a concise PASS summary and records the checkpoint stamp
# Only reached if the stage body ran without dying -> validation passed.
stage_end() {
  local name="$1"
  local sumf="$FEM_LOGS/${name}.summary"
  {
    echo "STAGE : $name"
    echo "STATUS: PASS"
    echo "TIME  : $(date -u +%FT%TZ)"
    echo "LOG   : ${STAGE_LOG:-n/a}"
  } > "$sumf" 2>/dev/null || true
  ckpt_mark "$name"
  log "===== END $name (PASS) ====="
}
