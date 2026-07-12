#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage0_host_prep.sh — host preparation for the FEM/CFD native build
#   * creates /opt/fem prefix + work tree
#   * installs the gcc-11 toolchain + build deps + system OpenBLAS + GUI/GL libs
#   * validates the toolchain and WSL OpenGL
# Idempotent & checkpointed. Review before running; uses sudo apt.
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage0_host_prep"
if ckpt_done "$CKPT"; then
  ok "Stage 0 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi
stage_begin "$CKPT"

# --- 0.1 work tree + prefix ------------------------------------------------
log "Stage 0.1 — creating work tree and prefix"
fem_prepare_dirs
if [ ! -d "$FEM_PREFIX" ]; then
  log "creating $FEM_PREFIX (needs sudo)"
  sudo mkdir -p "$FEM_PREFIX"
  sudo chown "$USER:$USER" "$FEM_PREFIX"
fi
[ -w "$FEM_PREFIX" ] || die "$FEM_PREFIX is not writable by $USER"
ok "prefix ready: $FEM_PREFIX"

# --- 0.2 apt packages ------------------------------------------------------
# Toolchain: gcc-11 explicitly (NOT the system default gcc-15/16).
APT_TOOLCHAIN=(gcc-11 g++-11 gfortran-11)

# Core build tooling.
APT_BUILD=(make cmake ninja-build git wget curl ca-certificates
           pkg-config autoconf automake libtool m4 patch bison flex
           python3 python3-dev python3-venv python3-pip python3-numpy
           zlib1g-dev libxml2-dev libncurses-dev tk-dev gettext bc file
           patchelf)

# Numerical: system OpenBLAS (C ABI stable; matches container serial OpenBLAS).
APT_NUMERIC=(libopenblas-dev)

# CPython 3.9 build headers (Stage 4c builds container-matched Python 3.9.2 from
# source; Ubuntu 26.04 ships only 3.14). These -dev pkgs are additive and do NOT
# affect the host's system Python. (zlib1g-dev/libncurses-dev/tk-dev come above.)
APT_PYBUILD=(libssl-dev libffi-dev libbz2-dev libreadline-dev libsqlite3-dev
             liblzma-dev uuid-dev libgdbm-dev)

# SALOME GUI / OpenGL runtime deps (SALOME itself comes as binaries later).
APT_GUI=(libglu1-mesa-dev libxrender1 libxcursor1 libxft2 libxinerama1
         libfontconfig1 libxss1 libxi6 libxt6 mesa-utils)

log "Stage 0.2 — apt update"
run_logged "stage0_apt_update" sudo apt-get update

log "Stage 0.2 — installing packages (toolchain, build, numeric, GUI)"
run_logged "stage0_apt_install" sudo apt-get install -y --no-install-recommends \
  "${APT_TOOLCHAIN[@]}" "${APT_BUILD[@]}" "${APT_NUMERIC[@]}" "${APT_PYBUILD[@]}" "${APT_GUI[@]}"

# --- 0.3 toolchain validation ---------------------------------------------
log "Stage 0.3 — validating toolchain"
require_cmd "$FEM_CC"; require_cmd "$FEM_CXX"; require_cmd "$FEM_FC"
"$FEM_CC"  --version | head -1
"$FEM_FC"  --version | head -1
CC_MAJOR="$("$FEM_CC" -dumpversion | cut -d. -f1)"
[ "$CC_MAJOR" = "11" ] || warn "expected gcc-11, got major=$CC_MAJOR (plan §2.3 targets 11)"
ok "toolchain present: $FEM_CC / $FEM_CXX / $FEM_FC"

# --- 0.4 OpenBLAS sanity ---------------------------------------------------
log "Stage 0.4 — OpenBLAS link check"
tmpd="$(mktemp -d)"; trap 'rm -rf "$tmpd"' EXIT
cat > "$tmpd/dgemm.c" <<'EOF'
#include <stdio.h>
extern void dgemm_(const char*,const char*,const int*,const int*,const int*,
                   const double*,const double*,const int*,const double*,
                   const int*,const double*,double*,const int*);
int main(void){
  int n=2; double a[4]={1,0,0,1},b[4]={1,2,3,4},c[4]={0,0,0,0};
  double one=1.0,zero=0.0;
  dgemm_("N","N",&n,&n,&n,&one,a,&n,b,&n,&zero,c,&n);
  printf("dgemm ok: %.0f %.0f %.0f %.0f\n",c[0],c[1],c[2],c[3]);
  return 0;
}
EOF
if "$FEM_CC" "$tmpd/dgemm.c" -o "$tmpd/dgemm" -lopenblas 2>>"$FEM_LOGS/stage0_openblas.log" \
   && "$tmpd/dgemm" | tee -a "$FEM_LOGS/stage0_openblas.log"; then
  ok "OpenBLAS usable via -lopenblas"
else
  die "OpenBLAS link/run test failed — see $FEM_LOGS/stage0_openblas.log"
fi

# --- 0.5 WSL OpenGL check (non-fatal) --------------------------------------
log "Stage 0.5 — WSL OpenGL check (informational)"
if command -v glxinfo >/dev/null 2>&1; then
  if glxinfo 2>/dev/null | grep -i "OpenGL renderer" | head -1; then
    ok "OpenGL renderer detected (SALOME GUI should work)"
  else
    warn "glxinfo ran but no renderer line — may need LIBGL_ALWAYS_SOFTWARE=1 for SALOME"
  fi
else
  warn "glxinfo not available; install mesa-utils or plan software GL for SALOME"
fi

stage_end "$CKPT"
ok "Stage 0 complete. Next: ./stage1_openmpi.sh"
