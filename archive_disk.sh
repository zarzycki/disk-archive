#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "Usage: $0 /Volumes/DISK_NAME [--outdir DIR] [--jobs N]"
  echo "  --outdir  Where to write hashes/tree/html files (default: current directory)"
  echo "  --jobs    Parallel hash jobs (default: 4)"
  exit 1
}

if [[ $# -lt 1 ]]; then usage; fi

if [[ "$1" == "--help" || "$1" == "-h" ]]; then usage; fi

VOLPATH="$1"
shift

OUTDIR="$(pwd)"
JOBS=4
# Use active conda env's python if available, otherwise fall back to system python3
PYTHON="${CONDA_PREFIX:+${CONDA_PREFIX}/bin/python3}"
PYTHON="${PYTHON:-python3}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --outdir) OUTDIR="$2"; shift 2 ;;
    --jobs)   JOBS="$2";   shift 2 ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

if [[ ! -d "$VOLPATH" ]]; then
  echo "ERROR: '$VOLPATH' does not exist or is not a directory." >&2
  exit 1
fi

if [[ ! -d "$OUTDIR" ]]; then
  echo "ERROR: --outdir '$OUTDIR' does not exist." >&2
  exit 1
fi

VOL_NAME=$(basename "$VOLPATH")
TREE_FILE="${OUTDIR}/tree_${VOL_NAME}.txt"

echo "========================================"
echo "  archive_disk: $VOL_NAME"
echo "  volume : $VOLPATH"
echo "  outdir : $OUTDIR"
echo "  jobs   : $JOBS"
echo "  python : $PYTHON"
echo "========================================"

# Step 1: disable Spotlight
echo ""
echo ">>> [1/5] Disabling Spotlight on $VOLPATH"
echo "    (sudo calls may prompt for your password)"
"$SCRIPT_DIR/turn_off_spotlight.sh" "$VOLPATH"

# Step 2: hash all files
echo ""
echo ">>> [2/5] Hashing files in $VOLPATH"
"$SCRIPT_DIR/parallel_hash.sh" "$VOLPATH" --outdir "$OUTDIR" --jobs "$JOBS"

# Step 3: build HTML viewer from the tree file parallel_hash produced
echo ""
echo ">>> [3/5] Building HTML viewer from $TREE_FILE"
$PYTHON "$SCRIPT_DIR/tree_to_html.py" "$TREE_FILE"

# Step 4: build disk usage chart (optional — skipped gracefully if matplotlib is missing)
echo ""
echo ">>> [4/5] Building disk usage chart"
if $PYTHON "$SCRIPT_DIR/plot_disk_usage.py" "$OUTDIR"; then
  CHART_LINE="  Chart  : ${OUTDIR}/all_disk_usage.png"
else
  CHART_LINE="  Chart  : skipped (see error above)"
fi

# Step 5: rebuild the combined search index across every disk's html_*.html in OUTDIR
echo ""
echo ">>> [5/5] Building combined HTML index in $OUTDIR"
$PYTHON "$SCRIPT_DIR/combine_html.py" "$OUTDIR"

echo ""
echo "========================================"
echo "  Done."
echo "  Hashes : ${OUTDIR}/hashes_${VOL_NAME}.txt"
echo "  Tree   : $TREE_FILE"
echo "  HTML   : ${OUTDIR}/html_${VOL_NAME}.html"
echo "$CHART_LINE"
echo "  Index  : ${OUTDIR}/html_ALL.html"
echo "========================================"
