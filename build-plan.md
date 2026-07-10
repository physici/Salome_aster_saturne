# Native FEM/CFD Stack Build Plan (SALOME-MECA base, no container)

> Goal: install & compile SALOME, code_aster, code_saturne, the SALOME-CFD
> (CFDSTUDY) extension, plus a consistent numerical stack (MPI, MUMPS, PETSc,
> METIS/ParMETIS, ParaViS/ParaView) **natively** on WSL — using SALOME-MECA as
> the base system instead of the singularity container.

---

## 0. Target environment (detected)

| Item          | Value                          |
|---------------|--------------------------------|
| OS            | Ubuntu 26.04 LTS (Resolute)    |
| WSL           | WSL2                           |
| CPU cores     | 32                             |
| RAM           | 81 GiB                         |
| Free disk     | ~950 GB on `/home` mount       |
| Build prefix  | `/opt/fem` (proposed)          |
| Source/work   | `~/FEM-compilation/`           |

Resources are comfortable. Full source builds want ~40–60 GB and lots of RAM
during OCCT / ParaView / code_aster compiles — we have plenty.

---

## 1. Strategy overview

**Chosen approach: hybrid, SALOME-MECA-centric.**

The single biggest de-risking decision: **let code_aster own the fragile
numerical stack** (MUMPS / PETSc / METIS / SCOTCH / MED / HDF5) via its bundled
prerequisites, and align everything else (code_saturne, SALOME) to the *same*
MPI and BLAS.

Guiding rules (violating these is the #1 cause of silent crashes):

1. **One MPI** everywhere — OpenMPI, single version, single prefix.
2. **One BLAS/LAPACK** — OpenBLAS (serial, we parallelise via MPI).
3. **Consistent integer width** — match the container EXACTLY (see §2.4):
   partitioners (METIS/ParMETIS/SCOTCH) use **64-bit** `idx_t`/`SCOTCH_Num`,
   while PETSc `PetscInt` is **32-bit**. These are independent; do not force one
   value across everything.
4. **Version lock** — SALOME-MECA release ↔ code_aster ↔ MED/MEDCoupling must
   match. Pin versions before building anything.
5. **Checkpoint everything** — each stage installs to its own prefix and is
   validated before moving on, so a late failure never forces a full rebuild.

### Build layers

```mermaid
graph TD
    A[Toolchain: gcc/gfortran + system libs] --> B[OpenMPI]
    A --> C[OpenBLAS / LAPACK]
    B --> D[METIS / ParMETIS]
    C --> D
    D --> E[SCOTCH / PT-SCOTCH]
    E --> F[MUMPS]
    F --> G[PETSc]
    G --> H[HDF5 / MED / MEDCoupling]
    H --> I[code_aster + bundled prereqs]
    G --> J[code_saturne]
    K[SALOME binaries] --> L[ParaViS / ParaView]
    K --> M[CFDSTUDY / SALOME-CFD glue]
    J --> M
    I --> N[Env modules / activate script]
    J --> N
    K --> N
```

### 1.1 Build harness & logging (`scripts/env.sh`)

Every stage is a small idempotent bash script that sources `scripts/env.sh` for a
shared set of logging + checkpoint helpers. This harness is what makes a 12-stage,
multi-hour build tractable: failures are localised in seconds and passed stages are
never rebuilt. It has earned its keep — most fixes in this document were found by
reading a `*.FAIL.txt` digest, not by scrolling raw build output.

**Layout it writes to:**

| Path | Written by | Purpose |
| --- | --- | --- |
| `state/<stage>.done` | `ckpt_mark` (via `stage_end`) | Checkpoint stamp (UTC timestamp). Proof the stage **validated**, not just ran. |
| `logs/<stage>.<UTC-ts>.log` | `stage_begin` | Full timestamped master log of one attempt (all stdout+stderr). |
| `logs/<stage>.latest.log` | `stage_begin` | Symlink to the most recent attempt — the file to `tail`. |
| `logs/<step>.log` | `run_logged` | Per-step log (e.g. one `cmake`/`make`/`configure` invocation). |
| `logs/<stage>.FAIL.txt` | `_fail_digest` (on any death) | **Token-cheap failure digest** — the only thing worth reading after a fail. |
| `logs/<stage>.summary` | `stage_end` | One-line PASS record (stage, status, time, log path). |

**Core helpers:**

- **`stage_begin <stage>`** — clears any stale `FAIL.txt`, opens a fresh
  timestamped master log, repoints the `.latest.log` symlink, then
  `exec`-redirects *all* stdout/stderr through `tee` so everything is captured
  while still streaming to the console. Installs an `ERR` trap so even an
  uncaught error produces a digest. Called **after** the early "already done"
  checkpoint exit, so re-runs of finished stages stay silent.
- **`stage_end <stage>`** — only reached if the body ran without dying (i.e.
  validation passed); writes the `.summary` and stamps `state/<stage>.done`.
- **`run_logged <name> <cmd…>`** — runs one command, tees it to its own
  `logs/<name>.log`, and on non-zero exit calls `die` (which triggers the digest
  and exits 1). Used to wrap the heavy `configure`/`cmake`/`make` steps.
- **`ckpt_done <name>`** — the resume gate: `ckpt_done stageN || { … }` skips
  work already proven complete, and dependency checks (`ckpt_done stage1_openmpi`)
  refuse to start a stage whose prerequisites are missing.
- **`log` / `ok` / `warn` / `die`** — consistent, TTY-coloured status lines
  (`[HH:MM:SS]`, `[ OK ]`, `[WARN]`, `[FAIL]`). `die` also emits the digest.

**Why the failure digest matters:** on a death, `_fail_digest` greps the master
log for a curated keyword set (`error:`, `undefined reference`, `configure:
error`, `No such file`, `make *** …`, `Segmentation`, …) and writes the last 40
matches **plus** the last 80 lines to `logs/<stage>.FAIL.txt`. Diagnosing a
failure means reading that ~120-line digest instead of ingesting a multi-thousand
-line raw log — fast to scan and cheap on context. `scripts/status.sh` surfaces
the done-checkpoints, PASS summaries, and any outstanding `FAIL.txt` at a glance.

**Operating contract (per stage):** source `env.sh` → early-exit if
`ckpt_done` → check dependency stamps → `stage_begin` → do the work through
`run_logged` → **validate** (the checkpoint means "validated", not "ran") →
`stage_end`. Everything is idempotent and resumable, so any stage can be re-run
safely and a late failure never forces a full-stack rebuild.

---

## 2. Version matrix — locked & CONFIRMED from SALOME-MECA 2024 container

**Target release: `salome_meca-lgpl-2024.1.0-1-20240327` (Scibian 11 base).**

The rows below were **read directly from the working container's
`profile.sh`** — this is the exact, self-consistent prerequisite set that
`code_aster 17.3.2 (testing_mpi)` was built against. Reproduce these versions
precisely; do **not** mix-and-match patch levels across
MUMPS/PETSc/METIS/ParMETIS/SCOTCH/MED.

> We are on the **`testing_mpi`** line, so the `_testing` prerequisite variants
> apply. The container also carries the `stable` alternates (shown in the Notes
> column) — ignore them for this build.

| Component      | Confirmed version | Notes |
|----------------|-------------------|-------|
| SALOME-MECA    | **2024.1.0** (build 20240327) | Scibian 11 container |
| SALOME         | bundled (**MEDCoupling V9_11_0**) | med-coupling track 9.11 |
| **code_aster** | **17.3.2** (`testing_mpi`) | MPI-parallel build |
| **HDF5**       | **1.10.9** | serial/parallel — confirm below |
| **MED**        | **4.1.1** | file library |
| **MEDCoupling**| **V9_11_0** | field/mesh manipulation |
| **METIS**      | **5.1.0** (`_aster4` patch) | serial partitioner |
| **ParMETIS**   | **4.0.3** (`_aster3` patch) | parallel partitioner |
| **SCOTCH**     | **7.0.4** (`_testing`) | stable alt = `v7.0.1` |
| **MUMPS**      | **5.6.2.2c** (consortium/`_testing`) | stable alt = `5.5.1_consortium_aster1` |
| **PETSc**      | **3.20.5** | incl. petsc4py |
| **TFEL/MFront**| **4.2.0** (`_testing`) | stable alt = `4.1.0` |
| **MGIS**       | **2.2** (`_testing`) | generic interface support |
| **Gmsh**       | **2.12.0** (Linux64 binary) | meshing |
| **Python**     | **3.9** | Scibian 11 / Debian 11 base |
| **OpenMPI**    | **build 4.1.6 from source** (container 4.1.x) | system pkg is 5.0.10 — incompatible, see §2.3 |
| **OpenBLAS**   | system `0.3.32` (`-lopenblas`) | C ABI stable — system pkg OK |
| **ScaLAPACK**  | **build 2.2.x from source** vs our OpenMPI | system pkg linked to OpenMPI 5.0 |
| **GCC/gfortran** | **11** (gcc-10 unavailable on 26.04) | closest old-compatible; see §2.3 |
| **Partitioner int width** | **64-bit** `idx_t`/`SCOTCH_Num` | METIS/ParMETIS/SCOTCH — CONFIRMED from container (see §2.4) |
| **PETSc `PetscInt`** | **32-bit** (`--with-64-bit-indices=0`) | independent of partitioner int width |
| Build variant  | **`gcc-openblas-ompi`** | GCC + OpenBLAS + OpenMPI |

### 2.1 Full prerequisite package list (from container manifest)

```
Metis_aster-510_aster4        # METIS 5.1.0
Mumps-551_consortium_aster1   # MUMPS 5.5.1  (STABLE line — not used here)
Mumps_testing-5622c           # MUMPS 5.6.2.2c (TESTING — our build)
Scotch_aster-v701             # SCOTCH 7.0.1 (STABLE — not used here)
Scotch_testing-v704           # SCOTCH 7.0.4 (TESTING — our build)
Mfront-TFEL410                # TFEL 4.1.0 (STABLE — not used here)
Mfront_testing-TFEL420        # TFEL 4.2.0 (TESTING — our build)
Mgis_testing-...22            # MGIS 2.2
Gmsh_bin-2120Linux64          # Gmsh 2.12.0
```

### 2.2 Foundation + PETSc configuration (CONFIRMED)

Read from the container's `petscvariables`. This is the **exact code_aster PETSc
build** we must reproduce (there is also a separate SALOME-side sequential PETSc
built with f2c BLAS — ignore that one; it serves SMESH, not the solver).

**Foundation (the `gcc-openblas-ompi` variant):**
- Compilers: `CC=mpicc CXX=mpicxx FC=mpif90` → **system OpenMPI** (Debian 11,
  `/usr/lib/x86_64-linux-gnu/openmpi`), wrapping **GCC 10**.
- BLAS/LAPACK: **OpenBLAS** (`--with-blaslapack-lib=-lopenblas`).
- **ScaLAPACK 2.2.0** (`--with-scalapack-lib`), required by parallel MUMPS.
- **32-bit integers** everywhere (`--with-64-bit-indices=0`).
- OpenMP **on** (`--with-openmp=1`), no X, no SSL.
- gfortran quirk: `FCFLAGS="-fno-frontend-optimize -fallow-argument-mismatch"`.
- `LIBS="-lgomp -lz"`.

**PETSc 3.20.5 external/solver set:**

| Feature | How | Version |
|---------|-----|---------|
| MUMPS   | `--with-mumps-lib/-include` (external) | 5.6.2.2c |
| MUMPS deps | SCOTCH+PT-SCOTCH, ParMETIS, ScaLAPACK | 7.0.4 / 4.0.3_aster3 / 2.2.0 |
| HYPRE   | `--download-hypre` | 2.29.0 |
| SuperLU | `--download-superlu` (serial, **not** _dist) | 6.0.1 |
| ML      | `--download-ml` (Trilinos ML) | 13.2.0 |
| SLEPc   | `--download-slepc` + slepc4py | 3.20.1 |
| ARPACK  | via SLEPc `--download-arpack` | 3.9.0 |
| HPDDM   | `--download-hpddm` | (pinned commit) |
| sowing  | `--download-sowing` | 1.1.26-p8 |
| petsc4py| `--with-petsc4py=1` | (bundled) |

**Canonical reproduction configure line** (paths to be re-pointed to `/opt/fem`):

```bash
./configure \
  --prefix=/opt/fem/petsc \
  --with-debugging=0 --with-mpi=1 --with-ssl=0 --with-x=0 \
  --with-64-bit-indices=0 --with-openmp=1 \
  CC=mpicc CXX=mpicxx FC=mpif90 \
  FCFLAGS="-fno-frontend-optimize -fallow-argument-mismatch" \
  LIBS="-lgomp -lz" \
  --with-blaslapack-lib=-lopenblas \
  --with-scalapack-lib="-L/opt/fem/scalapack/lib -lscalapack" \
  --with-mumps-include=/opt/fem/mumps/include \
  --with-mumps-lib="-L/opt/fem/mumps/lib -lzmumps -ldmumps -lmumps_common -lpord \
    -L/opt/fem/scotch/lib -lesmumps -lptscotch -lptscotcherr -lptscotcherrexit \
    -lscotch -lscotcherr -lscotcherrexit \
    -L/opt/fem/parmetis/lib -lparmetis" \
  --download-hypre=hypre-2.29.0.tar.gz \
  --download-superlu=SuperLU_6.0.1.tar.gz \
  --download-ml=trilinos-ml-13.2.0.tar.gz \
  --download-slepc=slepc-3.20.1.tar.gz \
  --download-slepc-configure-arguments="--with-slepc4py --download-arpack=arpack-3.9.0.tar.gz" \
  --download-hpddm --download-sowing=sowing-1.1.26-p8.tar.gz \
  --with-python=1 --with-petsc4py=1
```

> **Consequence for the plan:** since MUMPS is *external* to PETSc (§Stage 4 must
> precede Stage 5) and links ScaLAPACK + PT-SCOTCH + ParMETIS, the build order in
> §1 is confirmed correct. Reuse-our-own-MUMPS (not PETSc `--download-mumps`) is
> the required path — matching the container.

### 2.3 Host toolchain reality (Ubuntu 26.04) — CONFIRMED via apt

The host cannot mirror the container's exact toolchain. Findings after
`apt update`:

| Item | Container (proven) | Host apt offers | Decision |
|------|--------------------|-----------------|----------|
| GCC/gfortran | 10 | **11,12,13,14,15,16** (no 10) | **use gcc/gfortran-11** |
| OpenMPI | 4.1.x (system) | 5.0.10 (`libopenmpi-dev`) | **build 4.1.6 from source** |
| OpenBLAS | system | 0.3.32 (`libopenblas-dev`) | use system pkg |
| ScaLAPACK | 2.2.0 | 2.2.2 (linked to OMPI 5.0) | **build from source vs our OMPI** |

**Why gcc-11 (not 12–16):** the hard-error strictness for implicit-int /
implicit-function-declaration / Fortran arg-mismatch landed in **gcc-14**.
gcc-11/12/13 keep the old-compatible defaults of the container's gcc-10;
gcc-11 is the closest. Still pass `-fallow-argument-mismatch` for legacy Fortran.

**Why source-build OpenMPI 4.1.6 (not system 5.0.10):**
1. OpenMPI 5.0 dropped long-deprecated MPI-1 symbols older code may reference.
2. Fortran `.mod` files are compiler-version-specific — the packaged OpenMPI is
   built with gcc-15, so its `use mpi` / `use mpi_f08` modules are **unusable
   from gfortran-11**. Building OpenMPI ourselves with gcc-11 guarantees module
   compatibility for MUMPS / code_aster.

**Knock-on:** because we run our own OpenMPI, ScaLAPACK/MUMPS/SCOTCH/ParMETIS/
PETSc must all be built against it (already the plan, Stages 1–5). The system
`libscalapack-openmpi-dev` is linked to OpenMPI 5.0 and cannot be reused.

---

### 2.4 Partitioner build spec — CONFIRMED from the container (authoritative)

Extracted directly from the working `SalomeMeca2024_custom.sif`
(squashfs offset 40960) — the installed prereq tree
`/opt/public/20240327/gcc-openblas-ompi/` plus code_aster's `waftools/`.
Reference copies saved under `~/FEM-compilation/refs/container-20240327/`.

**`refs/container-20240327/` inventory** (all files are **pristine SIF extracts**;
patches are applied only by the stage scripts at build time, never stored here):
**Total: 2,080 files, 96 MB.**

| Path inside `refs/container-20240327/` | What it is | Used by |
|---|---|---|
| `medcoupling.build.log` | Container MEDCoupling build log (1 file) | §Stage 6b reference |
| `opt/codeaster/src/waftools/{metis,parmetis,scotch}.py` | waf integer-width checks (3 files) | §2.4 evidence |
| `opt/public/20240327/gcc-openblas-ompi/metis-5.1.0/include/metis.h` | `IDXTYPEWIDTH=64` header (1 file) | §2.4 evidence |
| `opt/public/20240327/gcc-openblas-ompi/parmetis-4.0.3_aster3/include/parmetis.h` | `_aster3` patched header (1 file) | §2.4 evidence |
| `opt/public/20240327/gcc-openblas-ompi/scotch-7.0.4/share/Makefile.inc` | SCOTCH build flags (1 file) | §Stage 3 |
| `opt/public/20240327/gcc-openblas-ompi/mumps-5.6.2.2c/share/Makefile.inc` | MUMPS `Makefile.inc` (1 file; adapted for Stage 4) | §Stage 4 |
| `opt/public/20240327/gcc-openblas-ompi/mumps-5.6.2.2c/include/mumps_int_def.h` | Confirms `MUMPS_INTSIZE32` (1 file) | §Stage 4 |
| `opt/public/20240327/gcc-openblas-ompi/medcoupling-V9_11_0/cmake_files/MEDCouplingConfig.cmake` | CMake config reference (1 file) | §Stage 6b |
| `opt/public/20240327/gcc-openblas-ompi/petsc-v3.20.5/lib/petsc/conf/petscvariables` | Authoritative PETSc build variables (1 file) | §2.2 |
| `opt/public/20240327/gcc-openblas-ompi/petsc-v3.20.5/lib/petsc/conf/reconfigure-arch-linux2-codeaster.py` | Verbatim PETSc configure line (1 file) | §Stage 5 |
| `opt/public/20240327/gcc-openblas-ompi/asrun-2023.0.0/` | `asrun`/astk 2023.0.0 — pure Python 3.9; gated, no public source **(437 files, 4.8 MB)** | §Stage 10 |
| `opt/salome_meca/V2024.1.0_scibian_univ/modules/ASTERSTUDY_202410/` | AsterStudy module — pure Python 3.9; SALOME-MECA only, not public **(1,632 files, 86 MB)** | §Stage 10 |

> The AsterStudy and asrun trees are stored here **unpatched** (raw SIF extract).
> Stage 10 (`stage10_salome_glue.sh`) copies them to `/opt/fem/` and applies the
> SALOME 9.15 compatibility patches idempotently. Keeping the originals here means
> patches can be re-derived cleanly when adapting to a future SALOME version.

> **The prerequisites GitLab repo is access-gated (403 anonymously), and the
> container retains only the *built* libraries + headers + configs, not the
> `_aster` source tarballs.** So Stage 3 is reproduced from **vanilla upstream
> sources** compiled with gcc-11 to **exactly match** the container config below.

**Integer widths (this corrects the earlier "32-bit everywhere" assumption):**

| Lib | `idx_t` / `SCOTCH_Num` | `real_t` | Evidence |
|-----|------------------------|----------|----------|
| METIS 5.1.0(_aster4) | **64-bit** (`IDXTYPEWIDTH 64`) | 32-bit (`REALTYPEWIDTH 32`, float) | installed `metis.h` |
| ParMETIS 4.0.3(_aster3) | **64-bit** (inherits METIS `idx_t`) | 32-bit | installed `parmetis.h` |
| SCOTCH 7.0.4 | **64-bit** (`SCOTCH_Num`/`SCOTCH_Idx`) | — | `Makefile.inc` `-DINTSIZE64 -DIDXSIZE64` |
| PETSc 3.20.5 | `PetscInt` **32-bit** (`--with-64-bit-indices=0`) | — | `petscvariables` |

- The `_aster4` METIS patch makes `metis.h` default to **64-bit** (`#ifdef
  INTSIZE32 → 32 #else → 64`); build METIS with `IDXTYPEWIDTH=64`,
  `REALTYPEWIDTH=32`.

**SCOTCH 7.0.4 `Makefile.inc` (verbatim from container):**
- `CCS=gcc  CCP=mpicc  CCD=mpicc`
- `CFLAGS = -Wl,--no-as-needed -DINTSIZE64 -O3 -fPIC -DCOMMON_FILE_COMPRESS_GZ
  -DCOMMON_PTHREAD -DCOMMON_PTHREAD_AFFINITY_LINUX -DCOMMON_RANDOM_FIXED_SEED
  -DSCOTCH_MPI_ASYNC_COLL -DSCOTCH_RENAME -Drestrict=__restrict -DIDXSIZE64`
- `LDFLAGS = -lz -lm -lrt -pthread -Xlinker --no-as-needed`
- Shared libs: `AR=gcc  ARFLAGS=-shared -o  RANLIB=echo`  (needs flex/bison/zlib).

**Library names code_aster links (from `waftools/`):**
- METIS: `-lmetis` (falls back to `-lparmetis`); ParMETIS: `-lparmetis`.
- SCOTCH: `esmumps scotch scotcherr` (+ MPI: `ptscotch ptscotcherr`).
  **`scotchmetis` variant is FORBIDDEN** for code_aster (FICHE 016627).
- waf verifies `sizeof(idx_t)`, `sizeof(SCOTCH_Num)` == 8 and `real_t` == 4.

---

## 3. Stage-by-stage plan

### Stage 0 — Host preparation ✅ DONE (2026-07-09, PASS)
- [x] Create prefixes: `sudo mkdir -p /opt/fem && sudo chown $USER /opt/fem`
- [x] Create work tree: `~/FEM-compilation/{src,build,logs,prefixes}`
- [x] Install **gcc-11 toolchain** (apt): `gcc-11 g++-11 gfortran-11` and select
      via `update-alternatives` or explicit `CC/CXX/FC` exports (do **not** change
      the system default). *(gcc 11.5.0 installed & validated)*
- [x] Install build tools (apt): `make cmake ninja-build git wget python3-dev
      python3-venv pkg-config autoconf automake libtool flex bison zlib1g-dev
      libxml2-dev libncurses-dev tk-dev`
- [x] Install **CPython 3.9 build headers** (apt, for Stage 4c source build of
      container-matched Python 3.9.2): `libssl-dev libffi-dev libbz2-dev
      libreadline-dev libsqlite3-dev liblzma-dev uuid-dev libgdbm-dev`. Additive
      `-dev` pkgs — do **not** affect the host's system Python 3.14.
      *(added post-hoc; already-run stage0 covered by stage4c's fallback apt step)*
- [x] Install **system OpenBLAS**: `libopenblas-dev` (0.3.32, C ABI stable).
      *(`dgemm` link test OK)*
- [x] Install GUI/GL deps for SALOME: `libglu1-mesa-dev
      libxrender1 libxcursor1 libxft2 libxinerama1 libfontconfig1 mesa-utils`
- [x] **WSL OpenGL check**: renderer = `llvmpipe` (**software** render via
      Mesa/LLVM — GUI works but CPU-bound; revisit for heavy GUI at Stage 9+).
- [ ] Set up `environment-modules` (or a hand-written `activate.sh`).
      *(deferred to Stage 11 integration)*

### Stage 1 — MPI (source build, gcc-11) ✅ DONE (2026-07-09, PASS)
- [x] Build **OpenMPI 4.1.6 from source** with `CC=gcc-11 CXX=g++-11
      FC=gfortran-11` to `/opt/fem/openmpi` (system 5.0.10 pkg is rejected —
      see §2.3).
- [x] Validate: `mpirun --version` shows 4.1.6; run a 4-rank hello-world;
      confirm `mpif90 --showme` uses gfortran-11; Fortran `use mpi` `.mod` compat.
- [x] Export `MPI_HOME`, `PATH`, `LD_LIBRARY_PATH` (via stage scripts).

### Stage 2 — BLAS/LAPACK ✅ validated (folded into stage2 script)
- [x] Use **system OpenBLAS 0.3.32** (`-lopenblas`) — matches container's serial
      OpenBLAS; no source build needed (C ABI is version-stable).
- [x] Validate: link a tiny `dgemm` test against `-lopenblas`.

### Stage 2b — ScaLAPACK (source, vs our OpenMPI) ✅ DONE (2026-07-09, PASS)
- [x] Build **ScaLAPACK 2.2.0 from source** with gcc-11 against `/opt/fem/openmpi`
      + system OpenBLAS → `/opt/fem/scalapack` (system pkg links OMPI 5.0).
      CMake build; `scripts/stage2_scalapack.sh`.
- [x] Validate: BLACS 2x2 grid + `numroc` on 4 ranks over our OpenMPI (link test).
- [x] **CMake 4.x gotcha:** must pass `CMAKE_POLICY_VERSION_MINIMUM=3.5`
      (ScaLAPACK asks for cmake 3.2/2.8, rejected by cmake 4.2.3).

### Stage 3 — Graph partitioners (64-bit ints, container-matched — §2.4) ✅ DONE (2026-07-09, PASS)
- [x] **METIS 5.1.0** vanilla + `IDXTYPEWIDTH=64`, `REALTYPEWIDTH=32` (reproduces
      the `_aster4` default; shared libs, gcc-11). → `/opt/fem/metis`.
- [x] **ParMETIS 4.0.3** vanilla built against that METIS + our OpenMPI, 64-bit
      `idx_t`. → `/opt/fem/parmetis` (also provides its bundled `libmetis`).
- [x] **SCOTCH / PT-SCOTCH 7.0.4** (Inria tag `v7.0.4`) using the container's
      exact `Makefile.inc` (`-DINTSIZE64 -DIDXSIZE64`, shared), incl. `esmumps`.
      → `/opt/fem/scotch`.
- [x] Validate: `sizeof(idx_t)`==8, `sizeof(SCOTCH_Num)`==8, `real_t`==4;
      `ndmetis`/`gpmetis` + a PT-SCOTCH `dgpart` sample over our OpenMPI.
- [x] *Sourcing:* `_aster` tarballs are gated (repo 403); reproduce from vanilla
      upstream matched to the container config (§2.4). Do NOT force 32-bit.
- [x] **CMake gotcha:** METIS/ParMETIS `project()` enables C **and** C++ — pass
      `-DCMAKE_CXX_COMPILER` (`g++-11` / `mpicxx`) or config fails.

### Stage 4 — Sparse direct solver ✅ DONE (2026-07-09, PASS) (`scripts/stage4_mumps.sh`)
- [x] **MUMPS 5.6.2** vanilla (public PETSc mirror, sha256
      `13a2c1aff2bd1aa92fe84b7b35d88f43434019963ca09ef7e8c90821a8f1d59a`) as the
      reproduction of the gated consortium **5.6.2.2c**, linked against Stage 1–3
      (OpenMPI 4.1.6, OpenBLAS+reference LAPACK, ScaLAPACK, METIS/ParMETIS/SCOTCH).
      → `/opt/fem/mumps` (shared libs via MUMPS `make allshared`).
- [x] **Int model CONFIRMED from container** (`mumps-5.6.2.2c/include/mumps_int_def.h`,
      extracted from SIF, saved under `refs/.../mumps-5.6.2.2c/`): built **without
      `-DINTSIZE64`** → `MUMPS_INT` = **32-bit** (`MUMPS_INTSIZE32`), NNZ = 64-bit.
      PORD keeps `-DPORD_INTSIZE64`. (The 64-bit widths of §2.4 apply to the
      *ordering* libs, not to MUMPS' own integer.)
- [x] **Makefile.inc reproduced from the container's own** (saved under `refs/`),
      adaptations = paths re-pointed `/opt/public/20240327 → /opt/fem` + `LMETIS`
      uncommented (our `libparmetis.so` does not re-export `METIS_*`, unlike the
      container's `_aster3` parmetis) + MPI libs supplied by our `mpicc`/`mpif90`
      wrappers (not the container's hard-coded system-OpenMPI list).
      Ordering: `-Dpord -Dmetis -Dscotch -Dparmetis -Dptscotch`; SCOTCH link order
      `esmumps scotch scotcherr scotcherrexit ptscotch ptscotcherr ptscotcherrexit`.
- [x] Build `dmumps`+`zmumps` (+`smumps`/`cmumps`/`mumps_common`/`pord`) — PETSc
      links `-lzmumps -ldmumps -lmumps_common -lpord`.
- [x] Validate: assert libs present + `MUMPS_INTSIZE32`, then run shipped
      `dsimpletest` on 2 ranks over our OpenMPI (checks for a successful solve).

### Stage 4c — Python 3.9 runtime — ✅ PASS (2026-07-09T20:54Z) (`scripts/stage4c_python39.sh`)
> **Why a dedicated stage:** Ubuntu 26.04 ships only Python 3.14; the working
> container runs **Python 3.9.2** (Debian bullseye). petsc4py/slepc4py (Stage 5)
> and code_aster (Stage 7) bind to a specific Python — binding against 3.14 would
> make them unusable by the 3.9-based stack. Confirmed from the SIF.
- [x] Build **CPython 3.9.2** from source (`--enable-shared --enable-optimizations`,
      `altinstall`) → `/opt/fem/python39`. Needs apt build headers (ssl/ffi/
      readline/sqlite/gdbm/...) — installed by the stage (sudo, may prompt).
- [x] Container-pinned packages: **numpy 1.19.5**, **Cython 0.29.21** (cp39 wheels),
      **mpi4py 3.1.5** built from sdist against **our OpenMPI 4.1.6** (`MPICC=mpicc`).
- [x] Validate: `python == 3.9.2`; import numpy/Cython/mpi4py at pinned versions;
      run a 2-rank mpi4py `Bcast`/`Allreduce` over our OpenMPI. **PASS.**
> **FIX (mpi4py 3.1.5 wheel build failed):** the build aborted with
> `TypeError: new_compiler() got an unexpected keyword argument 'dry_run'`.
> Cause: the pip-upgrade step had pulled **setuptools 82** — setuptools ≥ 72.2.0
> removed the `dry_run`/`force` kwargs from `distutils.new_compiler()`, which
> mpi4py 3.1.5's `mpidistutils.py` still passes. Two-part fix in
> `stage4c_python39.sh`: (1) pin **`setuptools<72`** (→ 71.1.0) in the pip-upgrade
> step; (2) add **`--no-build-isolation`** to the mpi4py install so the wheel
> build reuses the env's pinned setuptools instead of pip's isolated overlay
> re-pulling the latest. mpi4py then built cleanly and linked our OpenMPI 4.1.6.

### Stage 5 — PETSc — ✅ PASS (2026-07-09T21:24Z) (`scripts/stage5_petsc.sh`)
> Configure extracted **verbatim** from the container's
> `reconfigure-arch-linux2-codeaster.py` (saved `/tmp/petsc_ref`), re-pointed to
> `/opt/fem` and bound to our Stage-4c Python 3.9.2. **Requires network** (configure
> downloads hypre/superlu/ml/slepc/arpack/hpddm/sowing). Build is the long step.
- [x] Build **PETSc 3.20.5** with the **exact confirmed configure line** from
      §2.2 (extracted verbatim from the container's
      `reconfigure-arch-linux2-codeaster.py`, re-pointed to `/opt/fem`): external
      MUMPS via `--with-mumps-lib`, `--with-64-bit-indices=0`, ScaLAPACK,
      `--download-hypre/superlu/ml/slepc/hpddm/sowing` (bare flags → PETSc 3.20.5
      defaults == container versions), OpenMP on, `PETSC_ARCH=arch-linux2-codeaster`.
- [x] **Python/petsc4py:** configure with `--with-python=1
      --with-python-exec=/opt/fem/python39/bin/python3.9 --with-petsc4py=1`
      (Stage 4c Python 3.9.2 + numpy/Cython) and
      `--download-slepc-configure-arguments="--with-slepc4py --download-arpack"`.
- [x] Do **not** use `--download-mumps` (reused Stage-4 MUMPS — matches container).
- [x] Validate: `make check` (ex19 serial+2-rank, MUMPS, hypre, ml, fortran, python
      all pass) + petsc4py/slepc4py import (PetscInt=int32) + 2-rank CG solve. **PASS.**

> **FIXES (Ubuntu 26.04 vs container toolchain):**
> 1. **sowing/bfort** — PETSc builds it with a PLAIN host C compiler and does not
>    forward `CC=mpicc`; its autoconf then searches `$PATH` for `gcc`/`cc`, absent
>    on 26.04 (only `gcc-11`). Fix: a build-tree `toolchain-shims/bin` with
>    `gcc/cc/g++/c++/gfortran` → gcc-11, prepended to `PATH` (system untouched).
> 2. **petsc4py/slepc4py Cython** — need Cython ≥ 3.0.0 at build time; our runtime
>    pin 0.29.21 is too old so the build auto-fetched the LATEST 3.2.x, whose
>    `ExpressionWriter` dropped `emit_string()` that petsc4py's `cyautodoc.py`
>    calls (`AttributeError`). Fix: install build-time **Cython 3.0.11** for the
>    build, then restore the container runtime pin 0.29.21 once slepc4py is in.
> 3. **ARPACK (arpack-ng 3.9.0)** — its `CMakeLists` requires CMake < 3.5, which
>    26.04's CMake 4.2.x rejects. Fix: `export CMAKE_POLICY_VERSION_MINIMUM=3.5`
>    (honored as an env var by CMake ≥ 4.0), reaching SLEPc's internal cmake call.
> 4. **Idempotent, cheap re-runs** — split build into Phase A (libpetsc+petsc4py,
>    full `make all`/`install`, guard: `petsc4py` present) and Phase B (SLEPc +
>    slepc4py + hpddm via the dedicated `slepc-install hpddm-install` targets
>    against the installed prefix, guard: `slepc4py` present). Retrying SLEPc no
>    longer recompiles PETSc core or petsc4py.
> 5. **Validation quirks tolerated** — `make check` also runs `slepc-check`, which
>    dies on a benign path bug in the downloaded SLEPc makefile (`slepcrules: No
>    such file`); we assert the real example markers instead of the exit code.
>    The petsc4py KSP test explicitly `.destroy()`s all objects to avoid a
>    benign `MPI_ERR_BUFFER` allreduce during PETSc garbage cleanup at MPI
>    finalize (petsc4py + OpenMPI teardown artifact).

### Stage 6 — I/O libraries  (`scripts/stage6_hdf5_med.sh`) ✅ DONE (2026-07-09, PASS)
- [x] **HDF5 1.10.9** — parallel/shared/HL, C-only, built with `mpicc`. Recipe
      verbatim from the container `hdf5.log` (Parallel HDF5 = yes + Parallel
      Filtered Dataset Writes; Fortran/C++ = no; API v110; deflate/zlib).
      Source auto-downloads from HDF Group (sha256 `f5b77f5…`, verified).
- [x] **MED 4.1.1** — recipe verbatim from container `med.log`:
      `CC=mpicc CXX=mpicxx (-std=gnu++98)`, `F77/FC=mpif90 -fdefault-integer-8`
      ⇒ **med_int = long (64-bit, CRITICAL for code_aster)**, parallel HDF5,
      `CPPFLAGS=-DH5_USE_16_API`, python interface. Build wired up and validated
      by a C round-trip that asserts `sizeof(med_int)==8`.
      Source auto-downloads from `files.salome-platform.org/Salome/medfile/`
      (sha256 `a082b705…`, verified). **PASS 2026-07-09** — `med check OK: file
      med-format v4.1.1, sizeof(med_int)=8`.
- [x] **MEDCoupling V9_11_0** — **Stage 6b — ✅ PASS (2026-07-09).** Built from
      `github.com/SalomePlatform/medcoupling` tag `V9_11_0` (sha256 `11d86030…`)
      + SALOME `configuration` repo `V9_11_0` (sha256 `a72f2cc8…`) + our swig 4.0.2.
      See **Stage 6b** section below for the recipe and CMake-4.x fixes.

- [x] Validate: `h5dump --version`; MED C program creates+reopens a `.med` and
      checks the format version + `med_int` width; MED python `import med` (soft).

> **Stage 6 build fixes (Ubuntu 26.04 — no unversioned `gcc`/`g++`, only `-11`):**
>
> *HDF5 1.10.9:*
> 1. **Bootstrap Makefile trap** — the HDF5 tarball ships a top-level `Makefile`,
>    so a `[ -f Makefile ]` pre-clean fired on a fresh extract and ran
>    `make distclean`, which re-invokes `configure` with the default `gcc`
>    (absent on 26.04) → *"C compiler cannot create executables"*. Guard the
>    pre-clean on `config.status` (only present after a real configure) instead.
> 2. **C++ preprocessor probe** — even with `--disable-cxx`, HDF5's configure
>    sanity-checks a C++ preprocessor, defaulted to the missing `g++`, and fell
>    back to `/lib/cpp` → *"C++ preprocessor /lib/cpp fails sanity check"*.
>    Fix: pass `CXX=mpicxx` (wraps g++-11) to the HDF5 configure.
>
> *MED 4.1.1 — two bugs in its shipped `configure`, patched idempotently by the
> script before configure runs:*
> 3. **HDF5 version mis-parse** — the version-extraction `sed` uses a malformed
>    whitespace class `[[ \t]]` (double bracket) that never matches, so the whole
>    `#define H5_VERS_MAJOR 1` line is fed to `expr` → *"expr: syntax error …
>    H5_VERS_MAJOR"* and a bogus *"This HDF5 version … must not be used with
>    med-fichier4.1.1"* abort (it is NOT a real version incompatibility — the
>    container built 4.1.1 against 1.10.9). Fix: `[[ \t]]` → `[ \t]`; version now
>    parses to `1.10.9` (`expr` ⇒ 11009, inside MED's allowed 11002–11100).
> 4. **Parallel-HDF5 mis-detection** — MED's probe
>    `/^#define *H5_HAVE_PARALLEL *1\{0,1\}/` is unanchored, so it also matches
>    `H5_HAVE_PARALLEL_FILTERED_WRITES 1`. Our parallel HDF5 defines **both**, so
>    the `sed` emits two `MED_CATCH_…` tokens; the string-equality test then fails
>    and MED silently decides HDF5 is **serial** (*"HDF version is not a parallel
>    one"*, breaks MPI/container fidelity). Fix: append `q` so `sed` stops after
>    the first match (`…/p;}` → `…/p;q;}`) → single token → parallel detected.
> 5. **swig required for parallel MED — but the host's swig 4.4.0 is too new** —
>    MED ships python wrappers pre-generated for a *serial* build; a parallel
>    (MPI) MED must regenerate them, so configure demands swig (*"Either use
>    --disable-python or --with-swig=yes … embedded python interfaces has been
>    generated without MPI"*). The host swig is 4.4.0, but SWIG 4.3.0 changed
>    `SWIG_Python_AppendOutput()` to take a 3rd `int is_void` arg, while MED
>    4.1.1's typemaps call the OLD 2-arg form → `medmesh_long_wrap.cc` fails with
>    hundreds of *"too few arguments to function SWIG_Python_AppendOutput"*. Fix:
>    step **6.0** builds the container-matched **swig 4.0.2** (Debian-bullseye
>    version, 2-arg API; sha256 `d53be97…` from the Debian pool) from source into
>    `/opt/fem/swig` (`CC=gcc-11 CXX=g++-11 --without-pcre`) and prepends it, so
>    MED regenerates wrappers with the right swig; configure passes
>    `--with-swig=yes`. Container-faithful (its MED shipped the `med` module).
>
> *Validation compile:*
> 6. **Missing HDF5 include path** — the final `medcheck.c` validation compile
>    passed only `-I$P_MED/include`, but `med.h` does `#include <hdf5.h>`, so the
>    build failed with *"fatal error: hdf5.h: No such file or directory"*. The
>    HDF5 and MED builds/installs themselves were fine — only the validation step
>    broke. Fix: add `-I"$P_HDF5/include"` to the `mpicc` validation compile line.


### Stage 6b — MEDCoupling V9_11_0  (`scripts/stage6b_medcoupling.sh`) ✅ DONE (2026-07-09, PASS)
- [x] **MEDCoupling V9_11_0** — CMake build against our stack (HDF5 1.10.9, MED
      4.1.1, PT-Scotch, OpenMPI 4.1.6, Python 3.9.2, swig 4.0.2). Needs the SALOME
      **`configuration`** repo (`V9_11_0`, sha256 `a72f2cc8…`, provides the
      `FindSalome*` CMake finders — **`CONFIGURATION_ROOT_DIR` is mandatory**).
      Installed to `/opt/fem/medcoupling`. Container-faithful options:
      `MICROMED=OFF`, `USE_MPI=ON`, `USE_64BIT_IDS=ON`, `ENABLE_PYTHON=ON`,
      `ENABLE_PARTITIONER=ON` with **PT-Scotch only** (Metis/ParMetis/plain-Scotch
      OFF — matches the container, whose install ships only
      `MEDPARTITIONER_PTScotchGraph.hxx`), `ENABLE_RENUMBER=ON`.
- [x] Validate: core libs present (`libinterpkernel`, `libmedcoupling`,
      `libmedcouplingremapper`, `libmedloader`, `libmedpartitionercpp`,
      `libparamedloader`, `libparamedmem`, `librenumbercpp`); `medpartitioner`
      CLI + PT-Scotch header; python `import medcoupling` with
      `MEDCouplingSizeOfIDs()==64` + a MEDLoader write/read round-trip +
      `import ParaMEDMEM`. **PASS 2026-07-09** — *"medcoupling OK: 4 cells / 9
      nodes, sizeof(IDs)=64, ParaMEDMEM imported"*.

> **Stage 6b build fixes (CMake 4.x on the host vs SALOME's older CMake finders):**
>
> The host CMake is 4.x, which (a) removed pre-3.5 `cmake_minimum_required`
> compatibility, and (b) **removed the bundled `FindBoost` module** (policy
> CMP0167). SALOME's `configuration` finders predate all of this. Fixes, all
> applied idempotently by the script before configure:
> 1. **`<3.5` compat removed** → `export CMAKE_POLICY_VERSION_MINIMUM=3.5`
>    (same escape hatch used for arpack in Stage 5).
> 2. **`FindSalomeHDF5.cmake` `GET_PROPERTY(... SOURCE ...)` crash** — it probes
>    `IMPORTED_LINK_INTERFACE_LIBRARIES_NOCONFIG` on the whole `HDF5_LIBRARIES`
>    *list* (which now includes `libz.so`), and CMake 4.x rejects a SOURCE lookup
>    on a multi-element list. Fix: `sed` neutralises the line (`SET(_lib_lst "")`).
> 3. **Parallel HDF5 requires `SALOME_USE_MPI`** — our HDF5 is MPI-enabled, so
>    `FindSalomeHDF5` FATALs unless told so. Fix: `-DSALOME_USE_MPI=ON` (+ export).
> 4. **XDR not found** — `MEDCOUPLING_MEDLOADER_USE_XDR` defaults ON and pulls in
>    `FIND_PACKAGE(SalomeXDR REQUIRED)`, but Ubuntu 26.04 glibc dropped the Sun
>    RPC `rpc/xdr.h`. Fix: `apt install libtirpc-dev` (FindXDR already searches
>    the `tirpc` suffix + `libtirpc`).
> 5. **Python 3.14 mis-detected** — our altinstall has only `python3.9` (no
>    `python3` symlink), so the finder fell through to the system Python 3.14.
>    Fix: pass explicit `-DPYTHON_EXECUTABLE=/opt/fem/python39/bin/python3.9`,
>    `-DPYTHON_INCLUDE_DIR=…/include/python3.9`,
>    `-DPYTHON_LIBRARY=…/lib/libpython3.9.so` → detected 3.9.2 + our numpy 1.19.5.
> 6. **Boost NOT found (the stubborn one)** — `FindSalomeBoost.cmake` forces the
>    classic `Boost_NO_BOOST_CMAKE ON` (module mode), and SALOME's
>    `SALOME_FIND_PACKAGE` does a CONFIG probe *with* `NO_CMAKE_SYSTEM_PATH*
>    (ignores `/usr` unless `BOOST_ROOT_DIR=/usr`) then an unconditional
>    `FIND_PACKAGE(Boost MODULE)` fallback — which under CMake 4.x hits the
>    **removed** module and clobbers any earlier success to `Boost_FOUND=FALSE`.
>    Three-part fix: (a) `sed` flip `Boost_NO_BOOST_CMAKE ON→OFF`; (b) export
>    `BOOST_ROOT_DIR=/usr` (+ `-D`) so the CONFIG probe sees the host
>    `BoostConfig.cmake` (Boost 1.90); (c) drop a tiny **`FindBoost.cmake` shim**
>    into the configuration repo's `cmake/` dir that redirects the module-mode
>    fallback to `find_package(Boost CONFIG …)`. Result: *"Boost → Found"*.


### Stage 7a — TFEL/MFront 4.2.0 + MGIS 2.2  (`scripts/stage7a_tfel_mgis.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **TFEL/MFront 4.2.0** at `/opt/fem/mfront` (TFELHOME). Python bindings NOT
      built (avoids Boost.Python/Python-version mismatch; code_aster uses C++ only).
      `TFEL_APPEND_VERSION=ON` required to produce `libTFELSystem-4.2.0.so` and
      `tfel-config-4.2.0` / `mfront-4.2.0` executables (code_aster waf requires
      the version suffix).
- [x] **MGIS 2.2** at `/opt/fem/mgis`. Depends on TFEL (`-DTFEL_INSTALL_PATH`).

> **Stage 7a CMake 4.x fixes (TFEL):**
>
> 1. `cmake_policy(SET CMP0005/0026/0053 OLD)` in `CMakeLists.txt` → commented
>    out idempotently (CMake 4.x refuses to set these to OLD).
> 2. `add_definitions` in 4 cmake files use old CMP0005=OLD manual escaping
>    `\\\"\"VALUE\\\"\"` → patched (Python `re.sub`) to `\"VALUE\"` compatible
>    with CMP0005=NEW; otherwise compiler sees identifiers instead of string
>    literals for `OPTIMISATION_FLAGS*`, `COMPILER_FLAGS`, `VERSION`, etc.
> 3. `-Denable-testing=OFF` (NOT `-Denable-tests`; that's a different option);
>    prevents `mtest/tests/unit-tests/CMakeLists.txt` from loading (uses
>    deprecated `LOCATION` property removed in CMake 4.x).

### Stage 7 — code_aster 17.3.2  (`scripts/stage7_codeaster.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **code_aster 17.3.2** at `/opt/fem/codeaster/install/mpi/`. Waf build
      against our full stack (all stages 1–7a). Source at
      `/opt/fem/codeaster/src/` (GitLab archive). WAFBUILD_ENV at
      `/opt/fem/codeaster/env_mpi.sh` (sets all `INCLUDES_*/LIBPATH_*/PYPATH_*`
      env vars for waf discovery and the runtime `run_aster` launcher).
      `--without-repo` (tarball, no Mercurial). `CC=mpicc CXX=mpicxx FC=mpif90`.
- [x] Validate: `run_aster` present; core libs (`libaster.so`, `aster.so`,
      `aster_core.so`, `libAsterMFrOfficial.so`); elements catalog `elem.1`;
      `python3.9 -c "import code_aster"`. **PASS 2026-07-10**.

> **Stage 7 build fixes:**
>
> 1. **`--without-repo`** — waf configure looks for `hg` (Mercurial) to read
>    version info; not present in a GitLab tarball. Fix: add flag so waf creates
>    a stub `pkginfo.py` instead.
> 2. **waf `TaskGen.py` encoding** — waf 2.1.5 uses `latin-1` as default encoding
>    when processing template files; code_aster's `i18n/en-US/aster_messages.po`
>    contains UTF-8 em dashes (`\u2014`) that latin-1 can't encode → `UnicodeEncodeError`
>    at step 8348/8392. Fix: `sed -i 's/latin-1/utf-8/g'` on the extracted
>    `waflib/TaskGen.py` (idempotent; extracted dir not re-created mid-build).
> 3. **Execstack on WSL2** — Fortran-generated trampolines mark the ELF
>    `GNU_STACK` segment `RWE`. The WSL2 kernel (6.6.x) refuses to map it
>    (`mprotect EINVAL`), blocking `import code_aster`. Fix: `patchelf
>    --clear-execstack` on all code_aster `.so` files in `lib64/aster/` (done
>    as a post-install step in the script; `patchelf` installed via apt).
> 4. **Elements catalog `elem.1` missing** — the waf install task runs
>    `catalo/fort.1` which reads `fort.4` (= `cata_ele.ojb`) from the CWD;
>    when waf's cwd is the install dir (not the build catalo dir), `fort.4` is
>    not found → `JEVEUX_26: &CATA.TE.NOMTE` fatal error. Fix: a post-install
>    step in the script explicitly `cd`s into the build catalo dir, runs
>    `mpirun -n 1 python3.9 fort.1`, and copies the generated `elem.1` to
>    `share/aster/`.
> 5. **Install path is `lib64/`** — waf uses `lib64/aster/` (not `lib/aster/`)
>    on x86_64 for the code_aster shared libraries. All script paths adjusted.


### Stage 8 — code_saturne 9.1.0  (`scripts/stage8_code_saturne.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **code_saturne 9.1.0** at `/opt/fem/code_saturne`. Autotools build
      (`sbin/bootstrap` → `configure` → `make` → `make install`). The GitHub
      tag archive is a raw git-archive snapshot that does NOT include the
      generated configure script; `sbin/bootstrap` (= `autoreconf -vif`) creates
      it. Out-of-tree build at `$FEM_BUILD/code_saturne-9.1.0`.
- [x] Configure options: `CC/CXX/FC=mpicc/mpicxx/mpif90`, `PYTHON=python3.9`,
      `--with-mpi`, `--with-hdf5`, `--with-med`, `--with-medcoupling`,
      `--with-petsc` (reads `lib/petsc/conf/petscvariables`), `--with-metis`,
      `--with-scotch` (auto-detects PT-SCOTCH alongside), `--enable-gui`.
- [x] Detected features: MPI ✓, MED + MPI-IO ✓, MEDCoupling + ParaMEDMEM ✓,
      PETSc ✓, METIS ✓, PT-SCOTCH ✓. ParMETIS **not** detected (code_saturne
      looks for `parmetis.h` but our parmetis is METIS-patched for 64-bit; the
      stock configure check fails — functionally fine, PT-SCOTCH handles parallel
      partitioning). **First-attempt PASS 2026-07-10**.
- [x] Validate: `code_saturne info` reports version 9.1.0 with enabled features.

> **Stage order note (Stage 8 ↔ Stage 9):** the implemented script currently
> gates Stage 8 on Stage 9 because the GUI-enabled code_saturne build consumes
> SALOME-bundled Qt/PyQt tools and libraries. Keep this order for reproducibility.
> If Stage 8 was run before SALOME in another workflow, re-run Stage 8 after
> Stage 9 so the GUI pieces are compiled against the active SALOME tree.

### Stage 9 — SALOME 9.15.0  (`scripts/stage9_salome.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **SALOME 9.15.0** installed at `/opt/fem/salome` from the "Linux Universal" binary
      bundle (`SALOME-9.15.0.tar.gz`, 6.1 GB). Self-contained; bundles Qt, Python, VTK,
      OCCT, ParaView — no source compilation needed.
      Launcher: `/opt/fem/salome/salome`. Environment wrapper: `/opt/fem/salome/env_salome.sh`.

> **⚠ Manual download required before running the script:**
>
> The SALOME download server (`files.salome-platform.org`) is bot-protected and
> gated behind a registration form. There is no automated download path.
>
> 1. Open: `https://www.salome-platform.org/?page_id=2430`
> 2. Select **SALOME → 9.15.0 → Linux Universal**
> 3. Accept the brief terms form (no account required)
> 4. Save as: `~/FEM-compilation/src/SALOME-9.15.0.tar.gz`
> 5. Verify MD5: `https://www.salome-platform.org/?page_id=2818`
> 6. Run `./stage9_salome.sh`
>
> The script also accepts the Ubuntu-24.04-native variant
> (`SALOME-9.15.0-native-UB24.04-SRC.tar.gz`) if preferred.

> **Stage 9 fix:**
> `tar -tzf … | head -1` with `set -eo pipefail` → SIGPIPE exit 141 (head closes the
> pipe before tar finishes listing the archive). Fix: run the peek in a `bash -c` subshell
> that doesn't inherit `pipefail`, then strip the top component with `--strip-components=1`.

> **Extracted layout note:** The Linux Universal bundle extracts to `BINARIES-CO7/`
> (CentOS-7 targeted), but the `salome` launcher at the root handles all path setup.
> Python SyntaxWarnings from `salomeContextUtils.py` are cosmetic only (`\[` raw-string
> escapes from Python 3.12+ strictness; SALOME 9.15 uses its own bundled Python).

### Stage 10 — SALOME integration glue  (`scripts/stage10_salome_glue.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **AsterStudy module** — extracted from the SALOME-MECA 2024.1.0 container SIF
      (`ASTERSTUDY_202410`, pure Python targeting Python 3.9, compatible with SALOME
      9.15's bundled Python). Installed to `/opt/fem/salome/BINARIES-CO7/ASTERSTUDY/`.
- [x] **AsterStudy registration via `extra.env.d/40_asterstudy.py`** (auto-loaded by the
      SALOME 9.15 launcher, see the GUI-registration note below). The hook:
        - Registers `ASTERSTUDY_ROOT_DIR` and appends `ASTERSTUDY` to `SALOME_MODULES`
        - Adds the module's `lib/python3.9/site-packages/{salome,}` to `PYTHONPATH` and
          `lib` to `LD_LIBRARY_PATH`
        - Appends the module's `share/salome/resources/asterstudy` catalog dir to
          `SalomeAppConfig` (so the GUI actually lists the module)
        - Sets `ASTER_STABLE=/opt/fem/codeaster/install/mpi` — AsterStudy reads this via
          `os.getenv("ASTER_STABLE")` because `__FORCE_SALOMEMECA__="Yes"` in its
          `configuration.py` (no source patching of the module needed); `ASTER_TESTING`
          set to the same path, plus `FORCE_SALOMEMECA=yes`
- [x] **`asrun` (astk / as_run 2023.0.0)** — extracted from the container SIF
      (`opt/public/20240327/gcc-openblas-ompi/asrun-2023.0.0`, pure Python 3.9) to
      `/opt/fem/asrun`. Required by AsterStudy's **testcase import** (it does
      `from asrun import create_run_instance` / `create_profil` to parse `.export`
      profiles); without it the GUI pops *"Import of asrun package failed!"*. The hook
      adds `asrun/lib/python3.9/site-packages` to `PYTHONPATH` and `asrun/bin` to `PATH`.
- [x] **`lib/aster` → `lib64/aster` symlink** (created in Stage 7 post-install) — needed
      because AsterStudy hardcodes `<ASTER_STABLE>/lib/aster/code_aster` when registering
      the version and resolving the testcase directory; our x86_64 install uses
      `lib64/aster`. Without it the testcase browser is empty.
- [x] Validate: `asterstudy` Python import OK from SALOME's Python 3.9; `run_aster`
      and `code_saturne` launchers confirmed present. **The AsterStudy GUI module now
      appears in and starts from the running SALOME session; the testcase browser lists
      the 4382 validation cases and importing a testcase works. PASS 2026-07-10**.

> **AsterStudy testcase browser/import fixes (2026-07-10):**
> 1. **Empty browser** — AsterStudy's `_force_salomemeca_versions()` registers the
>    code_aster version only if `<ASTER_STABLE>/lib/aster/code_aster` exists and derives
>    `tests_path = <version>/../../share/aster/tests` from it. Our x86_64 install puts the
>    Python package under `lib64/aster`, so nothing registered and `tests_path` resolved
>    to garbage. Fixed with a `lib/aster -> lib64/aster` symlink (Stage 7 step (c)).
> 2. **"Import of asrun package failed!"** — the import operation needs the legacy
>    `asrun`/astk package (`create_profil` parses the `.export`). Provided by extracting
>    `asrun-2023.0.0` from the container to `/opt/fem/asrun` and adding it to `PYTHONPATH`
>    via the `40_asterstudy.py` hook. The full 4382-case validation suite is already
>    installed at `share/aster/tests` (also runnable headless via `run_ctest -R '<pat>'`).

> **AsterStudy "needs the Study directory" run fix (SALOME 9.15) — Stage 10.1c:**
> After saving the study, launching a run aborted with *"This operation needs the Study
> directory. So, you should save the study before executing this operation."*
> Root cause: AsterStudy was built against the SALOME version shipped in SALOME-MECA 2024.
> On stock **SALOME 9.15** the module save/load callbacks
> (`salome/ASTERSTUDYGUI.py:saveFiles/openFiles`) are invoked with an **empty `url`**, so
> AsterStudy never records the saved `.hdf` path:
> - `gui/study.py:Study.url()` returns `''` even after saving → `check_saved()` blocks
>   every run.
> - `reset_history_folder()` sets `history.folder = splitext('')[0] + '_Files' = '_Files'`,
>   which `datamodel/result/mixing.py:Result.folder.setter` rejects as the known
>   *"SALOME Save()"* issue.
> In SALOME 9.15 `salome.myStudy.URL` is a **string attribute** holding the real saved
> path (verified: `''` before save, `/path/study.hdf` after `SaveAs`). Fix recovers the
> url from the kernel study whenever the callback / `Study.url()` finds it empty, patched
> idempotently in **Stage 10.1c** of `stage10_salome_glue.sh` (edits `ASTERSTUDYGUI.py`
> `saveFiles`/`openFiles` and `gui/study.py` `Study.url()`; stale `.pyc` cleared).
> Usage note: the study must still be saved to a real `.hdf` file via SALOME's
> **File → Save / Save As** before running.

> **AsterStudy simulation-execution fixes (SALOME 9.15) — Stage 10.1d + Stage 7 (d):**
> After the study-directory fix, launching a run raised a `TypeError` in
> `gui/dashboard.py:_runCase`. The default **"Salome" runner** discovers code_aster
> versions by calling `as_run --info` and then builds the job command. Three container
> artefacts broke this:
> 1. **`as_run` exited 127** — the extracted asrun ships the container
>    `etc/codeaster/profile.sh` which hard-codes the container venv
>    (`PYTHONEXECUTABLE=/opt/venv/bin/python3`, `PYTHONHOME=/opt/venv`,
>    `LD_LIBRARY_PATH=/opt/venv/lib`). Fixed with an `etc/codeaster/profile_local.sh`
>    (sourced last by `profile.sh`) that points at the SALOME-bundled Python 3.9, unsets
>    `PYTHONHOME`, and strips `/opt/venv/lib`.
> 2. **No version mapping** — `etc/codeaster/aster` declared `default_vers : stable`
>    but had no `vers` entry. Added `vers : stable:<install>/share/aster` (the dir
>    holding `config.txt`+`profile.sh`). `as_run --info` now reports the `stable` version.
> 3. **Wrong version number** — because code_aster is built `--without-repo`, waf wrote
>    `aster_pkginfo.py` with the placeholder `(0, 0, 1)`. AsterStudy's `use_run_aster`
>    feature is gated on `vers >= (15, 4, 0)`, so the stub forced the **legacy `as_run`
>    execution** (incompatible with code_aster 17). Fixed by patching the stub to the
>    real `(17, 3, 2)` (Stage 7 post-install step (d)); `as_run --info` now reports
>    `stable : 17.3.2` and the runner uses `run_aster export`.
> Also exported **`ASTER_TMPDIR`** from the `40_asterstudy.py` hook — the Salome runner
> reads `os.environ["ASTER_TMPDIR"]` directly for localhost jobs. Verified: SALOME lists
> `localhost` as a batch-capable resource, `as_run --vers=stable --getversion_path` →
> `<install>/share/aster`. Restart SALOME so the hook re-exports the new env.

> **Note on CFDSTUDY (code_saturne SALOME GUI module):**
> CFDSTUDY can be acquired from the public GitHub repository:
> [`code-saturne/salome_cfd_extensions`](https://github.com/code-saturne/salome_cfd_extensions).
> In this build it is installed from that source and
> is now installed at `/opt/fem/cfdstudy` — see **Stage 10b** below.

> **AsterStudy MPI CPU field grayed out (SALOME 9.15) — Stage 10.1d:**
> The Run panel's *MPI CPU* spinner was permanently disabled. AsterStudy's
> `common/basics.py:version_ismpi(version)` gates the field on
> `re.search('_mpi', version)`. The extracted `etc/codeaster/aster` and
> `etc/codeaster/astkrc/prefs` declared the version key as plain `stable`
> (no `_mpi` substring), so `version_ismpi()` was always `False`. Fixed
> by renaming the key to `stable_mpi` in both files (idempotent `sed` in
> Stage 10.1d); `as_run --info` now reports `stable_mpi : 17.3.2` and the
> spinner is editable.

> **AsterStudy blank views after reloading an HDF (SALOME 9.15) — Stage 10.1c-2:**
> When the AsterStudy module was already active and the user opened another
> `.hdf`, the DataFiles / DataSettings / Dashboard panes stayed blank. Root
> cause: SALOME 9.15 no longer re-invokes `activate()` after `openFiles()`
> when the module is already the current module, so the workspace views were
> never rebound to the new model. Fixed idempotently in **Stage 10.1c-2** by
> adding `if self.work_space is not None: self._connectWorkspace(); self.update()`
> at the end of `salomegui.load()`.

> **AsterStudy saves not embedded → blank GUI on reload (SALOME 9.15) — Stage 10.1e:**
> After saving a study (Ctrl+S / File→Save) and reopening it, the AsterStudy
> pane was empty and every previously-edited value was lost. Root cause: in
> **SALOME 9.15 the kernel no longer invokes module `saveFiles()` callbacks
> when writing the HDF** (confirmed via debug prints — the entry point is
> never entered on Ctrl+S, File→Save, or File→Save As). Consequence for
> AsterStudy: no `.ajs` is written and the HDF's
> `DATACOMPONENT/<aster_id>/FILE_STREAM` dataset (the .ajs payload) is
> never populated. On reload `openFiles()` extracts an empty stream → blank
> module.
>
> The container-shipped `Study5.hdf` shows the correct layout:
> ```
> DATACOMPONENT/0:1:1/
>   ASCII_STATE     = ['B', '']         # binary payload
>   FILE_STREAM     = |S1 array (bytes) # concatenated files
>   MULTIFILE_STATE = ['S', '']         # single-file (embedded)
> ```
> FILE_STREAM binary format (little-endian):
> ```
> uint32  number_of_files
> for each file:
>   uint32  filename_length (with trailing NUL)
>   N bytes filename (NUL-terminated)
>   uint64  content_length
>   M bytes content
> ```
>
> Fix (Stage 10.1e — `salomegui.py`):
> 1. `_setupSaveHook()` installs a 3-second `QTimer` in `activate()`.
> 2. `_periodic_save_check()` skips if the AsterStudy state is empty
>    (default `CurrentCase` without stages — prevents overwriting a good HDF
>    when the module is activated before `openFiles()` populates the model),
>    then inlines `self.save()` **without** the `self.update()` call (which
>    would reset input fields the user is typing in every 3 s).
> 3. `_inject_ajs_into_hdf()` writes the resulting `.ajs` directly into
>    `DATACOMPONENT/<aster_id>/FILE_STREAM` using `h5py`, mirroring what
>    SALOME's own writer should have done. The ASTERSTUDY component id is
>    discovered via `_find_aster_component()` (scans
>    `STUDY_STRUCTURE/*/COMPONENTDATATYPE` for the entry `"ASTERSTUDY"`).
>
> h5py is exposed to SALOME's Python via `extra.env.d/40_asterstudy.py`
> (Stage 10.2) by appending `BINARIES-CO7/h5py/lib/python3.9/site-packages`
> to `PYTHONPATH` and `BINARIES-CO7/hdf5/lib` to `LD_LIBRARY_PATH`.
> Verified: on Ctrl+S the HDF contains a valid `FILE_STREAM`, and reloading
> the study repopulates every AsterStudy panel including user edits.

### Stage 10b — CFDSTUDY (salome_cfd_extensions)  (`scripts/stage10b_cfdstudy.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **CFDSTUDY** from `github.com/code-saturne/salome_cfd_extensions` (master branch,
      pushed 2026-05-08) at `/opt/fem/cfdstudy`. Autotools build against SALOME 9.15's
      bundled OmniORB, Qt, Python 3.9, KERNEL and GUI modules.
- [x] Install: `libSalomeIDLCFDSTUDY.so`, CORBA Python stubs (`CFDSTUDY_Gen_idl.py`),
      Python GUI module (`CFDSTUDY.py`), `SalomeApp.xml` catalog, Qt resources.
- [x] Registration: `extra.env.d/50_s_cfd_study.py` auto-loaded by SALOME 9.15 launcher.
      Sets `CS_ROOT_DIR`/`CODE_SATURNE_ROOT_DIR`, `CFDSTUDY_ROOT_DIR`, adds the module's
      `lib/python3.9/site-packages/{salome,}` + `code_saturne/lib/python3.9/site-packages`
      to `PYTHONPATH`, appends `CFDSTUDY` to `SALOME_MODULES`, and appends the
      `share/salome/resources/cfdstudy` catalog to `SalomeAppConfig`.

> **Stage 10b build fixes (SALOME 9.15 binary bundle compatibility):**
>
> 1. **`sbin/bootstrap` needed**: GitHub archive lacks the generated `configure`.
> 2. **ABI flag**: SALOME's CentOS-7 bundle uses `_GLIBCXX_USE_CXX11_ABI=0`.
>    Compile with `CXXFLAGS="-D_GLIBCXX_USE_CXX11_ABI=0"`.
> 3. **`SALOMEENVCMD=true`** (noop): pre-set all SALOME paths explicitly; the m4
>    macro only uses it as a fallback to source SALOME's environment.
> 4. **Qt libraries** (`libQt5Core.so.5`, `libicui18n.so.50`): need
>    `$SALOME_BIN/qt/lib` and `$SALOME_BIN/system_dep` in `LD_LIBRARY_PATH` for
>    `lrelease` (Qt translation compiler) to run.
> 5. **`_omniidl.so` for `omniidl -bpython`**: needs
>    `$SALOME_BIN/omniORB/lib/python3.9/site-packages` in `PYTHONPATH`.
> 6. **`install_bin.sh` path substitution never run**: SALOME's bundled scripts
>    (`pyuic5`, `pyrcc5`, etc.) had hardcoded build-machine paths
>    (`/volatile/projet/salome/.../INSTALL`). Applied `install_bin.sh`-equivalent
>    `sed -i` substitution to all files idempotently.
> 7. **`PyQt5.sip` missing for `pyuic5`**: needs
>    `$SALOME_BIN/sip/lib/python3.9/site-packages` in `PYTHONPATH`.
> 8. **`#PYUIC = $(PYUIC5)` commented out in Makefile**: configure detected
>    `PYUIC5` but commented out `PYUIC` because the binary test failed (old
>    hardcoded path). After patching pyuic5, uncomment idempotently.
> 9. **Global env setup**: all SALOME env vars must be exported
>    **unconditionally** (not inside the configure `if`-block), or the cached-
>    configure path skips them and make/install runs with wrong env.
> 10. **Em dashes in bash strings**: `—` in `die`/`warn` args inside `||` chains
>     causes bash parser to see an unclosed `"`. Replaced with `-`.

> **⚠️ SALOME 9.15 third-party GUI-module registration (critical fix, 2026-07-10):**
>
> After Stages 10/10b installed the files, **neither** AsterStudy nor CFDSTUDY appeared
> as GUI modules in the running SALOME session (CFDSTUDY failed with
> `ModuleNotFoundError: No module named 'CFDSTUDYGUI'`; AsterStudy was simply absent).
> Two independent root causes, both diagnosed by dumping the *live* session env with
> `./salome shell env` (isolated `python3 -c "import ..."` tests are **unreliable** —
> they don't replicate the session's `PYTHONPATH`/`SalomeAppConfig`/`LD_LIBRARY_PATH`):
>
> 1. **Wrong Python version in the CFDSTUDY hook.** `50_s_cfd_study.py` derived the
>    Python version from `sys.version_info` of the **launcher's system Python**
>    (Python **3.14** on Ubuntu 26.04), producing non-existent
>    `lib/python3.14/site-packages/salome` paths. The bundled SALOME Python is **3.9**.
>    → **Fix:** hard-code `PYVER = "3.9"` in the hook.
>
> 2. **Launcher overwrites clobber early registration.** AsterStudy had been registered
>    inside the `salome` launcher body (a block right after the `SALOME_MODULES` line).
>    But the launcher later does `setVariable("PYTHONPATH", …, overwrite=True)` (≈line 164)
>    and `setVariable("SalomeAppConfig", …, overwrite=True)` (≈line 695, the GUI block),
>    **wiping** any additions made earlier. CFDSTUDY survived only because its
>    `extra.env.d` hook runs *after* those overwrites.
>    → **Fix:** move AsterStudy registration out of the launcher body into a new
>    `extra.env.d/40_asterstudy.py` hook (removed the launcher-body block entirely).
>
> **How SALOME 9.15 decides to show a GUI module** — all four must hold in-session:
>   1. the module name is in `SALOME_MODULES`;
>   2. `<MODULE>_ROOT_DIR` is set;
>   3. the module's `SalomeApp.xml` directory is on `SalomeAppConfig` (this is what makes
>      the module *appear* in the module bar — the most commonly missed one);
>   4. the GUI Python module (`<MODULE>GUI`, e.g. `CFDSTUDYGUI` / `ASTERSTUDYGUI`) is
>      importable on `PYTHONPATH` (correct `python3.9` path + `code_saturne.gui` +
>      `lib/salome` on `LD_LIBRARY_PATH`).
>
> The **`extra.env.d/*.py` hook mechanism** (loaded by the launcher near line ~1444,
> just before `runSalome`, calling each hook's `init(context, root_dir)`) is the **only
> reliable place** to register third-party modules, because it runs *after* all of the
> launcher's `overwrite=True` resets. Also copied `cfdstudy_setenv.py` onto the module
> path so SALOME's `set_env()` (`importlib.import_module("cfdstudy_setenv")`, wrapped in
> `try/except` so it's optional) treats CFDSTUDY like a native module.
>
> **Validation:** `./salome shell env` confirms both catalogs on `SalomeAppConfig`, both
> `python3.9` paths on `PYTHONPATH`, and both names in `SALOME_MODULES`;
> `importlib.util.find_spec` resolves both `CFDSTUDYGUI` and `ASTERSTUDYGUI`. **Both
> modules now appear in and start from the running SALOME session (user-confirmed).**
> (Importing a `*GUI` module in a *headless* `salome shell python3` aborts with
> `QWidget: Must construct a QApplication before a QWidget` — this is **expected** and
> actually proves the module resolved; the real GUI session has a `QApplication`.)

## code_saturne solver runtime fixes (2026-07-10, post-Stage 10b)

When running code_saturne simulations from CFDSTUDY in SALOME, the solver (`cs_solver`) initially
failed with two categories of errors that required fixes to the SALOME environment hook.

> **Symptom 1: Missing dependency libraries**
>
> ```
> /opt/fem/code_saturne/libexec/code_saturne/cs_solver: error while loading shared
> libraries: libparmetis.so: cannot open shared object file: No such file or directory
> ```
>
> The SALOME hook (`50_s_cfd_study.py`) added only `/opt/fem/code_saturne/lib` to
> `LD_LIBRARY_PATH`, but code_saturne's solver was linked against ParMETIS, METIS,
> SCOTCH, MED, HDF5, MEDCoupling, PETSc, MUMPS, and other dependencies that were not
> on the library path.
>
> → **Fix:** Updated `50_s_cfd_study.py` to loop over all dependency roots and add their
> `lib/` directories to `LD_LIBRARY_PATH` (conditionally, in-place):
> ```
> for dep_root in ["/opt/fem/parmetis", "/opt/fem/metis", "/opt/fem/scotch",
>                  "/opt/fem/med", "/opt/fem/hdf5", "/opt/fem/medcoupling",
>                  "/opt/fem/petsc", "/opt/fem/openmpi", "/opt/fem/scalapack",
>                  "/opt/fem/mumps", "/opt/fem/mfront", "/opt/fem/mgis"]:
>     dep_lib = os.path.join(dep_root, "lib")
>     if os.path.isdir(dep_lib):
>         context.addToLdLibraryPath(dep_lib)
> ```

> **Symptom 2: Gfortran version conflict (GFORTRAN_10 not found)**
>
> After fixing Symptom 1, the solver still failed:
> ```
> /opt/fem/code_saturne/libexec/code_saturne/cs_solver:
>   /opt/fem/salome/BINARIES-CO7/system_dep/libgfortran.so.5:
>   version `GFORTRAN_10' not found (required by /opt/fem/code_saturne/lib/libsaturne-9.1.so)
>   [also needed by /opt/fem/petsc/lib/libpetsc.so.3.20 and /opt/fem/mumps/lib/libdmumps.so]
> ```
>
> The SALOME bundle's CentOS-7-era `libgfortran.so.5` in `BINARIES-CO7/system_dep/` has
> a maximum GFORTRAN version of 8, but our code_saturne/PETSc/MUMPS (built with
> gcc-11 on Ubuntu 26.04) require GFORTRAN_10. The old library was higher on
> `LD_LIBRARY_PATH` (inherited from SALOME's bundle env setup) and shadowed the
> host's newer gfortran.
>
> → **Fix (two-part):**
>
> 1. **Created a hostcompat shim directory** at `/opt/fem/code_saturne/hostcompat/`
>    containing symlinks to the host's compiler runtimes:
>    ```bash
>    mkdir -p /opt/fem/code_saturne/hostcompat
>    ln -sf /usr/lib/x86_64-linux-gnu/libgfortran.so.5.0.0   hostcompat/libgfortran.so.5
>    ln -sf /usr/lib/x86_64-linux-gnu/libquadmath.so.0.0.0   hostcompat/libquadmath.so.0
>    ln -sf /usr/lib/x86_64-linux-gnu/libgomp.so.1.0.0       hostcompat/libgomp.so.1
>    ln -sf /usr/lib/x86_64-linux-gnu/libstdc++.so.6.0.35    hostcompat/libstdc++.so.6
>    ln -sf /usr/lib/x86_64-linux-gnu/libgcc_s.so.1          hostcompat/libgcc_s.so.1
>    ```
>    (The host `libgfortran.so.5` is GFORTRAN_8..16; `objdump -T` confirms it has
>    the required GFORTRAN_10 symbols.)
>
> 2. **Updated the SALOME hook** to **prepend** the hostcompat directory to
>    `LD_LIBRARY_PATH` **before** all other libraries, ensuring host compiler
>    runtimes take precedence over SALOME's old `system_dep` bundle:
>    ```python
>    hostcompat_lib = os.path.join(cs_root, "hostcompat")
>    if os.path.isdir(hostcompat_lib):
>        context.addToLdLibraryPath(hostcompat_lib)  # prepend (runs first)
>    # ... rest of deps added after
>    ```
>    This is **surgical** (only compiler runtimes in hostcompat, not other libs like
>    HDF5/Qt/etc.) and **idempotent** (checks for the dir's existence).

**Verification:**
- `ldd /opt/fem/mumps/lib/libdmumps.so` with hostcompat prepended → all `libgfortran`/`libgomp`/`libquadmath` resolve to `/opt/fem/code_saturne/hostcompat/` (no version errors).
- code_saturne solver now starts and runs CFD simulations successfully.
- AsterStudy continues to work (shares the same fix mechanism).

---

### Stage 11 — Integration & environment  (`scripts/stage11_integration.sh`) ✅ DONE (2026-07-10, PASS)
- [x] **`/opt/fem/activate.sh`** — sourceable environment script. Sets `PATH`,
      `LD_LIBRARY_PATH`, `PYTHONPATH` for the complete stack; exports
      `ASTER_STABLE`, `TFELHOME`, `CS_ROOT_DIR`, `MPI_HOME`, `LC_NUMERIC=C`.
      Provides a `launch_salome` shell function. Safe to source multiple times
      (guarded by `FEM_STACK_ACTIVE`).
- [x] **Smoke tests** (13/13 passed): OpenMPI 4.1.6 (2-rank mpi4py), numpy 1.19.5,
      MEDCoupling 64-bit IDs, petsc4py 3.20.5, mfront-4.2.0, code_aster Python
      import, code_saturne 9.1.0, SALOME launcher + AsterStudy + CFDSTUDY hooks.

**To start testing:**
```bash
source /opt/fem/activate.sh   # set up environment
run_aster --version            # code_aster 17.3.2
code_saturne info --version    # code_saturne 9.1.0
salome                         # SALOME 9.15 GUI (needs WSLg / DISPLAY)
```

---

## 4. Risk register

| Risk | Likelihood | Mitigation |
|------|-----------|------------|
| Version mismatch SALOME↔aster↔MED | High | Pin matrix in §2 before building |
| Integer-width mismatch (partitioners 64-bit vs PETSc 32-bit) | Medium | Match container EXACTLY (§2.4): METIS/ParMETIS/SCOTCH **64-bit** `idx_t`/`SCOTCH_Num`; PETSc `PetscInt` **32-bit** |
| **`_aster` prereq sources gated** (prerequisites repo 403; container keeps binaries only) | **High** | Rebuild from vanilla upstream + container-verified config (§2.4): SCOTCH `Makefile.inc`, METIS/ParMETIS defines & headers |
| MPI/BLAS inconsistency | Medium | One OpenMPI, one OpenBLAS, everywhere |
| **Host toolchain far newer than container** (Ubuntu 26.04 GCC ≥15 vs container GCC 10) | **High** | gcc-10 unavailable on 26.04 → **use gcc-11** (closest old-compatible; gcc-14+ has hard-error strictness). Pass `-fallow-argument-mismatch`/`-std=legacy` as needed |
| **OpenMPI ABI/.mod mismatch** (system OMPI 5.0.10 built w/ gcc-15) | **High** | Build OpenMPI 4.1.6 from source with gcc-11; rebuild ScaLAPACK/MUMPS/SCOTCH/ParMETIS/PETSc against it |
| SALOME source build (Qt/VTK/OCCT) | High | Use prebuilt SALOME binaries |
| WSL OpenGL / GUI rendering | Medium | Validate WSLg early; software-GL fallback |
| code_aster `waf configure` picky | Medium | Use bundled-prereq path |
| Long rebuilds after late failure | Medium | Per-stage prefixes + checkpoints |

**Overall assessment:** ~60–70% clean first-attempt, ~90%+ with iteration.
The bundled-prereq + prebuilt-SALOME choices move us into the high band.

---

## 5. Directory layout

```
~/FEM-compilation/
├── build-plan.md          # this document
├── src/                   # downloaded/cloned sources
├── build/                 # out-of-tree build dirs
├── logs/                  # per-stage build logs
└── prefixes/ -> /opt/fem  # install roots (symlink)

/opt/fem/
├── openmpi/  scalapack/  metis/  scotch/  mumps/  petsc/
├── hdf5/  med/  medcoupling/  code_aster/  code_saturne/  salome/
└── activate.sh            # single environment entrypoint
```

> OpenBLAS is the **system** package (`libopenblas-dev`), not under `/opt/fem`.

---

## 6. Open decisions (resolved from container config)

1. ~~**SALOME-MECA release**~~ → **DECIDED: 2024.1.0** (matches the working
   install).
2. ~~**OpenMPI**~~ → **build 4.1.6 from source with gcc-11**. System pkg is
   5.0.10 (built with gcc-15) — API-removals + `.mod` incompatibility. See §2.3.
3. ~~**PETSc MUMPS**~~ → **reuse our standalone MUMPS** (container uses external
   MUMPS 5.6.2.2c via `--with-mumps-lib`, **not** `--download-mumps`). Confirmed.
4. ~~**SALOME**~~ → **prebuilt binaries** (do not compile Qt/VTK/OCCT/ParaView).
5. ~~**Prefix**~~ → **DECIDED: `/opt/fem`**.
6. ~~**Toolchain**~~ → **DECIDED: gcc/gfortran-11** (gcc-10 not in the 26.04
   archive; gcc-11 is the closest old-compatible compiler — see §2.3).

**All decisions closed.**
