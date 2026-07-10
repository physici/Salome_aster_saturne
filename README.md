# FEM-compilation — Native FEM/CFD Stack Build

This folder contains everything needed to reproduce a full native installation of
**SALOME 9.15 + code_aster 17.3.2 + code_saturne 9.1.0** on Ubuntu 26.04 (WSL2),
without a Singularity/Apptainer container at runtime.

The target is a self-consistent numerical stack (OpenMPI, MUMPS, PETSc, METIS/
ParMETIS/SCOTCH, HDF5/MED/MEDCoupling, TFEL/MGIS) installed to `/opt/fem`, with
the AsterStudy and CFDSTUDY GUI modules integrated into a stock SALOME binary bundle.

The code is mostly created by Claude Opus 4.8. It worked on my system which was a
freshly created Ubuntu 26.04 WSL distro.

---
## Troubleshooting
Compilation usually worked without issues according to the scripts. Errors appear during execution 
of Salome. When I encounter an Claude Opus 4.8 is usually able to solve the issue.

It mostly concerned:
- mpi versions (Salome native vs. newly build) and library injections
- aster study not saving correctly / GUIs not being populated

All things should be patched by the scripts, but I made have missed some. Just ask Claude...

## Key files

| File / folder | Purpose |
|---|---|
| `build-plan.md` | **The authoritative guide.** Version matrix, design decisions, stage-by-stage instructions, build fixes, and all lessons learned. Read this first. |
| `scripts/` | One idempotent bash script per build stage (see below). |

---

## `scripts/` — build stage scripts

All scripts source `env.sh` for shared paths, versions, logging helpers, and
checkpoint guards. Every stage is idempotent: re-running a completed stage is a
no-op. Failures write a compact digest to `logs/<stage>.FAIL.txt`.

| Script | What it builds | Install prefix |
|---|---|---|
| `env.sh` | Shared config, helpers, `run_logged`/`stage_begin`/`stage_end` | — |
| `status.sh` | Prints done checkpoints, PASS summaries, outstanding FAIL digests | — |
| `stage0_host_prep.sh` | apt packages (gcc-11, cmake, build tools, GL/GUI deps, Python 3.9 headers) | system |
| `stage1_openmpi.sh` | OpenMPI 4.1.6 (source, gcc-11) | `/opt/fem/openmpi` |
| `stage2_scalapack.sh` | ScaLAPACK 2.2.0 (source, vs our OpenMPI) | `/opt/fem/scalapack` |
| `stage3_partitioners.sh` | METIS 5.1.0, ParMETIS 4.0.3, SCOTCH/PT-SCOTCH 7.0.4 (64-bit `idx_t`) | `/opt/fem/{metis,parmetis,scotch}` |
| `stage4_mumps.sh` | MUMPS 5.6.2 shared libs | `/opt/fem/mumps` |
| `stage4c_python39.sh` | CPython 3.9.2 + numpy/Cython/mpi4py | `/opt/fem/python39` |
| `stage5_petsc.sh` | PETSc 3.20.5 + petsc4py + SLEPc/slepc4py | `/opt/fem/petsc` |
| `stage6_hdf5_med.sh` | swig 4.0.2, HDF5 1.10.9 (parallel), MED 4.1.1 | `/opt/fem/{swig,hdf5,med}` |
| `stage6b_medcoupling.sh` | MEDCoupling V9_11_0 + Python bindings | `/opt/fem/medcoupling` |
| `stage7a_tfel_mgis.sh` | TFEL/MFront 4.2.0, MGIS 2.2 | `/opt/fem/{mfront,mgis}` |
| `stage7_codeaster.sh` | code_aster 17.3.2 (waf, MPI build) | `/opt/fem/codeaster` |
| `stage8_code_saturne.sh` | code_saturne 9.1.0 (autotools) | `/opt/fem/code_saturne` |
| `stage9_salome.sh` | SALOME 9.15.0 binary bundle | `/opt/fem/salome` |
| `stage10_salome_glue.sh` | AsterStudy + asrun integration, SALOME 9.15 patches | `/opt/fem/salome/…` + `/opt/fem/asrun` |
| `stage10b_cfdstudy.sh` | CFDSTUDY (salome_cfd_extensions, code_saturne GUI) | `/opt/fem/cfdstudy` |
| `stage11_integration.sh` | `activate.sh` environment script, smoke tests | `/opt/fem/activate.sh` |

The auxiliary files `fort.4`, `fort.8`, `fort.9`, `glob.1`, `vola.1` are data
files used during the code_aster elements catalog build (stage 7).

**Typical workflow:**
```bash
# Check current state of all stages
~/FEM-compilation/scripts/status.sh

# Run a stage (example)
cd ~/FEM-compilation/scripts && ./stage1_openmpi.sh

# On failure — read only the digest, not the full log
cat ~/FEM-compilation/logs/stage1_openmpi.FAIL.txt

# Activate the built stack
source /opt/fem/activate.sh
```

---

## Required SIF container artefacts

Two components of the stack are **not publicly available** and must be extracted
from a SALOME-MECA Singularity/Apptainer container image before running stage 10.
The reference container is:

> `salome_meca-lgpl-2024.1.0-1-20240327-scibian-11.sif` (SALOME-MECA 2024.1.0, build 20240327, Scibian 11)
> squashfs offset: **40960**

These files exceed GitHub's 25 MB file size limit and are therefore **not stored
in this repository**. Store the tarball externally (e.g. a shared drive or object
storage) alongside this repo.

### What needs to be extracted

| SIF source path | Files | Purpose |
|---|---|---|
| `opt/public/20240327/gcc-openblas-ompi/asrun-2023.0.0` | 437 files, 4.8 MB | `asrun`/astk 2023.0.0 — pure Python 3.9; required by AsterStudy testcase import (`create_run_instance`/`create_profil`); no public source |
| `opt/salome_meca/V2024.1.0_scibian_univ/modules/ASTERSTUDY_202410` (`bin/`, `lib/`, `share/`) | 1,632 files, 86 MB | AsterStudy GUI module — pure Python 3.9; SALOME-MECA exclusive, not publicly available |

I did build the `ASTERSTUDY` GUI module later myself, but I keep this extraction as reference.

In addition, the following small reference files (headers, build configs, logs)
are needed to reproduce the build configuration. These are small enough to store
in the repo under `refs/container-20240327/` but are documented here for
completeness:

| SIF source path | Purpose |
|---|---|
| `opt/codeaster/src/waftools/{metis,parmetis,scotch}.py` | waf integer-width checks (§2.4 evidence) |
| `opt/public/…/metis-5.1.0/include/metis.h` | Confirms `IDXTYPEWIDTH=64` |
| `opt/public/…/parmetis-4.0.3_aster3/include/parmetis.h` | Confirms 64-bit `idx_t` (`_aster3` patch) |
| `opt/public/…/scotch-7.0.4/share/Makefile.inc` | Verbatim SCOTCH build flags for stage 3 |
| `opt/public/…/mumps-5.6.2.2c/share/Makefile.inc` | MUMPS `Makefile.inc` (adapted for stage 4) |
| `opt/public/…/mumps-5.6.2.2c/include/mumps_int_def.h` | Confirms `MUMPS_INTSIZE32` |
| `opt/public/…/medcoupling-V9_11_0/cmake_files/MEDCouplingConfig.cmake` | MEDCoupling CMake reference (stage 6b) |
| `opt/public/…/petsc-v3.20.5/lib/petsc/conf/petscvariables` | Authoritative PETSc build variables (stage 5) |
| `opt/public/…/petsc-v3.20.5/lib/petsc/conf/reconfigure-arch-linux2-codeaster.py` | Verbatim PETSc configure line (stage 5) |
| `medcoupling.build.log` (root of SIF filesystem) | Container MEDCoupling build log (reference) |

### How to extract from a SIF

All extracted files should be placed under `~/FEM-compilation/refs/container-20240327/`,
maintaining the SIF's internal directory structure. The files must be **pristine
(unpatched)** — stage 10 applies the SALOME 9.15 compatibility patches at build
time.

```bash
SIF="/path/to/salome_meca-lgpl-2024.1.0-1-20240327-scibian-11.sif"   # adjust path
REFS=~/FEM-compilation/refs/container-20240327
OMPI=opt/public/20240327/gcc-openblas-ompi

# Small reference files (headers, Makefile.inc, petscvariables, waftools)
unsquashfs -o 40960 -f -d /tmp/sif_ref "$SIF" \
  opt/codeaster/src/waftools \
  "$OMPI/metis-5.1.0/include/metis.h" \
  "$OMPI/parmetis-4.0.3_aster3/include/parmetis.h" \
  "$OMPI/scotch-7.0.4/share/Makefile.inc" \
  "$OMPI/mumps-5.6.2.2c/share/Makefile.inc" \
  "$OMPI/mumps-5.6.2.2c/include/mumps_int_def.h" \
  "$OMPI/medcoupling-V9_11_0/cmake_files/MEDCouplingConfig.cmake" \
  "$OMPI/petsc-v3.20.5/lib/petsc/conf/petscvariables" \
  "$OMPI/petsc-v3.20.5/lib/petsc/conf/reconfigure-arch-linux2-codeaster.py"
cp -a /tmp/sif_ref/opt "$REFS/"
# medcoupling.build.log location varies; copy manually if needed

# asrun (437 files, 4.8 MB) — required at build time by stage 10
unsquashfs -o 40960 -f -d /tmp/sif_asrun "$SIF" "$OMPI/asrun-2023.0.0"
cp -a /tmp/sif_asrun/$OMPI/asrun-2023.0.0 "$REFS/$OMPI/"

# AsterStudy module (1,632 files, 86 MB) — required at build time by stage 10
AS_SRC="opt/salome_meca/V2024.1.0_scibian_univ/modules/ASTERSTUDY_202410"
unsquashfs -o 40960 -f -d /tmp/sif_as "$SIF" \
  "${AS_SRC}/bin" "${AS_SRC}/lib" "${AS_SRC}/share"
mkdir -p "$REFS/$AS_SRC"
for d in bin lib share; do cp -a /tmp/sif_as/$AS_SRC/$d "$REFS/$AS_SRC/"; done
```

### Archiving for offline storage

Once extracted, archive the entire `refs/` tree as a single tarball for external
storage (total ~96 MB):

```bash
cd ~/FEM-compilation
tar -czf sif-artefacts-20240327.tar.gz refs/container-20240327/
ls -lh sif-artefacts-20240327.tar.gz
```

Restore on a new machine before running any build stage:
```bash
cd ~/FEM-compilation && tar -xzf sif-artefacts-20240327.tar.gz
```

---

## Directory layout

```
FEM-compilation/
├── build-plan.md           # authoritative guide (read first)
├── README.md               # this file
├── scripts/
│   ├── env.sh              # shared config + build helpers
│   ├── status.sh           # quick status overview
│   ├── stage0_*.sh … stage11_*.sh
│   └── fort.4 fort.8 fort.9 glob.1 vola.1   # code_aster catalo data
├── refs/
│   └── container-20240327/ # SIF reference files — NOT in repo (>25 MB); see §SIF artefacts
├── src/                    # downloaded source tarballs
├── build/                  # out-of-tree build trees
├── logs/                   # per-stage logs, FAIL digests, summaries
├── state/                  # checkpoint stamps (<stage>.done)
└── downloads/              # miscellaneous downloads
```

## Code aster log 

                       -- CODE_ASTER -- VERSION : DÉVELOPPEMENT (unstable) --                       
                               Version 17.3.2 modifiée le 10/07/2026                                
                                    révision n/a - branche 'n/a'                                    
                                   Copyright EDF R&D 1991 - 2026                                    
                                                                                                    
                              Exécution du : Fri Jul 10 12:51:52 2026                               
                                   Nom de la machine : host                                   
                                        Architecture : 64bit                                        
                                    Type de processeur : x86_64                                     
       Système d'exploitation : Linux-6.6.87.2-microsoft-standard-WSL2-x86_64-with-glibc2.43        
                                  Langue des messages : en (UTF-8)                                  
                                     Version de Python : 3.9.2                                      
                                     Version de NumPy : 1.19.5                                      
                                      Parallélisme MPI : actif                                      
                                   Rang du processeur courant : 0                                   
                               Nombre de processeurs MPI utilisés : 1                               
                                    Parallélisme OpenMP : actif                                     
                              Nombre de processus OpenMP utilisés : 1                               
                               Version de la librairie HDF5 : 1.10.9                                
                                Version de la librairie MED : 4.1.1                                 
                               Version de la librairie MFront : 4.2.0                               
                               Version de la librairie MUMPS : 5.6.2                                
                              Version de la librairie PETSc : 3.20.5p0                              
                               Version de la librairie SCOTCH : 7.0.4                               
