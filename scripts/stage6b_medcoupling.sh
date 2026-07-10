#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage6b_medcoupling.sh
#   MEDCoupling V9_11_0 — the mesh/field manipulation + interpolation kernel
#   (MEDLoader, ParaMEDMEM/InterpKernelDEC, MEDPartitioner, Renumber) used by
#   code_aster / MEDCoupling-based post-processing and coupling.
#
#   The recipe is DERIVED FROM the SALOME-MECA 2024 container's own build of the
#   code_aster prerequisite MEDCoupling
#   (opt/public/20240327/gcc-openblas-ompi/.installed/medcoupling.log.gz,
#   saved verbatim at refs/container-20240327/medcoupling.build.log). The exact
#   cmake -D line is NOT in that log (the driver was the gated codeaster-
#   prerequisites repo), so it is reconstructed to reproduce the container's
#   INSTALLED artefacts EXACTLY, verified against its cmake_files/MEDCouplingConfig.cmake:
#
#     MEDCOUPLING_MICROMED           OFF   (real MED file dependency)
#     MEDCOUPLING_USE_MPI            ON    (=> ParaMEDMEM + InterpKernelDEC)
#     MEDCOUPLING_USE_64BIT_IDS      ON    (DataArrayInt64 — matches med_int=long)
#     MEDCOUPLING_ENABLE_PYTHON      ON    (swig 4.0.2 python wrappers)
#     MEDCOUPLING_ENABLE_PARTITIONER ON
#       -> only PTScotch backend built (container ships ONLY
#          MEDPARTITIONER_PTScotchGraph; NO Metis/ParMetis/plain-Scotch graph).
#          => PARTITIONER_PTSCOTCH=ON, PARTITIONER_SCOTCH/METIS/PARMETIS=OFF.
#     MEDCOUPLING_ENABLE_RENUMBER    ON    (Boost backend; librenumbercpp)
#     MEDCOUPLING_BUILD_DOC          OFF   (prereq build ships no doc)
#     MEDCOUPLING_BUILD_TESTS        OFF   (no CppUnit; container installs no C++ test libs)
#     MEDCOUPLING_BUILD_PY_TESTS     ON    (container ships bin/*Test.py)
#
#   Dependencies wired via *_ROOT_DIR env vars consumed by the SALOME
#   `configuration` repo finders (V9_11_0, MANDATORY — CONFIGURATION_ROOT_DIR):
#     HDF5_ROOT_DIR=/opt/fem/hdf5  MEDFILE_ROOT_DIR=/opt/fem/med
#     PTSCOTCH_ROOT_DIR=SCOTCH_ROOT_DIR=/opt/fem/scotch  MPI_ROOT_DIR=/opt/fem/openmpi
#   System deps: LibXml2 (present), Boost (apt), NumPy (our python39).
#
#   Sources (both checksum-pinned, already in $FEM_SRC):
#     medcoupling-V9_11_0.tar.gz      -> medcoupling-9_11_0/
#     configuration-V9_11_0.tar.gz    -> configuration-9_11_0/   (github SalomePlatform)
#
#   Idempotent & checkpointed. Only the Boost apt step needs sudo (may prompt);
#   everything else installs under $FEM_PREFIX.
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage6b_medcoupling"
if ckpt_done "$CKPT"; then
  ok "Stage 6b already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

# Hard dependencies (installed prefixes must exist).
ckpt_done "stage1_openmpi"    || die "run ./stage1_openmpi.sh first (mpicc/mpicxx)"
ckpt_done "stage3_partitioners" || die "run ./stage3_partitioners.sh first (PT-SCOTCH)"
ckpt_done "stage4c_python39"  || die "run ./stage4c_python39.sh first (Python 3.9 + numpy)"
ckpt_done "stage6_hdf5_med"   || die "run ./stage6_hdf5_med.sh first (HDF5 + MED + swig)"

stage_begin "$CKPT"
fem_prepare_dirs

# --- Toolchain & runtime search paths --------------------------------------
# OUR OpenMPI + Python + swig 4.0.2 (built in Stage 6) must win over the host's.
export PATH="$FEM_PREFIX/swig/bin:$P_OPENMPI/bin:$P_PYTHON/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:$P_HDF5/lib:$P_MED/lib:$P_SCOTCH/lib:$P_PYTHON/lib:${LD_LIBRARY_PATH:-}"

MPICC="$P_OPENMPI/bin/mpicc"
MPICXX="$P_OPENMPI/bin/mpicxx"
PYBIN="$P_PYTHON/bin/python3.9"

require_cmd cmake; require_cmd make; require_cmd tar
require_cmd "$MPICC"; require_cmd "$MPICXX"
[ -x "$PYBIN" ] || die "python3.9 missing (rerun Stage 4c)"
[ -f "$P_HDF5/lib/libhdf5.so" ] || die "HDF5 missing (rerun Stage 6)"
[ -f "$P_MED/lib/libmed.so" ]   || die "MED missing (rerun Stage 6)"
[ -x "$FEM_PREFIX/swig/bin/swig" ] || die "swig 4.0.2 missing (rerun Stage 6)"
ok "swig in use: $(command -v swig) ($(swig -version 2>/dev/null | awk '/SWIG Version/{print $3}'))"

# ===========================================================================
# 6b.1 Boost + XDR (apt) — MEDCoupling's Renumber/partitioner use Boost.Graph,
#   and MEDLoader defaults to MEDCOUPLING_MEDLOADER_USE_XDR=ON. The container
#   (Debian bullseye) got XDR for free from glibc's Sun-RPC; Ubuntu 26.04 removed
#   rpc/xdr.h from glibc, so provide it via libtirpc (FindXDR already searches the
#   `tirpc` suffix + `libtirpc`). Only the missing packages. Needs sudo (may prompt).
# ===========================================================================
APT_PKGS=(libboost-dev libboost-serialization-dev libboost-regex-dev \
          libboost-filesystem-dev libboost-thread-dev libboost-date-time-dev \
          libboost-chrono-dev libboost-atomic-dev libboost-system-dev \
          libxml2-dev libtirpc-dev)
MISSING=()
for p in "${APT_PKGS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if [ "${#MISSING[@]}" -gt 0 ]; then
  log "Stage 6b.1 — installing Boost/LibXml2/XDR dev packages: ${MISSING[*]}"
  run_logged "stage6b_apt" sudo apt-get install -y "${MISSING[@]}"
  ok "Boost/LibXml2/XDR dev packages installed"
else
  log "Stage 6b.1 — Boost/LibXml2/XDR dev packages already present"
fi

# ===========================================================================
# 6b.2 Sources: SALOME configuration repo (MANDATORY) + MEDCoupling.
# ===========================================================================
CONF_TARBALL="configuration-V9_11_0.tar.gz"
CONF_SHA256="a72f2cc828fbe769f0376cdbc60ee4c3573b4f9ceec5906ffe6bb7f010d08ee7"
CONF_URL="${CONF_URL:-https://github.com/SalomePlatform/configuration/archive/refs/tags/V9_11_0.tar.gz}"
CONF_SRC="$FEM_SRC/configuration-9_11_0"

MC_TARBALL="medcoupling-V9_11_0.tar.gz"
MC_SHA256="11d86030f7552a3b91fe0769784b42e9794b754e88c8b50405b75d130f1cb45a"
MC_URL="${MC_URL:-https://github.com/SalomePlatform/medcoupling/archive/refs/tags/V9_11_0.tar.gz}"
MC_SRC="$FEM_SRC/medcoupling-9_11_0"

# fetch_verify <file> <url> <sha256>
fetch_verify() {
  local f="$1" url="$2" want="$3"
  cd "$FEM_SRC"
  if [ ! -f "$f" ]; then
    [ -n "$url" ] || die "$f not present and no URL configured — place it at $FEM_SRC/$f"
    log "downloading $f"
    run_logged "stage6b_dl_${f%%.*}" wget -O "$f" "$url" \
      || die "download failed for $f — place the tarball at $FEM_SRC/$f and re-run"
  fi
  if [ -n "$want" ] && [ "${VERIFY:-1}" = "1" ]; then
    local got; got="$(sha256sum "$f" | awk '{print $1}')"
    [ "${got,,}" = "${want,,}" ] || die "checksum mismatch for $f\n  expected: $want\n  actual:   $got"
    ok "checksum verified: $f"
  else
    warn "no sha256 pinned for $f — skipping checksum verification"
  fi
}

if [ ! -f "$CONF_SRC/cmake/SalomeMacros.cmake" ]; then
  fetch_verify "$CONF_TARBALL" "$CONF_URL" "$CONF_SHA256"
  run_logged "stage6b_extract_conf" tar -xzf "$CONF_TARBALL" -C "$FEM_SRC"
  [ -f "$CONF_SRC/cmake/SalomeMacros.cmake" ] || die "configuration repo missing SalomeMacros.cmake after extract"
fi
ok "SALOME configuration repo at $CONF_SRC"

# --- Patch a CMake>=4 incompatibility in FindSalomeHDF5.cmake (idempotent) ---
# The finder does `GET_PROPERTY(_lib_lst SOURCE ${HDF5_LIBRARIES} PROPERTY ...)`
# to sniff HDF5's MPI. With a real parallel HDF5, HDF5_LIBRARIES is a multi-entry
# list (libhdf5.so;libz.so;libdl.a;libm.so); CMake>=4 rejects multiple SOURCE
# args -> "GET_PROPERTY given invalid argument .../libz.so" (older CMake in the
# container tolerated it). We supply MPI_ROOT_DIR ourselves, so neutralise the
# sniff by emptying the list — MPI_ROOT_DIR_EXP stays unset (informational only).
FINDHDF5="$CONF_SRC/cmake/FindSalomeHDF5.cmake"
if grep -q 'GET_PROPERTY(_lib_lst SOURCE ${HDF5_LIBRARIES}' "$FINDHDF5"; then
  log "patching FindSalomeHDF5.cmake: neutralise multi-lib SOURCE GET_PROPERTY (CMake>=4)"
  sed -i 's@GET_PROPERTY(_lib_lst SOURCE ${HDF5_LIBRARIES} PROPERTY IMPORTED_LINK_INTERFACE_LIBRARIES_NOCONFIG)@SET(_lib_lst "") # patched: SOURCE lookup on multi-lib list breaks CMake>=4@' "$FINDHDF5"
fi

# --- Patch FindSalomeBoost.cmake for Boost 1.90 + CMake>=4 (idempotent) ------
# The finder forces `Boost_NO_BOOST_CMAKE ON`, i.e. the classic bundled FindBoost
# MODULE. CMake>=4 removed that module (policy CMP0167), so module-mode probing
# fails -> "Boost NOT Found". The host ships BoostConfig.cmake (Boost 1.90), so
# flip the flag OFF to let FIND_PACKAGE(Boost) use CONFIG mode (which exposes the
# same Boost_INCLUDE_DIRS the Renumber module consumes).
FINDBOOST="$CONF_SRC/cmake/FindSalomeBoost.cmake"
if grep -qE 'SET\(Boost_NO_BOOST_CMAKE +ON\)' "$FINDBOOST"; then
  log "patching FindSalomeBoost.cmake: use BoostConfig CONFIG mode (FindBoost module removed in CMake>=4)"
  sed -i -E 's/(SET\(Boost_NO_BOOST_CMAKE +)ON\)/\1OFF)/' "$FINDBOOST"
fi

# SALOME's SALOME_FIND_PACKAGE still calls `FIND_PACKAGE(Boost MODULE ...)` as a
# fallback (SalomeMacros.cmake), and its CONFIG-mode probe uses NO_CMAKE_SYSTEM_PATH
# (so it ignores /usr unless BOOST_ROOT_DIR=/usr). Under CMake>=4 the removed
# FindBoost module makes that MODULE fallback set Boost_FOUND=FALSE, clobbering a
# successful CONFIG result. Drop a tiny FindBoost.cmake shim on the module path
# (the configuration repo's cmake/ dir) that redirects MODULE mode -> CONFIG mode.
BOOST_SHIM="$CONF_SRC/cmake/FindBoost.cmake"
if [ ! -f "$BOOST_SHIM" ]; then
  log "installing FindBoost.cmake shim (module->config redirect for CMake>=4)"
  cat > "$BOOST_SHIM" <<'SHIM'
# Compatibility shim added by stage6b_medcoupling.sh.
# CMake >= 4 removed the bundled FindBoost module (policy CMP0167). SALOME's
# SALOME_FIND_PACKAGE issues a module-mode fallback FIND_PACKAGE(Boost MODULE ...);
# redirect it to the upstream BoostConfig.cmake so Boost is actually detected.
set(Boost_NO_WARN_NEW_VERSIONS 1)
find_package(Boost CONFIG QUIET COMPONENTS ${Boost_FIND_COMPONENTS})
SHIM
fi

if [ ! -f "$MC_SRC/CMakeLists.txt" ]; then
  fetch_verify "$MC_TARBALL" "$MC_URL" "$MC_SHA256"
  run_logged "stage6b_extract_mc" tar -xzf "$MC_TARBALL" -C "$FEM_SRC"
  [ -f "$MC_SRC/CMakeLists.txt" ] || die "MEDCoupling source missing CMakeLists.txt after extract"
fi
ok "MEDCoupling source at $MC_SRC"

# ===========================================================================
# 6b.3 Configure + build + install MEDCoupling.
# ===========================================================================
if [ ! -f "$P_MEDCOUPLING/lib/libmedcoupling.so" ]; then
  log "Stage 6b.3 — configuring MEDCoupling ${V_MEDCOUPLING} (MPI, PTScotch, 64-bit IDs, python)"

  # Dependency locators consumed by the configuration/ finders.
  export CONFIGURATION_ROOT_DIR="$CONF_SRC"
  export HDF5_ROOT_DIR="$P_HDF5"
  export MEDFILE_ROOT_DIR="$P_MED"
  export SCOTCH_ROOT_DIR="$P_SCOTCH"
  export PTSCOTCH_ROOT_DIR="$P_SCOTCH"
  export MPI_ROOT_DIR="$P_OPENMPI"
  export PYTHON_ROOT_DIR="$P_PYTHON"
  # System Boost 1.90 lives under /usr; SALOME's CONFIG-mode probe uses
  # NO_CMAKE_SYSTEM_PATH, so point BOOST_ROOT_DIR at /usr to expose BoostConfig.cmake.
  export BOOST_ROOT_DIR=/usr
  # Our HDF5 is parallel -> FindSalomeHDF5 FATALs unless SALOME_USE_MPI=ON.
  export SALOME_USE_MPI=ON

  # MEDCoupling + the SALOME configuration repo still call
  # cmake_minimum_required(VERSION 2.x/3.x); CMake >= 4.0 removed <3.5 compat.
  # Honor the escape hatch (same fix used for arpack in Stage 5).
  export CMAKE_POLICY_VERSION_MINIMUM=3.5

  MC_BUILD="$FEM_BUILD/medcoupling-9_11_0"
  # Clean re-configure so option changes always take effect.
  rm -rf "$MC_BUILD"; mkdir -p "$MC_BUILD"; cd "$MC_BUILD"

  run_logged "stage6b_cmake" cmake "$MC_SRC" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$P_MEDCOUPLING" \
    -DCMAKE_C_COMPILER="$MPICC" \
    -DCMAKE_CXX_COMPILER="$MPICXX" \
    -DCONFIGURATION_ROOT_DIR="$CONF_SRC" \
    -DHDF5_ROOT_DIR="$P_HDF5" \
    -DMEDFILE_ROOT_DIR="$P_MED" \
    -DSCOTCH_ROOT_DIR="$P_SCOTCH" \
    -DPTSCOTCH_ROOT_DIR="$P_SCOTCH" \
    -DMPI_ROOT_DIR="$P_OPENMPI" \
    -DBOOST_ROOT_DIR=/usr \
    -DPYTHON_ROOT_DIR="$P_PYTHON" \
    -DPYTHON_EXECUTABLE="$PYBIN" \
    -DPYTHON_INCLUDE_DIR="$P_PYTHON/include/python${V_PYTHON%.*}" \
    -DPYTHON_LIBRARY="$P_PYTHON/lib/libpython${V_PYTHON%.*}.so" \
    -DSALOME_USE_MPI=ON \
    -DMEDCOUPLING_MICROMED=OFF \
    -DMEDCOUPLING_USE_MPI=ON \
    -DMEDCOUPLING_USE_64BIT_IDS=ON \
    -DMEDCOUPLING_ENABLE_PYTHON=ON \
    -DMEDCOUPLING_ENABLE_PARTITIONER=ON \
    -DMEDCOUPLING_PARTITIONER_PTSCOTCH=ON \
    -DMEDCOUPLING_PARTITIONER_SCOTCH=OFF \
    -DMEDCOUPLING_PARTITIONER_METIS=OFF \
    -DMEDCOUPLING_PARTITIONER_PARMETIS=OFF \
    -DMEDCOUPLING_ENABLE_RENUMBER=ON \
    -DMEDCOUPLING_BUILD_DOC=OFF \
    -DMEDCOUPLING_BUILD_TESTS=OFF \
    -DMEDCOUPLING_BUILD_PY_TESTS=ON \
    -DMEDCOUPLING_WITH_FILE_EXAMPLES=ON

  run_logged "stage6b_make"    make -j"$FEM_NPROC"
  run_logged "stage6b_install" make install

  [ -f "$P_MEDCOUPLING/lib/libmedcoupling.so" ] || die "MEDCoupling install produced no libmedcoupling.so"
  ok "MEDCoupling ${V_MEDCOUPLING} installed at $P_MEDCOUPLING"
else
  log "Stage 6b.3 — MEDCoupling already installed ($P_MEDCOUPLING/lib/libmedcoupling.so), skipping"
fi

# ===========================================================================
# 6b.4 validation
# ===========================================================================
log "Stage 6b.4 — validating MEDCoupling"

# (a) Core shared libraries the container ships must all be present.
for lib in libinterpkernel libmedcoupling libmedcouplingremapper libmedloader \
           libmedpartitionercpp libparamedloader libparamedmem librenumbercpp; do
  [ -f "$P_MEDCOUPLING/lib/$lib.so" ] || die "missing MEDCoupling library: $lib.so"
done
ok "MEDCoupling core libraries present (incl. ParaMEDMEM + MEDPartitioner + Renumber)"

# (b) PTScotch is the only graph backend (matches container install exactly).
[ -f "$P_MEDCOUPLING/include/MEDPARTITIONER_PTScotchGraph.hxx" ] \
  || die "MEDPartitioner PTScotch backend header missing"
if ls "$P_MEDCOUPLING/include/"MEDPARTITIONER_*Metis*Graph.hxx >/dev/null 2>&1 \
   || ls "$P_MEDCOUPLING/include/"MEDPARTITIONER_ScotchGraph.hxx >/dev/null 2>&1; then
  warn "unexpected non-PTScotch partitioner backend header found (container ships PTScotch only)"
fi
ok "MEDPartitioner PTScotch backend OK"

# (c) medpartitioner CLI tools installed.
[ -x "$P_MEDCOUPLING/bin/medpartitioner" ] || die "medpartitioner CLI missing"
[ -x "$P_MEDCOUPLING/bin/medpartitioner_para" ] || warn "medpartitioner_para (MPI CLI) missing"
ok "medpartitioner CLI present"

# (d) Python: import + 64-bit IDs + MEDLoader .med round-trip + ParaMEDMEM import.
MCPY="$P_MEDCOUPLING/lib/python${V_PYTHON%.*}/site-packages"
export PYTHONPATH="$MCPY:${PYTHONPATH:-}"
export LD_LIBRARY_PATH="$P_MEDCOUPLING/lib:$LD_LIBRARY_PATH"
MC_TEST_DIR="$FEM_BUILD/stage6b-mccheck"; mkdir -p "$MC_TEST_DIR"; cd "$MC_TEST_DIR"
cat > mccheck.py <<'EOF'
import os
import medcoupling as mc
from MEDLoader import WriteUMesh, ReadUMeshFromFile

# 64-bit IDs (must match med_int=long / USE_64BIT_IDS=ON).
assert mc.MEDCouplingSizeOfIDs() == 64, \
    "expected 64-bit IDs, got %d" % mc.MEDCouplingSizeOfIDs()

# Build a tiny 2x2 quad mesh, write to .med, read it back.
arr = mc.DataArrayDouble(9, 2)
k = 0
for j in range(3):
    for i in range(3):
        arr[k] = [float(i), float(j)]; k += 1
m = mc.MEDCouplingUMesh("mesh", 2)
m.setCoords(arr)
m.allocateCells(4)
for j in range(2):
    for i in range(2):
        n0 = j * 3 + i
        m.insertNextCell(mc.NORM_QUAD4, [n0, n0 + 1, n0 + 4, n0 + 3])
m.finishInsertingCells()

fn = os.path.join(os.getcwd(), "mccheck.med")
WriteUMesh(fn, m, True)
m2 = ReadUMeshFromFile(fn, "mesh", 0)
assert m2.getNumberOfCells() == 4, "roundtrip cell count mismatch"
assert m2.getNumberOfNodes() == 9, "roundtrip node count mismatch"

# ParaMEDMEM (MPI parallel kernel) must import.
import ParaMEDMEM  # noqa: F401

print("medcoupling OK: %d cells / %d nodes, sizeof(IDs)=%d, ParaMEDMEM imported"
      % (m2.getNumberOfCells(), m2.getNumberOfNodes(), mc.MEDCouplingSizeOfIDs()))
EOF
MC_OUT="$("$PYBIN" mccheck.py 2>&1)" || die "MEDCoupling python validation failed:\n$MC_OUT"
echo "$MC_OUT"
echo "$MC_OUT" | grep -q "medcoupling OK" || die "MEDCoupling validation did not report OK"
ok "MEDCoupling python (import + 64-bit IDs + MEDLoader round-trip + ParaMEDMEM) OK"

stage_end "$CKPT"
