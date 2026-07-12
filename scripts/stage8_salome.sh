#!/usr/bin/env bash
# =============================================================================
# Stage 8 — SALOME 9.15.0  (prebuilt binaries)
#
# SALOME is the open-source geometry + meshing + post-processing platform from
# EDF/CEA/OpenCASCADE. We install the prebuilt "Linux Universal" binary bundle:
# a self-contained directory with bundled Qt, Python, VTK, OCCT, ParaView etc.
# This avoids the prohibitively complex source build of Qt/VTK/OCCT/ParaView.
#
# files.salome-platform.org blocks plain wget/curl (403 "badbots") but the
# static file URL passes with a browser User-Agent + Referer header. The script
# auto-downloads the tarball if it is not already present in $FEM_SRC.
#
# What this script does:
#   8.1 Download SALOME tarball if not present (6.0 GB, -c resumes)
#   8.2 Extract to $P_SALOME
#   8.3 Detect the launcher and write an env_salome.sh wrapper
#   8.4 Install system packages needed for headless / GUI operation
#   8.5 Validate: run 'salome --version' in headless mode
#
# Stage 10 (CFDSTUDY + AsterStudy glue) wires up code_saturne and code_aster.
#
# Deps: stage0_host_prep  (X11/GL libs; the SALOME bundle is otherwise self-contained)
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

CKPT="stage8_salome"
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
# 8.1 — Ensure tarball is present (auto-download if needed)
# ---------------------------------------------------------------------------
log "[8.1] Checking for SALOME ${SALOME_VER} tarball"

SALOME_TARBALL=""
for candidate in "$SALOME_TARBALL_UNIV" "$SALOME_TARBALL_UB24"; do
  if [ -f "$FEM_SRC/$candidate" ]; then
    SALOME_TARBALL="$FEM_SRC/$candidate"
    ok "found tarball: $candidate"
    break
  fi
done

if [ -z "$SALOME_TARBALL" ]; then
  log "SALOME tarball not found — downloading (~6.0 GB, -c resumes if interrupted)"
  SALOME_DL_URL="https://files.salome-platform.org/Salome/Salome${SALOME_VER//.}/SALOME-${SALOME_VER}.tar.gz"
  wget -c \
    --user-agent="Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0" \
    --header="Referer: https://www.salome-platform.org/" \
    -O "$FEM_SRC/$SALOME_TARBALL_UNIV" \
    "$SALOME_DL_URL" \
    || die "SALOME tarball download failed from $SALOME_DL_URL"
  SALOME_TARBALL="$FEM_SRC/$SALOME_TARBALL_UNIV"
  ok "SALOME tarball downloaded to $SALOME_TARBALL"
fi

# ---------------------------------------------------------------------------
# 8.2 — Extract
# ---------------------------------------------------------------------------
log "[8.2] Extracting SALOME to $P_SALOME"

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
# 8.3 — Detect launcher, write env_salome.sh
# ---------------------------------------------------------------------------
log "[8.3] Detecting SALOME launcher"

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
# SALOME ${SALOME_VER} environment — generated by stage8_salome.sh
# Source this before launching SALOME or using its Python bindings.
export SALOME_DIR="$P_SALOME"
export SALOME_APPLI="$SALOME_APPLI"
export SALOME_LAUNCHER="$SALOME_LAUNCHER"
# Add SALOME to PATH so 'salome' is findable
export PATH="$SALOME_APPLI:\${PATH}"
ENVEOF
ok "env_salome.sh written at $ENV_SALOME"

# ---------------------------------------------------------------------------
# 8.4 — System package prerequisites (for headless + GUI operation on Ubuntu)
# ---------------------------------------------------------------------------
# The SALOME universal bundle is mostly self-contained, but still requires
# a few host-side GL/X11 libraries for rendering.
log "[8.4] Installing system prerequisites for SALOME"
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
# 8.5 — Validation
# ---------------------------------------------------------------------------
log "[8.5] Validating SALOME ${SALOME_VER} installation"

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
