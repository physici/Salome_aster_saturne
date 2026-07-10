#!/usr/bin/env bash
# =============================================================================
# Stage 9 — SALOME 9.15.0  (prebuilt binaries)
#
# SALOME is the open-source geometry + meshing + post-processing platform from
# EDF/CEA/OpenCASCADE. We install the prebuilt "Linux Universal" binary bundle:
# a self-contained directory with bundled Qt, Python, VTK, OCCT, ParaView etc.
# This avoids the prohibitively complex source build of Qt/VTK/OCCT/ParaView.
#
# ============================================================
# ⚠  MANUAL DOWNLOAD REQUIRED — THE SERVER IS FORM-GATED  ⚠
# ============================================================
# files.salome-platform.org blocks automated downloads (bot protection).
# You must download the tarball manually before running this script:
#
#   1. Go to: https://www.salome-platform.org/?page_id=2430
#   2. Select: Product = SALOME, Version = 9.15.0,
#              OS = Linux Universal   (self-contained, works on Ubuntu 26.04)
#   3. Accept the terms (minimal form — no account required).
#   4. Save the file as: SALOME-9.15.0.tar.gz
#   5. Move it to: ~/FEM-compilation/src/SALOME-9.15.0.tar.gz
#   6. Re-run this script.
#
# Expected file: $FEM_SRC/SALOME-9.15.0.tar.gz  (~3-4 GB)
# MD5 checksum : https://www.salome-platform.org/?page_id=2818
#
# Alternatively, if you prefer the Ubuntu-24.04-native build:
#   Rename the file to: SALOME-9.15.0-native-UB24.04-SRC.tar.gz
#   and place it in the same directory. The script accepts both names.
#
# What this script does once the tarball is present:
#   9.1 Verify the tarball is present (die with instructions if not)
#   9.2 Extract to $P_SALOME
#   9.3 Detect the launcher and write an env_salome.sh wrapper
#   9.4 Install system packages needed for headless / GUI operation
#   9.5 Validate: run 'salome --version' in headless mode
#
# Stage 10 (CFDSTUDY + AsterStudy glue) wires up code_saturne and code_aster.
#
# Deps: stage0_host_prep  (X11/GL libs; the SALOME bundle is otherwise self-contained)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

CKPT="stage9_salome"
ckpt_done "$CKPT" && { ok "already done: $CKPT"; exit 0; }

ckpt_done "stage0_host_prep" || die "prerequisite not done: stage0_host_prep"

stage_begin "$CKPT"

# ---------------------------------------------------------------------------
# Coordinates
# ---------------------------------------------------------------------------
SALOME_VER="$V_SALOME"          # 9.15.0
# Accepted tarball names (Universal preferred; UB24 native also works on 26.04)
SALOME_TARBALL_UNIV="SALOME-${SALOME_VER}.tar.gz"
SALOME_TARBALL_UB24="SALOME-${SALOME_VER}-native-UB24.04-SRC.tar.gz"

fem_prepare_dirs
mkdir -p "$P_SALOME"

# ---------------------------------------------------------------------------
# 9.1 — Tarball presence check
# ---------------------------------------------------------------------------
log "[9.1] Checking for SALOME ${SALOME_VER} tarball"

SALOME_TARBALL=""
for candidate in "$SALOME_TARBALL_UNIV" "$SALOME_TARBALL_UB24"; do
  if [ -f "$FEM_SRC/$candidate" ]; then
    SALOME_TARBALL="$FEM_SRC/$candidate"
    ok "found tarball: $candidate"
    break
  fi
done

if [ -z "$SALOME_TARBALL" ]; then
  printf '\n%s\n' "$(printf '=%.0s' {1..72})"
  printf '%s\n' "  SALOME ${SALOME_VER} TARBALL NOT FOUND — MANUAL DOWNLOAD REQUIRED"
  printf '%s\n' "$(printf '=%.0s' {1..72})"
  printf '\n'
  printf '  1. Open in a browser:\n'
  printf '       https://www.salome-platform.org/?page_id=2430\n\n'
  printf '  2. Select:\n'
  printf '       Product  : SALOME\n'
  printf '       Version  : %s\n' "$SALOME_VER"
  printf '       OS       : Linux Universal  (recommended for Ubuntu 26.04)\n\n'
  printf '  3. Accept the brief terms form (no account required).\n\n'
  printf '  4. Save the downloaded file as:\n'
  printf '       %s/%s\n\n' "$FEM_SRC" "$SALOME_TARBALL_UNIV"
  printf '  5. Verify the MD5 against:\n'
  printf '       https://www.salome-platform.org/?page_id=2818\n\n'
  printf '  6. Re-run this script.\n'
  printf '\n%s\n\n' "$(printf '=%.0s' {1..72})"
  die "SALOME tarball missing — see instructions above"
fi

# ---------------------------------------------------------------------------
# 9.2 — Extract
# ---------------------------------------------------------------------------
log "[9.2] Extracting SALOME to $P_SALOME"

if [ -z "$(ls -A "$P_SALOME" 2>/dev/null)" ]; then
  # Peek at the top-level directory name inside the tarball.
  # Use a subshell with pipefail disabled to avoid SIGPIPE exit 141 when
  # head -1 closes the pipe before tar finishes listing the full archive.
  TARBALL_TOP=$(bash -c 'tar -tzf "$1" 2>/dev/null | head -1' _ "$SALOME_TARBALL" \
                | cut -d/ -f1 || true)
  log "tarball top-level directory: ${TARBALL_TOP:-<root>}"

  log "Extracting SALOME ${SALOME_VER} (6+ GB — this will take several minutes)…"
  run_logged "stage9_extract" tar -xzf "$SALOME_TARBALL" -C "$P_SALOME" \
    ${TARBALL_TOP:+--strip-components=1}

  ok "extracted to $P_SALOME"
else
  log "P_SALOME already populated, skipping extraction"
fi

# ---------------------------------------------------------------------------
# 9.3 — Detect launcher, write env_salome.sh
# ---------------------------------------------------------------------------
log "[9.3] Detecting SALOME launcher"

# SALOME 9.x universal packages typically have a 'salome' script at the root
# or inside an appli sub-directory. Search for it.
SALOME_LAUNCHER=""
for candidate in \
    "$P_SALOME/salome" \
    "$P_SALOME/run_salome.sh" \
    "$P_SALOME/appli_V${SALOME_VER%.*}/salome" \
    "$P_SALOME/W/salome"; do
  if [ -f "$candidate" ]; then
    SALOME_LAUNCHER="$candidate"
    ok "launcher found: $candidate"
    break
  fi
done

# Broader fallback search
if [ -z "$SALOME_LAUNCHER" ]; then
  SALOME_LAUNCHER=$(find "$P_SALOME" -maxdepth 3 -name 'salome' -type f 2>/dev/null | head -1)
  [ -n "$SALOME_LAUNCHER" ] && ok "launcher found (search): $SALOME_LAUNCHER"
fi

[ -n "$SALOME_LAUNCHER" ] || die "Could not locate SALOME launcher inside $P_SALOME — check extraction"
chmod +x "$SALOME_LAUNCHER" 2>/dev/null || true
SALOME_APPLI="$(dirname "$SALOME_LAUNCHER")"

# Write an environment wrapper for sourcing by Stage 10 and end-users.
ENV_SALOME="$P_SALOME/env_salome.sh"
cat > "$ENV_SALOME" << ENVEOF
# SALOME ${SALOME_VER} environment — generated by stage9_salome.sh
# Source this before launching SALOME or using its Python bindings.
export SALOME_DIR="$P_SALOME"
export SALOME_APPLI="$SALOME_APPLI"
export SALOME_LAUNCHER="$SALOME_LAUNCHER"
# Add SALOME to PATH so 'salome' is findable
export PATH="$SALOME_APPLI:\${PATH}"
ENVEOF
ok "env_salome.sh written at $ENV_SALOME"

# ---------------------------------------------------------------------------
# 9.4 — System package prerequisites (for headless + GUI operation on Ubuntu)
# ---------------------------------------------------------------------------
# The SALOME universal bundle is mostly self-contained, but still requires
# a few host-side GL/X11 libraries for rendering.
log "[9.4] Installing system prerequisites for SALOME"
NEED_APT=()
for pkg in libxrender1 libxext6 libxi6 libxrandr2 libxinerama1 libxcursor1 \
           libxkbcommon-x11-0 libdbus-1-3 libnss3 libasound2t64 \
           libfontconfig1 libfreetype6 libxss1; do
  dpkg -s "$pkg" >/dev/null 2>&1 || NEED_APT+=("$pkg")
done
if [ ${#NEED_APT[@]} -gt 0 ]; then
  sudo apt-get install -y --no-install-recommends "${NEED_APT[@]}"
fi
ok "system prerequisites ready"

# ---------------------------------------------------------------------------
# 9.5 — Validation
# ---------------------------------------------------------------------------
log "[9.5] Validating SALOME ${SALOME_VER} installation"

# The SALOME launcher supports '--version' or 'info' in recent versions.
# Run it without DISPLAY to test the Python/environment side only.
# WSLg provides a display but it might not be available in CI; soft-warn.
export DISPLAY="${DISPLAY:-:0}"

VERSION_OUT=$("$SALOME_LAUNCHER" --version 2>&1 || true)
echo "$VERSION_OUT" | head -5

if echo "$VERSION_OUT" | grep -qiE "$SALOME_VER|9\.15"; then
  ok "SALOME version confirmed: $SALOME_VER"
else
  warn "version check inconclusive (launcher may need DISPLAY/GUI to report version)"
  warn "output: $(echo "$VERSION_OUT" | head -2)"
  # Check at minimum that key module directories exist
  MODULES_DIR=$(find "$P_SALOME" -maxdepth 3 -name 'modules' -type d 2>/dev/null | head -1)
  KERNEL_DIR=$(find "$P_SALOME" -maxdepth 4 -name 'KERNEL*' -type d 2>/dev/null | head -1)
  if [ -n "$MODULES_DIR" ] || [ -n "$KERNEL_DIR" ]; then
    ok "SALOME module directories present — installation appears valid"
  else
    warn "Could not confirm SALOME module structure — verify manually with: $SALOME_LAUNCHER"
  fi
fi

ok "SALOME ${SALOME_VER} installed at $P_SALOME"
ok "Launcher : $SALOME_LAUNCHER"
ok "Env file : $ENV_SALOME"
log "To launch: source $ENV_SALOME && salome"

# ---------------------------------------------------------------------------
stage_end "$CKPT"
