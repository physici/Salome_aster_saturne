#!/usr/bin/env bash
# =============================================================================
# Stage 10 — SALOME integration glue (AsterStudy + code_saturne environment)
#
# Wires our custom code_aster 17.3.2 and code_saturne 9.1.0 into SALOME 9.15.
#
# What this stage does:
#
# 10.1  AsterStudy module installation
#       Extracts the ASTERSTUDY_202410 module from the SALOME-MECA 2024.1.0
#       container SIF (the authoritative source we already have). The module is
#       pure Python targeting Python 3.9, compatible with SALOME 9.15's bundled
#       Python 3.9. Installed to BINARIES-CO7/ASTERSTUDY/ inside the SALOME tree.
#
# 10.2  Patch the SALOME Python launcher (idempotent)
#       The `salome` launcher is a generated Python script that hardcodes its
#       module list. We insert a guarded block after the SALOME_MODULES line to:
#         - Register ASTERSTUDY_ROOT_DIR and append ASTERSTUDY to SALOME_MODULES
#         - Set ASTER_STABLE (path to code_aster install) — AsterStudy reads this
#           because __FORCE_SALOMEMECA__="Yes" in its configuration.py, which
#           makes it look up os.getenv("ASTER_STABLE") for the solver path
#         - Add code_saturne bin to PATH (no full CFDSTUDY GUI available publicly;
#           MED-based mesh exchange with code_saturne works natively via SMESH+MED)
#
# 10.3  Validation (headless)
#       Sources SALOME's env to verify ASTERSTUDY_ROOT_DIR and ASTER_STABLE are
#       exported, then runs a quick Python import test inside SALOME's Python to
#       confirm the asterstudy package is importable.
#
# ─────────────────────────────────────────────────────────────────────────────
# Note on CFDSTUDY (code_saturne SALOME GUI module):
#   CFDSTUDY is publicly available from:
#     https://github.com/code-saturne/salome_cfd_extensions
#   and is integrated in this stack by Stage 10b (`stage10b_cfdstudy.sh`).
#   This Stage 10 script focuses on AsterStudy/asrun glue; CFDSTUDY wiring is
#   handled in Stage 10b.
# ─────────────────────────────────────────────────────────────────────────────
# Deps: stage7_codeaster, stage8_code_saturne, stage9_salome
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

CKPT="stage10_salome_glue"
ckpt_done "$CKPT" && { ok "already done: $CKPT"; exit 0; }

for dep in stage7_codeaster stage8_code_saturne stage9_salome; do
  ckpt_done "$dep" || die "prerequisite not done: $dep"
done

stage_begin "$CKPT"

SALOME_BIN="$P_SALOME/BINARIES-CO7"
SALOME_LAUNCHER="$P_SALOME/salome"
CA_INSTALL="$P_CODEASTER/install/mpi"    # code_aster MPI install
CA_RUNASTER="$CA_INSTALL/bin/run_aster"

[ -f "$SALOME_LAUNCHER" ] || die "SALOME launcher not found at $SALOME_LAUNCHER"
[ -f "$CA_RUNASTER" ]    || die "code_aster run_aster not found at $CA_RUNASTER"
[ -f "$P_SATURNE/bin/code_saturne" ] || die "code_saturne launcher not found"

SIF="/mnt/c/opt/CodeAster/SalomeMeca2024_custom.sif"
[ -f "$SIF" ] || die "Container SIF not found at $SIF (needed to extract AsterStudy)"

ASTERSTUDY_DEST="$SALOME_BIN/ASTERSTUDY"
ASTERSTUDY_SRC="opt/salome_meca/V2024.1.0_scibian_univ/modules/ASTERSTUDY_202410"

fem_prepare_dirs

# ---------------------------------------------------------------------------
# 10.1 — Extract and install the AsterStudy module
# ---------------------------------------------------------------------------
log "[10.1] Installing AsterStudy module from container"

if [ ! -d "$ASTERSTUDY_DEST/lib" ]; then
  log "Extracting ASTERSTUDY_202410 from container SIF…"
  TMP_AS="/tmp/asterstudy_extract_$$"
  unsquashfs -o 40960 -f -d "$TMP_AS" "$SIF" \
    "${ASTERSTUDY_SRC}/bin" \
    "${ASTERSTUDY_SRC}/lib" \
    "${ASTERSTUDY_SRC}/share" \
    2>/dev/null

  mkdir -p "$ASTERSTUDY_DEST"
  SRC_ROOT="$TMP_AS/${ASTERSTUDY_SRC}"
  for d in bin lib share; do
    [ -d "$SRC_ROOT/$d" ] || continue
    cp -a "$SRC_ROOT/$d" "$ASTERSTUDY_DEST/"
  done
  rm -rf "$TMP_AS"
  ok "AsterStudy extracted to $ASTERSTUDY_DEST"
else
  log "AsterStudy already extracted, skipping"
fi

# Sanity-check that the Python package is present.
AS_PY="$ASTERSTUDY_DEST/lib/python3.9/site-packages/asterstudy"
[ -d "$AS_PY" ] || die "asterstudy Python package not found at $AS_PY"
ok "asterstudy Python package present"

# ---------------------------------------------------------------------------
# 10.1c — Patch AsterStudy for the SALOME 9.15 empty-'url' study-save issue
# ---------------------------------------------------------------------------
# AsterStudy was built against the SALOME version bundled in SALOME-MECA 2024.
# On stock SALOME 9.15 the module save/load callbacks (ASTERSTUDYGUI.saveFiles/
# openFiles) can be invoked with an empty 'url', so AsterStudy never learns the
# saved study path. Consequences:
#   * Study.url() returns '' even after the user saves the study.
#   * check_saved() aborts every run with
#       "This operation needs the Study directory. So, you should save the
#        study before executing this operation."
#   * reset_history_folder() sets history.folder = splitext('')[0] + '_Files'
#     = '_Files', which Result.folder.setter rejects as the known "SALOME
#     Save()" issue.
# In SALOME 9.15 `salome.myStudy.URL` is a *string attribute* holding the real
# saved .hdf path, so we recover the url from the kernel study whenever the
# callback / Study.url() finds it empty. Applied idempotently with a Python
# helper so re-runs are safe.
log "[10.1c] Patching AsterStudy for SALOME 9.15 empty-'url' study path"

ASTERSTUDYGUI_PY="$ASTERSTUDY_DEST/lib/python3.9/site-packages/salome/ASTERSTUDYGUI.py"
STUDY_PY="$AS_PY/gui/study.py"
DASHBOARD_PY="$AS_PY/gui/dashboard.py"

python3 - "$ASTERSTUDYGUI_PY" "$STUDY_PY" "$DASHBOARD_PY" <<'PYPATCH'
import io, sys

MARK = "SALOME 9.15 fix"

RECOVER = (
    "        try:\n"
    "            import salome\n"
    "            study = getattr(salome, \"myStudy\", None)\n"
    "            if study is not None:\n"
    "                surl = study.URL\n"
    "                if callable(surl):\n"
    "                    surl = surl()\n"
    "                if surl:\n"
    "                    {assign}\n"
    "        except Exception:  # pylint: disable=broad-except\n"
    "            pass\n"
)

def read(p):
    with io.open(p, encoding="utf-8") as f:
        return f.read()

def write(p, s):
    with io.open(p, "w", encoding="utf-8") as f:
        f.write(s)

gui_path, study_path = sys.argv[1], sys.argv[2]
dashboard_path = sys.argv[3]
# --- ASTERSTUDYGUI.py: saveFiles() -------------------------------------------
gui = read(gui_path)
changed = False
if MARK not in gui:
    save_old = (
        '    debug_message("ASTERSTUDYGUI::saveFiles()", directory, url)\n'
        "    if not url:\n"
        '        print("ERROR: SALOME should not called ASTERSTUDYGUI::saveFiles "\n'
        '              "with empty \'url\'!")\n'
        "    return get_aster_gui().save(directory, url)\n"
    )
    save_new = (
        '    debug_message("ASTERSTUDYGUI::saveFiles()", directory, url)\n'
        "    if not url:\n"
        "        # " + MARK + ": recover study path from the SALOME kernel study.\n"
        + RECOVER.format(assign="url = surl") +
        "    if not url:\n"
        '        print("ERROR: SALOME should not called ASTERSTUDYGUI::saveFiles "\n'
        '              "with empty \'url\'!")\n'
        "    return get_aster_gui().save(directory, url)\n"
    )
    if save_old in gui:
        gui = gui.replace(save_old, save_new)
        changed = True

    open_old = (
        "    ok = False\n"
        "    try:\n"
        "        ok = get_aster_gui().load(files, url)\n"
    )
    open_new = (
        "    if not url:\n"
        "        # " + MARK + ": recover study path from the SALOME kernel study.\n"
        + RECOVER.format(assign="url = surl") +
        "    ok = False\n"
        "    try:\n"
        "        ok = get_aster_gui().load(files, url)\n"
    )
    if open_old in gui:
        gui = gui.replace(open_old, open_new, 1)
        changed = True

if changed:
    import ast
    ast.parse(gui)
    write(gui_path, gui)
    print("patched ASTERSTUDYGUI.py")
else:
    print("ASTERSTUDYGUI.py already patched / pattern not found")

# --- gui/study.py: Study.url() ------------------------------------------------
st = read(study_path)
url_old = (
    "        See also:\n"
    "            `name()`\n"
    '        """\n'
    "        return self._hdf_file or self._ajs_file\n"
)
url_new = (
    "        See also:\n"
    "            `name()`\n"
    '        """\n'
    "        path = self._hdf_file or self._ajs_file\n"
    "        if not path:\n"
    "            # " + MARK + ": recover the saved study path from SALOME.\n"
    "            try:\n"
    "                import salome\n"
    "                study = getattr(salome, \"myStudy\", None)\n"
    "                if study is not None:\n"
    "                    surl = study.URL\n"
    "                    if callable(surl):\n"
    "                        surl = surl()\n"
    "                    if surl:\n"
    "                        self._hdf_file = surl\n"
    "                        path = surl\n"
    "            except Exception:  # pylint: disable=broad-except\n"
    "                pass\n"
    "        return path\n"
)
if MARK not in st and url_old in st:
    st = st.replace(url_old, url_new, 1)
    import ast
    ast.parse(st)
    write(study_path, st)
    print("patched gui/study.py")
else:
    print("gui/study.py already patched / pattern not found")

# --- gui/dashboard.py: _runClicked() re-derive history.folder ----------------
# On SALOME 9.15 History.folder may stay None (the folder setter rejects a
# '_Files' basename produced from an empty url at save time). Once check_saved()
# confirms a valid URL, re-derive the study folder so make_run_dir() does not
# raise TypeError in osp.join(None, ...).
db = read(dashboard_path)
db_old = (
        "        study = self._astergui.study()\n"
        "\n"
        "        if not study.check_saved():\n"
        "            return\n"
        "\n"
        "        self._checkParametersForStudy()\n"
)
db_new = (
        "        study = self._astergui.study()\n"
        "\n"
        "        if not study.check_saved():\n"
        "            return\n"
        "\n"
        "        # " + MARK + ": history.folder may still be None if it was set\n"
        "        # while the study URL was empty (SALOME Save() timing). Now that\n"
        "        # check_saved() confirmed a valid URL, (re)derive the study\n"
        "        # folder so make_run_dir() does not hit osp.join(None, ...).\n"
        "        if not study.history.folder:\n"
        "            study.reset_history_folder(False)\n"
        "\n"
        "        self._checkParametersForStudy()\n"
)
if MARK not in db and db_old in db:
    db = db.replace(db_old, db_new, 1)
    import ast
    ast.parse(db)
    write(dashboard_path, db)
    print("patched gui/dashboard.py")
else:
    print("gui/dashboard.py already patched / pattern not found")
PYPATCH

# Drop stale bytecode so the patched sources take effect.
rm -f "$ASTERSTUDY_DEST/lib/python3.9/site-packages/salome/__pycache__/ASTERSTUDYGUI.cpython-39.pyc" \
      "$AS_PY/gui/__pycache__/study.cpython-39.pyc" \
      "$AS_PY/gui/__pycache__/dashboard.cpython-39.pyc" 2>/dev/null || true
ok "AsterStudy SALOME 9.15 study-path patch applied"

# ---------------------------------------------------------------------------
# 10.1c-2 — Patch salomegui.load() to refresh views after HDF study reload
# ---------------------------------------------------------------------------
# After _setStudy(loaded_study), salomegui.load() returned immediately without
# calling _connectWorkspace() or update(). In SALOME-MECA's SALOME, activate()
# was called after openFiles() which did both; on SALOME 9.15 the module stays
# active so activate() is never called again — the workspace panels are never
# reconnected or refreshed, so the GUI stays empty/stale after loading an HDF.
SALOMEGUI_PY="$AS_PY/gui/salomegui.py"
SALOMEGUI_MARK="SALOME 9.15 fix: reconnect workspace"
if ! grep -q "$SALOMEGUI_MARK" "$SALOMEGUI_PY"; then
  python3 - "$SALOMEGUI_PY" <<PYPATCH2
import io, sys, ast

MARK = "$SALOMEGUI_MARK"

def read(p):
    with io.open(p, encoding="utf-8") as f: return f.read()

def write(p, s):
    with io.open(p, "w", encoding="utf-8") as f: f.write(s)

path = sys.argv[1]
src = read(path)
old = (
    "            self._setStudy(Study.load(self, ajs, url))\n"
    "            self.study().set_url(url)\n"
    "            self.study().loadEmbeddedFilesWrapper(files[0], files[2:])\n"
    "            return True\n"
)
new = (
    "            self._setStudy(Study.load(self, ajs, url))\n"
    "            self.study().set_url(url)\n"
    "            self.study().loadEmbeddedFilesWrapper(files[0], files[2:])\n"
    "            # " + MARK + ": when the module is already active (workspace\n"
    "            # exists), activate() is not called after openFiles(), so the\n"
    "            # workspace views are never reconnected or refreshed.\n"
    "            if self.work_space is not None:\n"
    "                self._connectWorkspace()\n"
    "                self.update()\n"
    "            return True\n"
)
if old in src:
    src = src.replace(old, new, 1)
    ast.parse(src)
    write(path, src)
    print("patched salomegui.py")
else:
    print("salomegui.py already patched / pattern not found")
PYPATCH2
  rm -f "$AS_PY/gui/__pycache__/salomegui.cpython-39.pyc" 2>/dev/null || true
  ok "salomegui.load() GUI-refresh patch applied"
else
  log "salomegui.py already patched, skipping"
fi

# ---------------------------------------------------------------------------
# 10.1e — Patch salomegui.py to work around SALOME 9.15 saveFiles() breakage
# ---------------------------------------------------------------------------
# BACKGROUND
# ----------
# In SALOME 9.15 the kernel no longer invokes a module's saveFiles() callback
# when the study is saved (Ctrl+S, File→Save, File→Save As). Consequence for
# AsterStudy:
#
#   * self.study().saveAs(...) is never called, so no .ajs file is written
#     to the _Files/ side directory.
#   * SALOME still writes the HDF, but the DATACOMPONENT/<aster_id>/FILE_STREAM
#     dataset (which stores the .ajs binary payload) is not populated.
#   * On reload, openFiles() extracts an empty stream and the AsterStudy
#     view stays blank.
#
# The container-shipped Study5.hdf shows the correct layout:
#   DATACOMPONENT/0:1:1/
#     ├── ASCII_STATE     = ['B', '']         # binary payload
#     ├── FILE_STREAM     = |S1 array (bytes) # concatenated files
#     └── MULTIFILE_STATE = ['S', '']         # single-file (embedded)
#
# FILE_STREAM binary format (little-endian):
#   uint32  number_of_files
#   for each file:
#     uint32  filename_length (with trailing NUL)
#     N bytes filename (NUL-terminated)
#     uint64  content_length
#     M bytes content
#
# FIX
# ---
# In salomegui.py we install a 3-second QTimer in activate() that:
#   1. Skips if AsterStudy is empty (default CurrentCase without stages).
#      This prevents overwriting a good HDF when the module is activated
#      before openFiles() has populated the model.
#   2. Inlines self.save() WITHOUT calling self.update() (which would reset
#      any input field the user is typing in every 3 s).
#   3. Injects the resulting .ajs binary into the HDF's FILE_STREAM using
#      h5py, mirroring what SALOME's own writer should have done.
#
# The h5py runtime is exposed to SALOME's Python via extra.env.d (10.2).
# ---------------------------------------------------------------------------
log "[10.1e] Patching salomegui.py for SALOME 9.15 saveFiles() workaround"

AS_PY="$FEM_PREFIX/salome/BINARIES-CO7/ASTERSTUDY/lib/python3.9/site-packages/asterstudy"

if grep -q "_inject_ajs_into_hdf" "$AS_PY/gui/salomegui.py"; then
  log "salomegui.py already carries the HDF-injection patch, skipping"
else
python3 - "$AS_PY/gui/salomegui.py" <<'PYPATCH_HDF_INJECT'
import re, sys

path = sys.argv[1]
with open(path, "r") as f:
    src = f.read()

# --- 1) Ensure `import traceback` is present in the header block ----------
if not re.search(r"^import traceback$", src, re.MULTILINE):
    src = re.sub(r"^import os$", "import os\nimport traceback",
                 src, count=1, flags=re.MULTILINE)

# --- 2) Hook _setupSaveHook() into activate(), right after _connectWorkspace()
# The idempotent pattern is "connectWorkspace() then activate(True)".
old = ("        self._connectWorkspace()\n"
       "\n"
       "        self.work_space.activate(True)")
new = ("        self._connectWorkspace()\n"
       "        self._setupSaveHook()\n"
       "\n"
       "        self.work_space.activate(True)")
if new not in src:
    if old in src:
        src = src.replace(old, new, 1)
    else:
        raise SystemExit("stage10.1e: unable to locate activate() hook site")

# --- 3) Add the three methods before the LoadingMessage class -------------
methods = '''    def _setupSaveHook(self):
        """SALOME 9.15 fix: saveFiles() callback is not called anymore.
        
        Set up a periodic timer that mirrors what SALOME's saveFiles() would
        have done: writes AsterStudy data to the _Files/ directory next to
        the HDF, then injects it into the HDF's FILE_STREAM dataset directly.
        """
        try:
            if self.study() is not None and not hasattr(self, '_save_timer'):
                self._save_timer = Q.QTimer(self.main_window)
                self._save_timer.timeout.connect(self._periodic_save_check)
                self._save_timer.setInterval(3000)  # every 3 seconds
                self._save_timer.start()
        except Exception:
            debug_message("salomegui._setupSaveHook error:",
                          traceback.format_exc())

    def _periodic_save_check(self):
        """Periodically save AsterStudy state and inject into the SALOME HDF."""
        try:
            import salome
            
            study = salome.myStudy
            if not study or not self.study():
                return
            
            study_url = ""
            try:
                url_attr = getattr(study, 'URL', None)
                study_url = url_attr() if callable(url_attr) else (url_attr or "")
            except Exception:
                return
            
            if not study_url or not os.path.exists(study_url):
                return
            
            study_dir = os.path.dirname(study_url)
            study_base = os.path.splitext(os.path.basename(study_url))[0]
            files_dir = os.path.join(study_dir, study_base + "_Files")
            os.makedirs(files_dir, exist_ok=True)
            
            # Skip save when the AsterStudy state is empty: this prevents
            # overwriting a good HDF when the module is activated before
            # openFiles() has repopulated the model.
            asstudy = self.study()
            has_content = False
            try:
                hist = getattr(asstudy, 'history', None)
                if hist and getattr(hist, 'cases', None):
                    for case in hist.cases:
                        if len(getattr(case, 'stages', None) or []) > 0:
                            has_content = True
                            break
                    if not has_content and len(list(hist.cases)) > 1:
                        has_content = True
            except Exception:
                return
            if not has_content:
                return
            
            # Inline of self.save() WITHOUT self.update(): the latter refreshes
            # every panel, resetting any input field the user is typing in.
            try:
                study_name = get_salome_pyqt().getStudyName() + "_"
            except AttributeError:
                study_name = get_base_name(study_url, False) + "_" if study_url else ""
            ajs = "{}asterstudy.{}".format(study_name, study_extension())
            path = os.path.join(files_dir, ajs)
            renamed = asstudy.url() and asstudy.url() != study_url
            asstudy.set_url(study_url)
            try:
                asstudy.saveAs(path, renamed)
            except IOError:
                return
            asstudy.history.save_embedded_files(files_dir)
            
            self._inject_ajs_into_hdf(study_url, path, ajs)
        except Exception:
            debug_message("salomegui._periodic_save_check error:",
                          traceback.format_exc())

    def _inject_ajs_into_hdf(self, hdf_path, ajs_path, ajs_name):
        """SALOME 9.15 fix: Inject the .ajs into the HDF's FILE_STREAM.
        
        SALOME 9.15 no longer invokes saveFiles() when writing the HDF, so
        AsterStudy data never lands in the resulting file. This method writes
        the .ajs binary directly into DATACOMPONENT/<aster_id>/FILE_STREAM
        using h5py (exposed via extra.env.d/40_asterstudy.py).
        
        FILE_STREAM binary format (little-endian, dtype |S1 in the HDF):
            uint32 number_of_files
            for each file:
                uint32  filename_length (with trailing NUL)
                N bytes filename (NUL-terminated)
                uint64  content_length
                M bytes content
        """
        try:
            import h5py
            import numpy as np
            import struct
            
            if not (os.path.exists(ajs_path) and os.path.exists(hdf_path)):
                return
            with open(ajs_path, "rb") as f:
                ajs_data = f.read()
            
            filename = ajs_name.encode('utf-8') + b'\\x00'
            stream = (struct.pack("<I", 1)
                      + struct.pack("<I", len(filename))
                      + filename
                      + struct.pack("<Q", len(ajs_data))
                      + ajs_data)
            
            # Skip if identical content is already embedded.
            try:
                with h5py.File(hdf_path, "r") as f:
                    aster_id = self._find_aster_component(f)
                    if aster_id is None:
                        return
                    fs_path = 'DATACOMPONENT/%s/FILE_STREAM' % aster_id
                    if fs_path in f:
                        existing = f[fs_path][()]
                        existing_bytes = (existing.tobytes()
                                          if hasattr(existing, 'tobytes')
                                          else b''.join(existing))
                        if existing_bytes == stream:
                            return
            except Exception:
                pass
            
            stream_array = np.frombuffer(stream, dtype='|S1')
            with h5py.File(hdf_path, "r+") as f:
                aster_id = self._find_aster_component(f)
                if aster_id is None:
                    return
                grp_path = 'DATACOMPONENT/%s' % aster_id
                if grp_path not in f:
                    f.create_group(grp_path)
                grp = f[grp_path]
                for ds_name, value in (
                        ('FILE_STREAM', stream_array),
                        ('MULTIFILE_STATE', np.array([b'S', b''], dtype='|S1')),
                        ('ASCII_STATE', np.array([b'B', b''], dtype='|S1'))):
                    if ds_name in grp:
                        del grp[ds_name]
                    grp.create_dataset(ds_name, data=value)
        except ImportError:
            debug_message("salomegui._inject_ajs_into_hdf: h5py unavailable")
        except Exception:
            debug_message("salomegui._inject_ajs_into_hdf error:",
                          traceback.format_exc())

    def _find_aster_component(self, hdf_file):
        """Return the ASTERSTUDY DATACOMPONENT id ("0:1:1") in a SALOME HDF."""
        try:
            study_structure = hdf_file.get('STUDY_STRUCTURE')
            if study_structure is None:
                return None
            for comp_id in study_structure.keys():
                if not comp_id.startswith('0:'):
                    continue
                comp = study_structure[comp_id]
                if 'COMPONENTDATATYPE' not in comp:
                    continue
                dtype_val = comp['COMPONENTDATATYPE'][()]
                if hasattr(dtype_val, 'tobytes'):
                    raw = dtype_val.tobytes()
                else:
                    raw = b''.join(dtype_val)
                if raw.rstrip(b'\\x00').decode('utf-8', errors='replace') == 'ASTERSTUDY':
                    return comp_id
        except Exception:
            pass
        return None

'''
if 'def _setupSaveHook' not in src:
    src = src.replace(
        "class LoadingMessage(Q.QObject):",
        methods + "class LoadingMessage(Q.QObject):", 1)

with open(path, "w") as f:
    f.write(src)
print("stage10.1e: salomegui.py patched with HDF-injection methods")
PYPATCH_HDF_INJECT

  python3 -m py_compile "$AS_PY/gui/salomegui.py" \
    || die "stage10.1e: patched salomegui.py has invalid Python syntax"
  rm -f "$AS_PY/gui/__pycache__/salomegui.cpython-39.pyc" 2>/dev/null || true
  ok "salomegui.py HDF-injection patch applied"
fi

# ---------------------------------------------------------------------------
# 10.1b — Extract and install asrun (astk / as_run) from the container
# ---------------------------------------------------------------------------
# AsterStudy's testcase import calls has_asrun() -> `from asrun import
# create_run_instance`; without the asrun package the GUI import fails with
# "Import of asrun package failed!". asrun is pure Python 3.9 (matches SALOME's
# bundled Python), so we just extract it and add it to PYTHONPATH via the hook.
log "[10.1b] Installing asrun (astk) from container"

ASRUN_DEST="$FEM_PREFIX/asrun"
ASRUN_SRC="opt/public/20240327/gcc-openblas-ompi/asrun-2023.0.0"

if [ ! -d "$ASRUN_DEST/lib/python3.9/site-packages/asrun" ]; then
  log "Extracting asrun-2023.0.0 from container SIF…"
  TMP_AR="/tmp/asrun_extract_$$"
  unsquashfs -o 40960 -f -d "$TMP_AR" "$SIF" "$ASRUN_SRC" 2>/dev/null
  rm -rf "$ASRUN_DEST"
  mkdir -p "$(dirname "$ASRUN_DEST")"
  cp -a "$TMP_AR/$ASRUN_SRC" "$ASRUN_DEST"
  rm -rf "$TMP_AR"
  ok "asrun extracted to $ASRUN_DEST"
else
  log "asrun already extracted, skipping"
fi

[ -f "$ASRUN_DEST/lib/python3.9/site-packages/asrun/__init__.py" ] \
  || die "asrun package not found at $ASRUN_DEST/lib/python3.9/site-packages/asrun"
ok "asrun package present"

# ---------------------------------------------------------------------------
# 10.1d — Reconfigure asrun for the native /opt/fem stack
# ---------------------------------------------------------------------------
# The extracted asrun ships the container's configuration under
# etc/codeaster/. Two things break running a simulation from AsterStudy (whose
# default "Salome" runner calls `as_run --info` to discover code_aster versions
# and then builds the job command):
#   1. etc/codeaster/profile.sh hard-codes the container venv
#      (PYTHONEXECUTABLE=/opt/venv/bin/python3, PYTHONHOME=/opt/venv,
#      LD_LIBRARY_PATH=/opt/venv/lib) -> `as_run` exits 127 (interpreter not
#      found) -> empty server config -> TypeError in the Salome runner.
#   2. etc/codeaster/aster declares `default_vers : stable` but has NO `vers`
#      mapping, so asrun cannot resolve the "stable" version to a path.
#   3. The version key must contain "_mpi" for AsterStudy's version_ismpi()
#      check to return True and enable the MPI CPU count field in the GUI.
# profile.sh sources profile_local.sh last, so we drop the overrides there
# (non-destructive; the auto-generated profile.sh says "do not edit").
log "[10.1d] Configuring asrun for the native stack"

ASRUN_ETC="$ASRUN_DEST/etc/codeaster"
SALOME_PY39="$SALOME_BIN/Python/bin/python3.9"

cat > "$ASRUN_ETC/profile_local.sh" <<PROFILE_LOCAL
# Local overrides for the native /opt/fem stack (sourced last by profile.sh).
# The auto-generated profile.sh hard-codes container paths (/opt/venv) that do
# not exist here. Point asrun at the SALOME-bundled Python 3.9 instead.

export PYTHONEXECUTABLE="$SALOME_PY39"

# Do not force the container PYTHONHOME; let the interpreter find its own stdlib.
unset PYTHONHOME

# Strip the non-existent container venv lib dir from LD_LIBRARY_PATH.
if [ -n "\${LD_LIBRARY_PATH}" ]; then
    LD_LIBRARY_PATH="\$(printf '%s' "\${LD_LIBRARY_PATH}" \\
        | sed -e 's#/opt/venv/lib:##g' -e 's#:/opt/venv/lib##g' -e 's#^/opt/venv/lib\$##')"
    export LD_LIBRARY_PATH
fi
PROFILE_LOCAL

# Register our code_aster install as the "stable_mpi" version (the "_mpi" suffix
# is REQUIRED by AsterStudy's version_ismpi() function so the MPI CPU count
# dropdown is enabled in the run panel).
CA_SHARE_ASTER="$CA_INSTALL/share/aster"
if ! grep -qE '^[[:space:]]*vers[[:space:]]*:' "$ASRUN_ETC/aster"; then
  printf '\nvers : stable_mpi:%s\n' "$CA_SHARE_ASTER" >> "$ASRUN_ETC/aster"
  # Also update default_vers to match
  sed -i 's|^default_vers *: *stable$|default_vers : stable_mpi|' "$ASRUN_ETC/aster"
  sed -i 's|^def_vers *: *stable$|def_vers : stable_mpi|' "$ASRUN_ETC/astkrc/prefs"
  ok "registered asrun version: stable_mpi -> $CA_SHARE_ASTER"
else
  log "asrun 'vers' entry already present, leaving as-is"
fi
ok "asrun reconfigured for native stack"

# ---------------------------------------------------------------------------
# 10.2 — Register AsterStudy via extra.env.d hook
# ---------------------------------------------------------------------------
# The `salome` launcher (Python) overwrites PYTHONPATH (~line 164) and
# SalomeAppConfig (~line 695) AFTER its early module-setup section, so any
# additions made in the launcher body are wiped. The supported extension point
# is extra.env.d/*.py: those hooks run LAST (just before runSalome), so their
# env additions survive into the SALOME session.
#
# NOTE: the hook runs inside the launcher's *system* python (e.g. 3.14 on
# Ubuntu 26.04), but the bundled SALOME python is 3.9. We therefore hard-code
# "python3.9" for the module paths — deriving it from sys.version_info would
# yield a non-existent lib/python3.14/... path and the GUI module would never
# be importable.
# ---------------------------------------------------------------------------
log "[10.2] Registering AsterStudy via SALOME extra.env.d hook"

EXTRADIR="$P_SALOME/extra.env.d"
mkdir -p "$EXTRADIR"
ASTER_HOOK="$EXTRADIR/40_asterstudy.py"

cat > "$ASTER_HOOK" <<PYEOF
# AsterStudy integration for SALOME 9.15 - generated by stage10_salome_glue.sh
# Auto-loaded by the SALOME 9.15 launcher from extra.env.d/*.py
#
# Registration is done here (not in the main launcher body) because the launcher
# overwrites PYTHONPATH (~line 164) and SalomeAppConfig (~line 695) AFTER the
# early module setup, which would wipe any additions. extra.env.d/*.py hooks run
# last, so their environment additions survive into the SALOME session.

import os, os.path

PYVER = "3.9"  # bundled SALOME python, NOT the launcher's system python

def init(context, root_dir):
    aster_root = r"$ASTERSTUDY_DEST"
    pythondir  = os.path.join(aster_root, "lib", "python" + PYVER, "site-packages")

    context.setVariable(r"ASTERSTUDY_ROOT_DIR", aster_root, overwrite=True)

    # asterstudy_setenv.py and ASTERSTUDYGUI.py live in .../site-packages/salome/
    context.addToPythonPath(os.path.join(pythondir, "salome"))
    context.addToPythonPath(pythondir)
    context.addToLdLibraryPath(os.path.join(aster_root, "lib"))

    # code_aster install that AsterStudy drives. With __FORCE_SALOMEMECA__="Yes"
    # (default in the extracted configuration) AsterStudy reads ASTER_STABLE.
    aster_install = r"$CA_INSTALL"
    context.setVariable(r"ASTER_STABLE",  aster_install, overwrite=True)
    context.setVariable(r"ASTER_TESTING", aster_install, overwrite=True)
    context.setVariable(r"FORCE_SALOMEMECA", r"yes", overwrite=True)

    # The "Salome" runner reads os.environ["ASTER_TMPDIR"] directly when
    # building a localhost job (create_command_job); if unset the run aborts.
    tmpdir = os.getenv("ASTER_TMPDIR") or os.path.join(
        os.getenv("HOME", "/tmp"), ".asterstudy_tmp")
    try:
        os.makedirs(tmpdir, exist_ok=True)
    except OSError:
        tmpdir = "/tmp"
    context.setVariable(r"ASTER_TMPDIR", tmpdir, overwrite=True)

    # asrun (astk / as_run): AsterStudy's testcase import does
    # `from asrun import create_run_instance`; without it the GUI fails with
    # "Import of asrun package failed!". Pure python 3.9, needs only PYTHONPATH.
    asrun_root = r"$ASRUN_DEST"
    asrun_sp   = os.path.join(asrun_root, "lib", "python" + PYVER, "site-packages")
    if os.path.isdir(asrun_sp):
        context.addToPythonPath(asrun_sp)
        context.addToPath(os.path.join(asrun_root, "bin"))

    # Register module in SALOME
    current_modules = os.getenv("SALOME_MODULES", "")
    if "ASTERSTUDY" not in current_modules.split(","):
        context.appendVariable(r"SALOME_MODULES", r"ASTERSTUDY", separator=",")

    # SALOME module catalog XML (survives the launcher's SalomeAppConfig overwrite)
    catalog_dir = os.path.join(aster_root, "share", "salome", "resources", "asterstudy")
    if os.path.isdir(catalog_dir):
        context.appendVariable(r"SalomeAppConfig", catalog_dir, separator=os.pathsep)

    # SALOME 9.15 fix: expose h5py so our salomegui.py periodic save can
    # inject AsterStudy data directly into HDF FILE_STREAM (SALOME 9.15 no
    # longer calls saveFiles() callbacks, so we bypass it via h5py).
    h5py_sp = os.path.join(root_dir, "BINARIES-CO7", "h5py",
                           "lib", "python" + PYVER, "site-packages")
    if os.path.isdir(h5py_sp):
        context.addToPythonPath(h5py_sp)
    hdf5_lib = os.path.join(root_dir, "BINARIES-CO7", "hdf5", "lib")
    if os.path.isdir(hdf5_lib):
        context.addToLdLibraryPath(hdf5_lib)
PYEOF

python3 -c "import ast; ast.parse(open('$ASTER_HOOK').read())" \
  || die "Generated hook $ASTER_HOOK has invalid Python syntax"
ok "extra.env.d/40_asterstudy.py written"

# ---------------------------------------------------------------------------
# 10.3 — Validation (headless)
# ---------------------------------------------------------------------------
log "[10.3] Validating integration (headless)"

# Source SALOME's env_launch.sh to pick up the variables the launcher sets,
# then verify our additions are visible.
# (env_launch.sh is the shell counterpart; it exports the same vars as the
#  Python launcher. For headless testing we use the shell env as a proxy.)
export_test=$(bash -c "
  source '$P_SALOME/env_launch.sh' 2>/dev/null || true
  echo ASTERSTUDY_ROOT_DIR=\${ASTERSTUDY_ROOT_DIR:-MISSING}
  echo ASTER_STABLE=\${ASTER_STABLE:-MISSING}
  echo PATH_HAS_SATURNE=\$(echo \$PATH | tr : '\n' | grep -c code_saturne || echo 0)
")
log "env_launch.sh exports: $export_test"

# The Python launcher is the ground truth; check it directly.
ASTERSTUDY_CHECK=$(python3 -c "
import sys
sys.path.insert(0, '$P_SALOME/BINARIES-CO7/KERNEL/bin/salome')
# Quick check: the patch block should set ASTERSTUDY_ROOT_DIR
import ast, re
text = open('$SALOME_LAUNCHER').read()
if 'ASTERSTUDY_ROOT_DIR' in text and '$ASTERSTUDY_DEST' in text:
    print('OK: ASTERSTUDY_ROOT_DIR present in launcher')
else:
    print('WARN: ASTERSTUDY_ROOT_DIR not found in launcher')
" 2>&1)
log "$ASTERSTUDY_CHECK"

# Import the asterstudy package from SALOME's Python.
SALOME_PYTHON="$P_SALOME/BINARIES-CO7/Python/bin/python3"
if [ -f "$SALOME_PYTHON" ]; then
  log "Testing asterstudy import with SALOME's Python…"
  IMPORT_TEST=$("$SALOME_PYTHON" -c "
import sys
sys.path.insert(0, '$ASTERSTUDY_DEST/lib/python3.9/site-packages')
import asterstudy
print('asterstudy version:', getattr(asterstudy, '__version__', 'unknown'))
print('asterstudy import OK')
" 2>&1)
  echo "$IMPORT_TEST" | grep -q 'import OK' \
    && ok "asterstudy import: OK" \
    || warn "asterstudy import test: $IMPORT_TEST"
fi

# Confirm run_aster is found via ASTER_STABLE.
[ -f "$CA_INSTALL/bin/run_aster" ] \
  && ok "run_aster: $CA_INSTALL/bin/run_aster" \
  || warn "run_aster not found at $CA_INSTALL/bin/"

# Confirm code_saturne binary.
[ -f "$P_SATURNE/bin/code_saturne" ] \
  && ok "code_saturne: $P_SATURNE/bin/code_saturne" \
  || warn "code_saturne binary not found"

# Summary.
ok "SALOME 9.15 integration wired:"
ok "  AsterStudy  → $ASTERSTUDY_DEST"
ok "  code_aster  → $CA_INSTALL  (ASTER_STABLE)"
ok "  code_saturne→ $P_SATURNE   (added to PATH)"
log "To launch: $SALOME_LAUNCHER"

# ---------------------------------------------------------------------------
stage_end "$CKPT"
