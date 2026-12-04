#!/bin/bash

# --- Parse arguments ---
DIR=${1:-.}
shift
TOOL=xxhsum
JOBS=4
OUTDIR=.
OUTFILE=

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tool)    TOOL="$2";    shift 2 ;;
    --outfile) OUTFILE="$2"; shift 2 ;;
    --jobs)    JOBS="$2";    shift 2 ;;
    --outdir)  OUTDIR="$2";  shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ ! -d "$OUTDIR" ]]; then
  echo "Error: --outdir '$OUTDIR' does not exist." >&2
  exit 1
fi

VOL_NAME=$(basename "$DIR")
OUTFILE=${OUTFILE:-${OUTDIR}/hashes_${VOL_NAME}.txt}
ERROR_LOG="${OUTDIR}/hash_errors.log"

echo "Scanning directory: $DIR"
echo "Hashing tool: $TOOL"
echo "Output file: $OUTFILE"
echo "Parallel jobs: $JOBS"

# --- Dependency checks ---
REQUIRED_CMDS=("find" "xargs" "stat" "$TOOL")

if ! command -v flock >/dev/null 2>&1; then
  echo "Error: 'flock' is required but not found. Install via 'brew install flock'." >&2
  exit 1
fi

for cmd in "${REQUIRED_CMDS[@]}"; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required tool '$cmd' is not installed or not in PATH." >&2
    exit 1
  fi
done

# --- Figure out total files ---

# Each line is "path<TAB>size" so a file whose size has changed since the last run
# is treated as new. Sorted so ALL_FILES_TMP can be used with comm (which requires sorted inputs)
ALL_FILES_TMP=$(mktemp)
find "$DIR" \( -path '*/.*' -prune \) -o -type f -size +1k -print0 | xargs -0 stat -f '%N%t%z' | sort > "$ALL_FILES_TMP"
TOTAL=$(wc -l < "$ALL_FILES_TMP" | tr -d ' ')
echo "Total files: $TOTAL"

# --- Save disk usage summary ---
DISK_OUT="${OUTDIR}/disk_${VOL_NAME}.txt"
echo "Saving disk summary to $DISK_OUT ..."
read -r DF_TOTAL_KB DF_USED_KB DF_FREE_KB < <(df -k "$DIR" | awk 'NR==2 {print $2, $3, $4}')
fmt_kb() {
  awk -v n="$1" 'BEGIN {
    b = n * 1024
    if      (b >= 1e12) printf "%.1fT", b/1e12
    else if (b >= 1e9)  printf "%.1fG", b/1e9
    else if (b >= 1e6)  printf "%.1fM", b/1e6
    else                printf "%.1fK", b/1e3
  }'
}
DF_TOTAL=$(fmt_kb "$DF_TOTAL_KB")
DF_USED=$(fmt_kb "$DF_USED_KB")
DF_FREE=$(fmt_kb "$DF_FREE_KB")
if command -v diskutil >/dev/null 2>&1; then
  FS_TYPE=$(diskutil info "$DIR" 2>/dev/null | awk -F': +' '/File System Personality/ {print $2}' | xargs)
  FS_TYPE="${FS_TYPE:-unknown}"
else
  FS_TYPE="unknown"
fi
echo "${VOL_NAME} | total: ${DF_TOTAL} | used: ${DF_USED} | free: ${DF_FREE} | fs: ${FS_TYPE}" | tee "$DISK_OUT"

# --- Save directory tree (optional preview of contents) ---
TREE_OUT="${OUTDIR}/tree_${VOL_NAME}.txt"

echo "Saving directory tree to $TREE_OUT ..."
if [[ -f "$TREE_OUT" ]]; then
  echo "Tree already exists."
  mv "$TREE_OUT" "${TREE_OUT}.tmp"
  tree -f -s -D "$DIR" | sed "s|$DIR/||" > "$TREE_OUT"
  echo "Diff from previous tree:"
  diff -w "${TREE_OUT}.tmp" "$TREE_OUT"
  rm -v "${TREE_OUT}.tmp"
else
  echo "Tree does not exist."
  tree -f -s -D "$DIR" | sed "s|$DIR/||" > "$TREE_OUT"
fi

# --- Build list of already hashed files ---
HASHED_TMP=$(mktemp)
# What HASHED_TMP is compared against: "path<TAB>size" normally, path only for legacy MD5 files
COMPARE_TMP="$ALL_FILES_TMP"
MD5_FORMAT=false

# awk helper: turn an output line "<hash>  <path> | size: <N> bytes | modified: ..." into "path<TAB>size".
# The " | size: ... | modified: ..." suffix is matched anchored to end of line (not $2) to handle
# filenames with spaces or even " | size: " in them.
ENTRY_KEY_AWK='function entry_key(line,   path, size) {
  path = line; sub(/^[^ ]+  /, "", path)
  if (match(path, / \| size: [^ ]* bytes \| modified: [^|]*$/)) {
    size = substr(path, RSTART + 9); sub(/ .*$/, "", size)
    path = substr(path, 1, RSTART - 1)
  }
  return path "\t" size
}'

if [[ -f "$OUTFILE" ]]; then
  echo "Hash file exists: $OUTFILE. Loading already-hashed files to skip..."
  if grep -q '^MD5 (' "$OUTFILE"; then
    MD5_FORMAT=true
    echo "Warning: $OUTFILE is in legacy MD5 format. Matching on path only (size changes not detected) and stale entry removal will be skipped. Re-run from scratch to migrate to xxhsum." >&2
    grep '^MD5 (' "$OUTFILE" | sed -E 's/^MD5 \((.+)\) =.*/\1/' >> "$HASHED_TMP"
    COMPARE_TMP=$(mktemp)
    awk '{sub(/\t[^\t]*$/, ""); print}' "$ALL_FILES_TMP" | sort -u > "$COMPARE_TMP"
  else
    awk "$ENTRY_KEY_AWK"' { print entry_key($0) }' "$OUTFILE" >> "$HASHED_TMP"
  fi
  sort -u "$HASHED_TMP" -o "$HASHED_TMP"
  echo "$(wc -l < "$HASHED_TMP") file(s) already hashed."

  # Remove stale entries: files recorded in a previous run but since deleted from disk
  # or changed size (they get re-hashed below)
  # comm -23: keep only lines unique to HASHED_TMP (i.e., not on disk anymore at that size)
  STALE_TMP=$(mktemp)
  comm -23 "$HASHED_TMP" "$COMPARE_TMP" > "$STALE_TMP"
  STALE_COUNT=$(wc -l < "$STALE_TMP" | tr -d ' ')
  if [[ "$STALE_COUNT" -gt 0 ]]; then
    if [[ "$MD5_FORMAT" == true ]]; then
      echo "Warning: $STALE_COUNT stale entry/entries detected but removal skipped for legacy MD5-format file." >&2
    else
      echo "$STALE_COUNT stale entry/entries found (deleted from disk or size changed) — removing from $OUTFILE..."
      tr '\t' ' ' < "$STALE_TMP" | sed 's/ \([^ ]*\)$/ (size: \1)/'
      # Use a temp file beside OUTFILE to avoid cross-filesystem mv failures (e.g. OneDrive)
      CLEANED=$(mktemp "$(dirname "$OUTFILE")/.cleaned.XXXXXX")
      awk "$ENTRY_KEY_AWK"' NR==FNR {stale[$0]=1; next} !(entry_key($0) in stale)' "$STALE_TMP" "$OUTFILE" > "$CLEANED"
      mv "$CLEANED" "$OUTFILE" || { echo "Error: failed to update $OUTFILE" >&2; rm -f "$CLEANED"; }
    fi
  else
    echo "No stale entries found."
  fi
  rm -f "$STALE_TMP"
else
  echo "Hash file does not exist. All files will be hashed."
fi

# --- Compute files to hash this run ---
# comm -23: keep only lines unique to COMPARE_TMP (i.e., new, or size changed since last hash)
TO_HASH_TMP=$(mktemp)
if [[ "$MD5_FORMAT" == true ]]; then
  comm -23 "$COMPARE_TMP" "$HASHED_TMP" > "$TO_HASH_TMP"
  rm -f "$COMPARE_TMP"
else
  # Drop the trailing "<TAB>size" so only the path is passed to the workers
  comm -23 "$COMPARE_TMP" "$HASHED_TMP" | awk '{sub(/\t[^\t]*$/, ""); print}' > "$TO_HASH_TMP"
fi
rm -f "$ALL_FILES_TMP" "$HASHED_TMP"
TO_HASH_COUNT=$(wc -l < "$TO_HASH_TMP" | tr -d ' ')
SKIP_COUNT=$(( TOTAL - TO_HASH_COUNT ))
TOTAL=$TO_HASH_COUNT
echo "Files to hash: $TOTAL (skipping $SKIP_COUNT already hashed)"

# --- Create temp files and lock file ---

# Create a temporary file to store the count of successfully hashed files
COUNTER=$(mktemp)
# Create a temporary file to store the count of failed hash attempts
FAILED=$(mktemp)
# Create a temporary file to use as a lock for synchronizing access to COUNTER and FAILED
LOCK=$(mktemp)
# Initialize the COUNTER file with 0 (no files processed yet)
echo 0 > "$COUNTER"
# Initialize the FAILED file with 0 (no failures yet)
echo 0 > "$FAILED"
# Truncate (or create) the error log file to start fresh
if [[ ! -f "$ERROR_LOG" ]]; then
  > "$ERROR_LOG"
fi
# Truncate (or create) the output file to store hash results
if [[ ! -f "$OUTFILE" ]]; then
  > "$OUTFILE"
fi


# --- Hashing function ---
# This function is called once per file (in parallel) to:
#   1. Hash the file using the specified tool (e.g., md5, sha256sum).
#   2. Record the file size and modification timestamp (BSD-compatible stat).
#   3. Append the results to the output file in a human-readable format.
#   4. Use a file lock (via `flock`) to safely increment a global counter
#      tracking success and failure across parallel jobs.
#   5. On failure, increment the failure counter and log the filename to
#      the error log.
#   6. Print real-time progress to stderr showing number processed and failed.
#
# Note:
#   - This function is exported and executed in parallel by `xargs`.
#   - It relies on global environment variables: $TOOL, $COUNTER, $FAILED,
#     $LOCK, $OUTFILE, $TOTAL, $ERROR_LOG.
# -----------------------------------------------------------------------------
hash_and_count() {
    FILE="$1"

    # Run the hash tool on the file, capture output if successful, log errors if not
    if HASH=$("$TOOL" "$FILE" 2>> "$ERROR_LOG"); then
        SIZE=$(stat -f%z "$FILE" 2>/dev/null)
        MODIFIED=$(stat -f"%Sm" -t "%Y-%m-%d %H:%M:%S" "$FILE" 2>/dev/null)

        echo "$HASH | size: ${SIZE:-N/A} bytes | modified: ${MODIFIED:-N/A}" >> "$OUTFILE"

        flock "$LOCK" bash -c "echo \$((\$(<\"$COUNTER\") + 1)) > \"$COUNTER\""
    else
        flock "$LOCK" bash -c "echo \$((\$(<\"$FAILED\") + 1)) > \"$FAILED\""
        echo "FAILED: $FILE" >> "$ERROR_LOG"
    fi

    COUNT=$(<"$COUNTER")
    FAIL=$(<"$FAILED")
    printf "\rProcessed: %d of %d (Failed: %d)" "$COUNT" "$TOTAL" "$FAIL" >&2
}


export -f hash_and_count
export COUNTER FAILED LOCK TOOL OUTFILE TOTAL ERROR_LOG

# --- Time the hashing ---
START_TIME=$(date +%s)

# Feed only unhashed files to the parallel workers
tr '\n' '\0' < "$TO_HASH_TMP" | xargs -0 -n 1 -P "$JOBS" bash -c 'hash_and_count "$1"' _

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

echo -e "\nDone in $DURATION seconds."
echo "Successful: $(<"$COUNTER")"
echo "Failed:     $(<"$FAILED")"
echo "Skipped:    $SKIP_COUNT"
echo "Results saved to: $OUTFILE"
echo "Errors logged to: $ERROR_LOG"

echo "Sorting output..."
sort "$OUTFILE" -o "$OUTFILE"

rm "$COUNTER" "$FAILED" "$LOCK" "$TO_HASH_TMP"