#!/usr/bin/env bash
# Verify local Hugging Face files against the model API, then write DONE.txt.
# Size is compared byte for byte. SHA-256 is checked when the API provides an LFS oid.
# Never logs in or accepts gated-model terms.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: verify-hf-model.sh --repo OWNER/NAME --out-dir DIR --file PATH [--file PATH ...]
                          [--revision REV] [--done-file FILE] [--preserve-path]
USAGE
  exit 2
}

safe_rel() {
  local rel="${1//\\//}"
  if [[ -z "$rel" || "$rel" == /* || "$rel" == *:* ]]; then
    echo "File path must be repo-relative: $1" >&2
    exit 1
  fi
  local part
  IFS=/ read -ra parts <<< "$rel"
  for part in "${parts[@]}"; do
    if [[ -z "$part" || "$part" == "." || "$part" == ".." ]]; then
      echo "File path is not safe: $1" >&2
      exit 1
    fi
  done
  printf '%s\n' "$rel"
}

local_path() {
  local rel="$1"
  if [[ "$PRESERVE_PATH" == 1 ]]; then
    printf '%s\n' "$OUT_DIR/$rel"
  else
    printf '%s\n' "$OUT_DIR/$(basename "$rel")"
  fi
}

file_sha256() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -- "$path" | awk '{print $1}'
  else
    echo "Need sha256sum or shasum to check LFS hashes." >&2
    exit 1
  fi
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPO=""
OUT_DIR=""
REVISION="main"
DONE_FILE=""
PRESERVE_PATH=0
FILES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --file) FILES+=("${2:-}"); shift 2 ;;
    --revision) REVISION="${2:-}"; shift 2 ;;
    --done-file) DONE_FILE="${2:-}"; shift 2 ;;
    --preserve-path) PRESERVE_PATH=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown argument: $1" >&2; usage ;;
  esac
done

[[ -n "$REPO" && -n "$OUT_DIR" && ${#FILES[@]} -gt 0 ]] || usage
if [[ ! "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "Repo must look like owner/name, got: $REPO" >&2
  exit 1
fi
if [[ ! -d "$OUT_DIR" ]]; then
  echo "Out dir does not exist: $OUT_DIR" >&2
  exit 1
fi
command -v python3 >/dev/null || { echo "python3 is required to read the Hugging Face API." >&2; exit 1; }

OUT_DIR="$(cd "$OUT_DIR" && pwd)"
DONE_FILE="${DONE_FILE:-$OUT_DIR/DONE.txt}"

SAFE=()
for f in "${FILES[@]}"; do
  SAFE+=("$(safe_rel "$f")")
done

META_JSON="$(python3 "$SCRIPT_DIR/hf_meta.py" "$REPO" "$REVISION" "${SAFE[@]}")"
export META_JSON

failed=0
tmp_report="$(mktemp)"
{
  echo "verified $(date '+%Y-%m-%d %H:%M:%S')"
  echo "repo: $REPO"
  echo "revision: $REVISION"
} > "$tmp_report"

for rel in "${SAFE[@]}"; do
  local="$(local_path "$rel")"
  if [[ ! -f "$local" ]]; then
    echo "MISSING  $rel"
    failed=1
    continue
  fi
  local_size="$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$local")"
  remote_line="$(python3 -c 'import json,os,sys; m=json.loads(os.environ["META_JSON"]); e=m.get(sys.argv[1]); print("NONE" if e is None else "%s\t%s" % (e["size"], e["sha256"] or ""))' "$rel")"
  if [[ "$remote_line" == "NONE" ]]; then
    echo "NO API ENTRY  $rel  local=$local_size"
    failed=1
    continue
  fi
  remote_size="${remote_line%%$'\t'*}"
  sha="${remote_line#*$'\t'}"
  size_ok=0
  [[ "$local_size" == "$remote_size" ]] && size_ok=1
  hash_ok=1
  hash_text="sha256=skipped (not an LFS file)"
  if [[ -n "$sha" ]]; then
    echo "hashing $rel ($local_size bytes)..."
    local_sha="$(file_sha256 "$local")"
    if [[ "$local_sha" == "$sha" ]]; then
      hash_text="sha256=$local_sha"
    else
      hash_ok=0
      hash_text="sha256 mismatch local=$local_sha remote=$sha"
    fi
  fi
  if [[ $size_ok -eq 1 && $hash_ok -eq 1 ]]; then
    echo "OK  $rel  $local_size  $hash_text"
    echo "OK  $rel  $local_size  $hash_text" >> "$tmp_report"
  else
    echo "FAIL  $rel  local=$local_size remote=$remote_size  $hash_text"
    failed=1
  fi
done

if [[ $failed -ne 0 ]]; then
  rm -f "$DONE_FILE" "$tmp_report"
  echo "verify failed"
  exit 1
fi
echo "all files matched" >> "$tmp_report"
mv "$tmp_report" "$DONE_FILE"
echo "verify ok, wrote $DONE_FILE"
