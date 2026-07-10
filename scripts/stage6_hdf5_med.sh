#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# stage6_hdf5_med.sh
#   HDF5 1.10.9 + MED 4.1.1 — the mesh/field I/O layer under code_aster,
#   code_saturne and MEDCoupling.
#
#   Both recipes are reproduced VERBATIM from the SALOME-MECA 2024 container's
#   own build logs (opt/public/20240327/gcc-openblas-ompi/.installed/{hdf5,med}.log),
#   re-pointed at /opt/fem and bound to OUR OpenMPI 4.1.6 + Python 3.9.2.
#
#   6.1 HDF5 1.10.9  (container hdf5.log config summary)
#       CC=mpicc; Parallel HDF5 = YES (+ Parallel Filtered Dataset Writes);
#       Shared C library = yes; Fortran = NO; C++ = NO; High-level lib = yes;
#       Threadsafety = no; Default API mapping = v110; I/O filters = deflate(zlib).
#
#   6.2 MED 4.1.1  (container med.log config summary)
#       C=mpicc  CXX=mpicxx (-std=gnu++98)  F77/FC=mpif90 (-fdefault-integer-8)
#       => **med_int = long (64-bit)**, HDF5 1.10.9 (parallel), shared libs,
#       CPPFLAGS=-DH5_USE_16_API, Python (3.9) interface. Links -lhdf5.
#       The 64-bit med_int is CRITICAL for code_aster compatibility.
#
#   MED source: med-4.1.1.tar.gz auto-downloads from files.salome-platform.org
#   (/Salome/medfile/, sha256 a082b705…, verified). HDF5 downloads from the HDF
#   Group. Both fetches are checksum-pinned.
#
#   MEDCoupling V9_11_0 is intentionally NOT built here — it is a separate CMake
#   build (public source: github.com/SalomePlatform/medcoupling tag V9_11_0) that
#   also needs the SALOME `configuration` repo and swig; it will be Stage 6b.
#
#   Idempotent & checkpointed. No sudo (installs into $FEM_PREFIX).
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

CKPT="stage6_hdf5_med"
if ckpt_done "$CKPT"; then
  ok "Stage 6 already complete ($FEM_STATE/$CKPT.done). Nothing to do."
  exit 0
fi

# Hard dependencies.
ckpt_done "stage1_openmpi"   || die "run ./stage1_openmpi.sh first (mpicc/mpicxx/mpif90)"
ckpt_done "stage4c_python39" || die "run ./stage4c_python39.sh first (Python 3.9 for MED module)"

stage_begin "$CKPT"
fem_prepare_dirs

# --- Toolchain & runtime search paths --------------------------------------
# OUR OpenMPI must win over any system MPI; HDF5 libs must be visible so MED's
# configure link tests (and the validation programs) resolve -lhdf5.
export PATH="$P_OPENMPI/bin:$P_PYTHON/bin:$PATH"
export LD_LIBRARY_PATH="$P_OPENMPI/lib:$P_HDF5/lib:$P_MED/lib:$P_PYTHON/lib:${LD_LIBRARY_PATH:-}"

MPICC="$P_OPENMPI/bin/mpicc"
MPICXX="$P_OPENMPI/bin/mpicxx"
MPIF90="$P_OPENMPI/bin/mpif90"
PYBIN="$P_PYTHON/bin/python3.9"

require_cmd make; require_cmd wget; require_cmd tar
require_cmd "$MPICC"; require_cmd "$MPICXX"; require_cmd "$MPIF90"
[ -x "$PYBIN" ] || die "python3.9 missing (rerun Stage 4c)"

# fetch_verify <file> <url> <sha256|"">   (empty sha => skip verification)
fetch_verify() {
  local f="$1" url="$2" want="$3"
  cd "$FEM_SRC"
  if [ ! -f "$f" ]; then
    [ -n "$url" ] || die "$f not present and no URL configured — place it at $FEM_SRC/$f"
    log "downloading $f"
    run_logged "stage6_dl_${f%%.*}" wget -O "$f" "$url" \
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

# ===========================================================================
# 6.0 swig 4.0.2  (container / Debian-bullseye version) — source build.
#   MED's parallel build regenerates its python wrappers with swig. The host
#   ships swig 4.4.0, but SWIG 4.3.0 changed SWIG_Python_AppendOutput() to take a
#   3rd `int is_void` arg; MED 4.1.1's typemaps still call the OLD 2-arg form, so
#   the generated medmesh_long_wrap.cc fails with hundreds of "too few arguments
#   to function SWIG_Python_AppendOutput". The container used swig 4.0.2 (2-arg
#   API); build that into $FEM_PREFIX/swig and prepend it so MED sees the right
#   swig. No sudo (installs under $FEM_PREFIX).
# ===========================================================================
SWIG_PREFIX="$FEM_PREFIX/swig"
SWIG_TARBALL="swig-4.0.2.tar.gz"
SWIG_SHA256="d53be9730d8d58a16bf0cbd1f8ac0c0c3e1090573168bfa151b01eb47fa906fc"
SWIG_URL="${SWIG_URL:-http://deb.debian.org/debian/pool/main/s/swig/swig_4.0.2.orig.tar.gz}"
SWIG_SRC="$FEM_SRC/swig-4.0.2"

if [ ! -x "$SWIG_PREFIX/bin/swig" ]; then
  log "Stage 6.0 — building swig 4.0.2 (container-matched; 2-arg AppendOutput)"
  if [ ! -f "$SWIG_SRC/configure" ]; then
    fetch_verify "$SWIG_TARBALL" "$SWIG_URL" "$SWIG_SHA256"
    run_logged "stage6_extract_swig" tar -xzf "$SWIG_TARBALL" -C "$FEM_SRC"
    [ -f "$SWIG_SRC/configure" ] || die "swig source not found at $SWIG_SRC after extract"
  fi
  cd "$SWIG_SRC"
  [ -f config.status ] && run_logged "stage6_swig_distclean" make distclean || true
  # gcc/g++ are unversioned-absent on 26.04 -> pass gcc-11/g++-11 explicitly.
  # --without-pcre: PCRE is only used for %rename regex; MED does not need it.
  run_logged "stage6_swig_configure" env CC="$FEM_CC" CXX="$FEM_CXX" ./configure \
    --prefix="$SWIG_PREFIX" --without-pcre
  run_logged "stage6_swig_make"    make -j"$FEM_NPROC"
  run_logged "stage6_swig_install" make install
  [ -x "$SWIG_PREFIX/bin/swig" ] || die "swig build produced no $SWIG_PREFIX/bin/swig"
  ok "swig 4.0.2 installed at $SWIG_PREFIX"
else
  log "Stage 6.0 — swig 4.0.2 already installed ($SWIG_PREFIX/bin/swig), skipping"
fi
# Prepend so MED's configure/build uses swig 4.0.2, not the host's 4.4.0.
export PATH="$SWIG_PREFIX/bin:$PATH"
require_cmd swig
ok "swig in use: $(command -v swig) ($(swig -version 2>/dev/null | awk '/SWIG Version/{print $3}'))"

# ===========================================================================
# 6.1 HDF5 1.10.9  (parallel, shared, HL; C only — matches container)
# ===========================================================================
HDF5_TARBALL="hdf5-${V_HDF5}.tar.gz"
HDF5_SHA256="f5b77f59b705a755a5a223372d0222c7bc408fe8db6fa8d9d7ecf8bce291b8dd"
HDF5_URL="${HDF5_URL:-https://support.hdfgroup.org/ftp/HDF5/releases/hdf5-1.10/hdf5-${V_HDF5}/src/hdf5-${V_HDF5}.tar.gz}"
HSRC="$FEM_SRC/hdf5-${V_HDF5}"

if [ ! -f "$P_HDF5/lib/libhdf5.so" ]; then
  log "Stage 6.1 — building HDF5 ${V_HDF5} (parallel/shared/HL)"

  if [ ! -f "$HSRC/configure" ]; then
    fetch_verify "$HDF5_TARBALL" "$HDF5_URL" "$HDF5_SHA256"
    run_logged "stage6_extract_hdf5" tar -xzf "$HDF5_TARBALL" -C "$FEM_SRC"
    [ -f "$HSRC/configure" ] || die "HDF5 source not found at $HSRC after extract"
  fi

  cd "$HSRC"
  # Clean any half-configured tree so re-runs start from a known state. Guard on
  # config.status (only present after a REAL configure) — the HDF5 tarball ships
  # a bootstrap Makefile that would otherwise run configure with the default
  # `gcc` (absent on 26.04; only gcc-11) before our CC=mpicc configure runs.
  [ -f config.status ] && run_logged "stage6_hdf5_distclean" make distclean || true

  run_logged "stage6_hdf5_configure" env CC="$MPICC" CXX="$MPICXX" ./configure \
    --prefix="$P_HDF5" \
    --enable-build-mode=production \
    --enable-shared --disable-static \
    --enable-parallel \
    --disable-fortran --disable-cxx \
    --enable-hl \
    --with-zlib

  run_logged "stage6_hdf5_make"    make -j"$FEM_NPROC"
  run_logged "stage6_hdf5_install" make install

  [ -f "$P_HDF5/lib/libhdf5.so" ] || die "HDF5 install produced no libhdf5.so"
  ok "HDF5 ${V_HDF5} installed at $P_HDF5"
else
  log "Stage 6.1 — HDF5 already installed ($P_HDF5/lib/libhdf5.so), skipping"
fi

# ===========================================================================
# 6.2 MED 4.1.1  (med_int=long via -fdefault-integer-8; parallel HDF5; python)
# ===========================================================================
MED_TARBALL="med-${V_MED}.tar.gz"
MED_SHA256="${MED_SHA256:-a082b705d1aafe95d3a231d12c57f0b71df554c253e190acca8d26fc775fb1e6}"
MED_URL="${MED_URL:-https://files.salome-platform.org/Salome/medfile/med-${V_MED}.tar.gz}"
MSRC="$FEM_SRC/med-${V_MED}"

if [ ! -f "$P_MED/lib/libmed.so" ]; then
  log "Stage 6.2 — building MED ${V_MED} (med_int=long, parallel HDF5, python)"

  if [ ! -f "$MSRC/configure" ]; then
    fetch_verify "$MED_TARBALL" "$MED_URL" "$MED_SHA256"
    run_logged "stage6_extract_med" tar -xzf "$MED_TARBALL" -C "$FEM_SRC"
    [ -f "$MSRC/configure" ] || die "MED source not found at $MSRC after extract"
  fi

  # --- Patch two bugs in MED 4.1.1's configure (idempotent) ----------------
  # (1) The HDF5 version-extraction sed uses a malformed whitespace class
  #     `[[ \t]]` (double bracket) that never matches, so the whole `#define`
  #     line is fed to `expr` -> "expr: syntax error ... H5_VERS_MAJOR" and a
  #     bogus "version must not be used" abort. Fix: `[[ \t]]` -> `[ \t]`.
  # (2) The parallel-HDF5 probe uses an UNanchored pattern
  #     `/^#define *H5_HAVE_PARALLEL *1\{0,1\}/` which also matches
  #     `H5_HAVE_PARALLEL_FILTERED_WRITES 1` — our HDF5 defines BOTH, so the sed
  #     emits two `MED_CATCH_...` lines and the string-equality test fails,
  #     making MED believe HDF5 is serial (breaks MPI/container fidelity). Fix:
  #     add `q` so sed stops after the first match (single token -> test passes).
  if grep -q '\[\[ \\t\]\]' "$MSRC/configure"; then
    log "patching MED configure: HDF5 version-parse whitespace class"
    sed -i 's/\[\[ \\t\]\]/[ \t]/g' "$MSRC/configure"
  fi
  if grep -q 'MED_CATCH_H5_HAVE_PARALLEL/p;}' "$MSRC/configure"; then
    log "patching MED configure: parallel-HDF5 probe (stop after first match)"
    sed -i 's#MED_CATCH_H5_HAVE_PARALLEL/p;}#MED_CATCH_H5_HAVE_PARALLEL/p;q;}#' "$MSRC/configure"
  fi

  # swig (ensured in 6.0) regenerates MED's python wrappers for the parallel build.
  cd "$MSRC"
  [ -f config.status ] && run_logged "stage6_med_distclean" make distclean || true

  run_logged "stage6_med_configure" env \
    CC="$MPICC" CXX="$MPICXX" F77="$MPIF90" FC="$MPIF90" \
    CXXFLAGS="-std=gnu++98" \
    FFLAGS="-fdefault-integer-8" \
    FCFLAGS="-fdefault-integer-8 -fno-frontend-optimize -fallow-argument-mismatch" \
    CPPFLAGS="-DH5_USE_16_API" \
    PYTHON="$PYBIN" \
    ./configure \
      --prefix="$P_MED" \
      --with-hdf5="$P_HDF5" \
      --with-swig=yes \
      --enable-shared --disable-static

  run_logged "stage6_med_make"    make -j"$FEM_NPROC"
  run_logged "stage6_med_install" make install

  [ -f "$P_MED/lib/libmed.so" ] || die "MED install produced no libmed.so"
  ok "MED ${V_MED} installed at $P_MED"
else
  log "Stage 6.2 — MED already installed ($P_MED/lib/libmed.so), skipping"
fi

# ===========================================================================
# 6.3 validation
# ===========================================================================
log "Stage 6.3 — validating HDF5 + MED"

# (a) HDF5: parallel wrapper present + correct version.
[ -x "$P_HDF5/bin/h5pcc" ] || die "h5pcc (parallel HDF5 compiler wrapper) missing — not a parallel build?"
H5VER="$("$P_HDF5/bin/h5dump" --version 2>/dev/null | awk '{print $NF}')"
[ "$H5VER" = "$V_HDF5" ] || die "HDF5 version mismatch: got '$H5VER', want $V_HDF5"
ok "HDF5 ${H5VER} (parallel) OK"

# (b) MED: link a tiny C program that creates + reopens a .med file and reads
#     back its version. Proves libmedC/libmed/-lhdf5 link and med_int width.
MED_TEST_DIR="$FEM_BUILD/stage6-medcheck"
mkdir -p "$MED_TEST_DIR"; cd "$MED_TEST_DIR"
cat > medcheck.c <<'EOF'
#include <med.h>
#include <stdio.h>
int main(void) {
    med_idt f = MEDfileOpen("stage6_check.med", MED_ACC_CREAT);
    if (f < 0) { fprintf(stderr, "MEDfileOpen(CREAT) failed\n"); return 1; }
    if (MEDfileClose(f) < 0) { fprintf(stderr, "MEDfileClose failed\n"); return 2; }
    f = MEDfileOpen("stage6_check.med", MED_ACC_RDONLY);
    if (f < 0) { fprintf(stderr, "MEDfileOpen(RDONLY) failed\n"); return 3; }
    med_int major = 0, minor = 0, release = 0;
    MEDfileNumVersionRd(f, &major, &minor, &release);
    MEDfileClose(f);
    printf("med check OK: file med-format v%d.%d.%d, sizeof(med_int)=%zu\n",
           (int)major, (int)minor, (int)release, sizeof(med_int));
    return 0;
}
EOF
run_logged "stage6_med_check_build" "$MPICC" -I"$P_MED/include" -I"$P_HDF5/include" medcheck.c \
  -L"$P_MED/lib" -lmedC -lmed \
  -L"$P_HDF5/lib" -lhdf5 \
  -Wl,-rpath,"$P_MED/lib" -Wl,-rpath,"$P_HDF5/lib" \
  -o medcheck
MED_OUT="$("$MED_TEST_DIR/medcheck")" || die "MED validation program failed to run"
echo "$MED_OUT"
echo "$MED_OUT" | grep -q "med check OK" || die "MED validation did not report OK"
# med_int must be 8 bytes (long) to match the container / code_aster.
echo "$MED_OUT" | grep -q "sizeof(med_int)=8" \
  || die "MED built with wrong integer width (expected sizeof(med_int)=8 / long)"
ok "MED ${V_MED} (med_int=long) read/write OK"

# (c) MED python module (best-effort — container built it; warn if absent).
if "$PYBIN" -c "import med" 2>/dev/null; then
  ok "MED python module importable in $PYBIN"
else
  warn "MED python module not importable (swig/python interface skipped) — non-fatal"
fi

stage_end "$CKPT"
