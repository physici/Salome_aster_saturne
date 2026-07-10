#!/usr/bin/env bash
# =============================================================================
# Stage 7a — TFEL/MFront 4.2.0 + MGIS 2.2
#
# TFEL (Thermodynamically-compatible Framework for Explicit and implicit
# Lattice calculations) is the foundation library for MFront behaviours.
# MGIS (MFront Generic Interface Support) provides the runtime loader for
# MFront-compiled constitutive laws. Both are required before code_aster.
#
# Installs to:
#   TFEL/MFront  -> /opt/fem/mfront  (TFELHOME, mfront-4.2.0 binary, libs)
#   MGIS         -> /opt/fem/mgis    (libMFrontGenericInterface.so)
#
# Python bindings for both are deliberately NOT built here:
#   - The container builds them against its own Python 3.9 + Boost.Python.
#   - On Ubuntu 26.04, system libboost_python is linked against Python 3.14.
#   - code_aster does NOT use TFEL/MGIS Python bindings (only C++ interfaces).
#   - SALOME may need them in Stage 9; rebuild then if required.
#
# Deps: stage0_host_prep (gcc-11/cmake/make)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

CKPT="stage7a_tfel_mgis"
ckpt_done "$CKPT" && { ok "already done: $CKPT"; exit 0; }
require_cmd gcc-11
require_cmd g++-11
require_cmd gfortran-11
require_cmd cmake

stage_begin "$CKPT"

# ---------------------------------------------------------------------------
# Versions + download coordinates
# ---------------------------------------------------------------------------
TFEL_VER="$V_TFEL"   # 4.2.0
MGIS_VER="$V_MGIS"   # 2.2

TFEL_TARBALL="tfel-${TFEL_VER}.tar.gz"
TFEL_SHA256="cf8a309c4d19a8e36232f8540ff28aa0d6285645f8dfb1ac57dd481ba3453e02"
TFEL_URL="https://github.com/thelfer/tfel/archive/refs/tags/TFEL-${TFEL_VER}.tar.gz"
TFEL_SRC_DIR="tfel-TFEL-${TFEL_VER}"   # what GitHub archives produce

MGIS_TARBALL="mgis-${MGIS_VER}.tar.gz"
MGIS_SHA256="b3776d7b3a534ca626525a42b97665f7660ae2b28ea57b3f53fd7e8538da1ceb"
MGIS_URL="https://github.com/thelfer/MFrontGenericInterfaceSupport/archive/refs/tags/MFrontGenericInterfaceSupport-${MGIS_VER}.tar.gz"
MGIS_SRC_DIR="MFrontGenericInterfaceSupport-MFrontGenericInterfaceSupport-${MGIS_VER}"

fem_prepare_dirs

# ---------------------------------------------------------------------------
# 7a.1 — Source acquisition
# ---------------------------------------------------------------------------
log "[7a.1] Acquiring sources"

# TFEL
if [ ! -f "$FEM_SRC/$TFEL_TARBALL" ]; then
  log "Downloading TFEL ${TFEL_VER}…"
  curl -fL "$TFEL_URL" -o "$FEM_SRC/$TFEL_TARBALL"
fi
echo "$TFEL_SHA256  $FEM_SRC/$TFEL_TARBALL" | sha256sum -c
ok "TFEL tarball OK"

if [ ! -d "$FEM_SRC/$TFEL_SRC_DIR" ]; then
  log "Extracting TFEL…"
  tar -xzf "$FEM_SRC/$TFEL_TARBALL" -C "$FEM_SRC"
fi

# MGIS
if [ ! -f "$FEM_SRC/$MGIS_TARBALL" ]; then
  log "Downloading MGIS ${MGIS_VER}…"
  curl -fL "$MGIS_URL" -o "$FEM_SRC/$MGIS_TARBALL"
fi
echo "$MGIS_SHA256  $FEM_SRC/$MGIS_TARBALL" | sha256sum -c
ok "MGIS tarball OK"

if [ ! -d "$FEM_SRC/$MGIS_SRC_DIR" ]; then
  log "Extracting MGIS…"
  tar -xzf "$FEM_SRC/$MGIS_TARBALL" -C "$FEM_SRC"
fi

# ---------------------------------------------------------------------------
# 7a.2 — Build TFEL/MFront 4.2.0
# ---------------------------------------------------------------------------
log "[7a.2] Building TFEL/MFront ${TFEL_VER}"

if [ ! -f "$P_MFRONT/lib/libTFELSystem-${TFEL_VER}.so" ]; then
  TFEL_BUILD="$FEM_BUILD/tfel-${TFEL_VER}"
  rm -rf "$TFEL_BUILD"; mkdir -p "$TFEL_BUILD"

  # --- Idempotent CMake 4.x patches to TFEL's root CMakeLists.txt ----------
  # cmake_minimum_required(VERSION 2.4) is handled by CMAKE_POLICY_VERSION_MINIMUM=3.5.
  # But cmake_policy(SET CMPxxxx OLD) for CMP0005/0026/0053 are ERRORS in CMake 4.x
  # (the ability to set those to OLD was removed). Comment them out idempotently.
  TFEL_CMAKE="$FEM_SRC/$TFEL_SRC_DIR/CMakeLists.txt"
  for cmp in CMP0005 CMP0026 CMP0053; do
    if grep -q "cmake_policy(SET ${cmp} OLD)" "$TFEL_CMAKE"; then
      log "patching TFEL CMakeLists.txt: neutralise cmake_policy(SET ${cmp} OLD)"
      sed -i "s/cmake_policy(SET ${cmp} OLD)/# cmake_policy(SET ${cmp} OLD) # patched: removed for CMake>=4/" "$TFEL_CMAKE"
    fi
  done

  # --- Patch add_definitions in compiler.cmake for CMP0005=NEW escaping -------
  # With CMP0005=OLD, `\\\"\"value\"\\\"` produced one correct shell-quoting
  # level.  With CMP0005=NEW, CMake adds extra escaping → double-escaped flags
  # → compiler sees identifiers instead of string literals → build fails.
  # Fix: replace the OLD-style `\\\"\"VALUE\"\\\"` with the NEW-style `\"VALUE\"`
  # which CMake 4.x passes through correctly.
  # Applied idempotently to all four cmake files that carry the old pattern.
  python3 - \
      "$FEM_SRC/$TFEL_SRC_DIR/cmake/modules/compiler.cmake" \
      "$FEM_SRC/$TFEL_SRC_DIR/cmake/modules/castem-unix-type.cmake" \
      "$FEM_SRC/$TFEL_SRC_DIR/cmake/modules/tfel.cmake" \
      "$FEM_SRC/$TFEL_SRC_DIR/CMakeLists.txt" \
      <<'PYEOF'
import sys, re
pattern = re.compile(r'(-D\w+=)\\\\\\"\\"(.*?)\\"\\\\\\""')
for path in sys.argv[1:]:
    text = open(path).read()
    patched = pattern.sub(
        lambda m: m.group(1) + '\\"' + m.group(2) + '\\"' + '"',
        text
    )
    if patched != text:
        open(path, 'w').write(patched)
        print(f"patched {path}")
PYEOF

  # CMake 4.x compat (cmake_minimum_required(VERSION 2.4) lower bound)
  export CMAKE_POLICY_VERSION_MINIMUM=3.5

  run_logged "stage7a_tfel_cmake" cmake "$FEM_SRC/$TFEL_SRC_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$P_MFRONT" \
    -DCMAKE_C_COMPILER="$FEM_CC" \
    -DCMAKE_CXX_COMPILER="$FEM_CXX" \
    -DCMAKE_Fortran_COMPILER="$FEM_FC" \
    -Denable-python=OFF \
    -Denable-python-bindings=OFF \
    -Denable-aster=ON \
    -Denable-fortran=ON \
    -Denable-testing=OFF \
    -DTFEL_APPEND_VERSION=ON \
    -Ddisable-reference-doc=ON \
    -Ddisable-website=ON \
    -B "$TFEL_BUILD" -S "$FEM_SRC/$TFEL_SRC_DIR"

  run_logged "stage7a_tfel_build" cmake --build "$TFEL_BUILD" \
    --parallel "$FEM_NPROC" --config Release

  run_logged "stage7a_tfel_install" cmake --install "$TFEL_BUILD" --config Release
  ok "TFEL/MFront ${TFEL_VER} installed at $P_MFRONT"
else
  ok "TFEL already installed — skipping build"
fi

# ---------------------------------------------------------------------------
# 7a.3 — Build MGIS 2.2
# ---------------------------------------------------------------------------
log "[7a.3] Building MGIS ${MGIS_VER}"

if [ ! -f "$P_MGIS/lib/libMFrontGenericInterface.so" ]; then
  MGIS_BUILD="$FEM_BUILD/mgis-${MGIS_VER}"
  rm -rf "$MGIS_BUILD"; mkdir -p "$MGIS_BUILD"

  export CMAKE_POLICY_VERSION_MINIMUM=3.5

  run_logged "stage7a_mgis_cmake" cmake "$FEM_SRC/$MGIS_SRC_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$P_MGIS" \
    -DCMAKE_C_COMPILER="$FEM_CC" \
    -DCMAKE_CXX_COMPILER="$FEM_CXX" \
    -DTFEL_INSTALL_PATH="$P_MFRONT" \
    -Denable-python-bindings=OFF \
    -Denable-tests=OFF \
    -B "$MGIS_BUILD" -S "$FEM_SRC/$MGIS_SRC_DIR"

  run_logged "stage7a_mgis_build" cmake --build "$MGIS_BUILD" \
    --parallel "$FEM_NPROC" --config Release

  run_logged "stage7a_mgis_install" cmake --install "$MGIS_BUILD" --config Release
  ok "MGIS ${MGIS_VER} installed at $P_MGIS"
else
  ok "MGIS already installed — skipping build"
fi

# ---------------------------------------------------------------------------
# 7a.4 — Validation
# ---------------------------------------------------------------------------
log "[7a.4] Validating TFEL/MFront + MGIS"

# TFEL: key libs
for lib in \
    "libTFELSystem-${TFEL_VER}.so" \
    "libTFELMFront-${TFEL_VER}.so" \
    "libTFELMath-${TFEL_VER}.so" \
    "libTFELUtilities-${TFEL_VER}.so" \
    "libAsterInterface-${TFEL_VER}.so"; do
  [ -f "$P_MFRONT/lib/$lib" ] || die "missing TFEL lib: $lib"
done
ok "TFEL libs present"

# TFEL executables
[ -x "$P_MFRONT/bin/mfront-${TFEL_VER}" ] || die "mfront-${TFEL_VER} not found"
[ -x "$P_MFRONT/bin/tfel-config-${TFEL_VER}" ] || die "tfel-config-${TFEL_VER} not found"

# Quick version check via tfel-config
MFRONT_REPORTED_VER=$("$P_MFRONT/bin/tfel-config-${TFEL_VER}" --version 2>&1 | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
[ "$MFRONT_REPORTED_VER" = "$TFEL_VER" ] || \
    die "tfel-config reports version $MFRONT_REPORTED_VER, expected $TFEL_VER"
ok "mfront-${TFEL_VER} version OK: $MFRONT_REPORTED_VER"

# MGIS: main lib + header
[ -f "$P_MGIS/lib/libMFrontGenericInterface.so" ] || \
    die "missing MGIS lib: libMFrontGenericInterface.so"
[ -f "$P_MGIS/include/MGIS/Behaviour/BehaviourDescription.hxx" ] || \
    die "missing MGIS header: BehaviourDescription.hxx"
ok "MGIS ${MGIS_VER} libs and headers present"

# ---------------------------------------------------------------------------
stage_end "$CKPT"
