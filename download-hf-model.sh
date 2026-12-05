#!/usr/bin/env bash
# Download files from a Hugging Face model repo, with IPv4, resume, and retries.
# Uses curl -4 -L -C - --retry 5. Never logs in or accepts gated-model terms.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: download-hf-model.sh --repo OWNER/NAME --out-dir DIR --file PATH [--file PATH ...]
                            [--revision REV] [--log-file FILE] [--retries N] [--preserve-path]

  --repo            Hugging Face repo id, such as unsloth/Qwen4-35B-A3B-GGUF
  --out-dir         Directory to write the files into
  --file            Repo-relative file path (repeat as needed)
  --revision        Git revision (default: main)
  --log-file        Log path (default: <out-dir>/dl.log)
  --retries         Extra attempts around curl for each file (default: 5)
  --preserve-path   Keep repo subfolders under out-dir
USAGE
  exit 2
}

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  printf '%s\n' "$line"
  printf '%s\n' "$line" >> "$LOG_FILE"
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

url_path() {
  python3 -c 'import sys,urllib.parse; print("/".join(urllib.parse.quote(p, safe="") for p in sys.argv[1].split("/")))' "$1"
}

dest_path() {
  local rel="$1"
  if [[ "$PRESERVE_PATH" == 1 ]]; then
    mkdir -p "$OUT_DIR/$(dirname "$rel")"
    printf '%s\n' "$OUT_DIR/$rel"
  else
    printf '%s\n' "$OUT_DIR/$(basename "$rel")"
  fi
}

REPO=""
OUT_DIR=""
REVISION="main"
LOG_FILE=""
RETRIES=5
PRESERVE_PATH=0
FILES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --file) FILES+=("${2:-}"); shift 2 ;;
    --revision) REVISION="${2:-}"; shift 2 ;;
    --log-file) LOG_FILE="${2:-}"; shift 2 ;;
    --retries) RETRIES="${2:-}"; shift 2 ;;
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
if ! [[ "$RETRIES" =~ ^[1-9][0-9]*$ ]]; then
  echo "Retries must be at least 1." >&2
  exit 1
fi

SAFE=()
for f in "${FILES[@]}"; do
  SAFE+=("$(safe_rel "$f")")
done

if [[ "$PRESERVE_PATH" == 0 ]]; then
  declare -A leaves=()
  for rel in "${SAFE[@]}"; do
    leaf="$(basename "$rel")"
    if [[ -n "${leaves[$leaf]:-}" ]]; then
      echo "Two files share the name '$leaf'. Use --preserve-path, or pass fewer files." >&2
      exit 1
    fi
    leaves[$leaf]="$rel"
  done
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
LOG_FILE="${LOG_FILE:-$OUT_DIR/dl.log}"
mkdir -p "$(dirname "$LOG_FILE")"

failed=0
for rel in "${SAFE[@]}"; do
  dest="$(dest_path "$rel")"
  url="https://huggingface.co/${REPO}/resolve/$(url_path "$REVISION")/$(url_path "$rel")"
  log "start $rel"
  exit_code=1
  http=0
  attempt=1
  while [[ $attempt -le $RETRIES ]]; do
    set +e
    http="$(curl -4 -L -C - --retry 5 --retry-delay 2 -o "$dest" -w '%{http_code}' "$url")"
    exit_code=$?
    set -e
    if [[ "$http" == "401" || "$http" == "403" ]]; then
      log "end $rel exit $exit_code http $http"
      echo "Hugging Face returned $http. This file may be in a gated repo. This script will not log in or accept terms for you. Open the repo in a browser, read the terms, and accept them yourself if you choose to."
      failed=1
      exit_code=22
      break
    fi
    # 200/206 are complete or partial-content success. HTTP 416 or curl
    # exit 33 usually means the local file is already complete.
    if { [[ $exit_code -eq 0 ]] && [[ "$http" == "200" || "$http" == "206" || "$http" == "416" || "$http" == "0" ]]; } || [[ $exit_code -eq 33 ]]; then
      exit_code=0
      break
    fi
    if [[ $exit_code -eq 0 && "$http" -ge 400 ]]; then
      log "end $rel exit $exit_code http $http"
      failed=1
      exit_code=22
      break
    fi
    log "retry $attempt/$RETRIES $rel exit $exit_code http $http"
    attempt=$((attempt + 1))
  done
  log "end $rel exit $exit_code http $http"
  if [[ $exit_code -ne 0 ]]; then
    failed=1
  fi
done

if [[ $failed -ne 0 ]]; then
  log "download failed"
  exit 1
fi
log "download ok"
