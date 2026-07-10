#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# status.sh — token-cheap overview of build progress.
#   Prints which stages are complete, any pending failure digests, and the
#   tail of each stage summary. Read this at the start of a new chat session.
# ---------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/env.sh"

echo "=== FEM build status ==="
echo "prefix : $FEM_PREFIX"
echo "logs   : $FEM_LOGS"
echo

echo "--- checkpoints (done) ---"
if ls "$FEM_STATE"/*.done >/dev/null 2>&1; then
  for f in "$FEM_STATE"/*.done; do
    printf '  [x] %-24s %s\n' "$(basename "$f" .done)" "$(cat "$f")"
  done
else
  echo "  (none yet)"
fi
echo

echo "--- failure digests (unresolved) ---"
if ls "$FEM_LOGS"/*.FAIL.txt >/dev/null 2>&1; then
  for f in "$FEM_LOGS"/*.FAIL.txt; do
    echo "  [!] $f"
  done
  echo "  -> read the digest above for the error (small file)."
else
  echo "  (none)"
fi
echo

echo "--- stage summaries ---"
if ls "$FEM_LOGS"/*.summary >/dev/null 2>&1; then
  for f in "$FEM_LOGS"/*.summary; do
    echo "  # $(basename "$f")"
    sed 's/^/    /' "$f"
  done
else
  echo "  (none yet)"
fi
