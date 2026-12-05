#!/usr/bin/env python3
"""Fetch size and LFS SHA-256 data for files in a Hugging Face model repo."""

import json
import sys
import urllib.error
import urllib.parse
import urllib.request


def url_path(value: str) -> str:
    return "/".join(urllib.parse.quote(part, safe="") for part in value.split("/"))


def fetch(url, data=None):
    headers = {"User-Agent": "hf-model-archive-verify"}
    if data is not None:
        headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    else:
        req = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return resp.getcode(), json.load(resp)
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", "replace")
        if exc.code in (401, 403):
            raise SystemExit(
                f"Hugging Face returned {exc.code} for {url}. This repo may be gated. "
                "This script will not log in or accept terms for you."
            )
        raise SystemExit(
            f"Hugging Face API request failed (http {exc.code}) for {url}: {body[:200]}"
        )


def sha_of(entry):
    lfs = entry.get("lfs") or {}
    oid = lfs.get("oid")
    if not oid:
        return None
    if oid.startswith("sha256:"):
        oid = oid[7:]
    if len(oid) == 64 and all(c in "0123456789abcdefABCDEF" for c in oid):
        return oid.lower()
    return None


def size_of(entry):
    lfs = entry.get("lfs") or {}
    if lfs.get("size") is not None:
        return int(lfs["size"])
    return int(entry["size"])


def collect(repo, revision, paths):
    base = f"https://huggingface.co/api/models/{url_path(repo)}"
    entries = {}
    try:
        _code, info = fetch(
            f"{base}/paths-info/{url_path(revision)}",
            json.dumps({"paths": paths}).encode("utf-8"),
        )
        for entry in info or []:
            if entry and entry.get("path"):
                entries[entry["path"]] = entry
    except SystemExit:
        raise
    except Exception as exc:
        print(f"paths-info failed, trying tree listing: {exc}", file=sys.stderr)

    missing = [path for path in paths if path not in entries]
    if missing or not entries:
        _code, tree = fetch(f"{base}/tree/{url_path(revision)}?recursive=1")
        for entry in tree or []:
            if entry and entry.get("path"):
                entries[entry["path"]] = entry

    out = {}
    for path in paths:
        entry = entries.get(path)
        if not entry:
            out[path] = None
        else:
            out[path] = {"size": size_of(entry), "sha256": sha_of(entry)}
    return out


def main() -> int:
    if len(sys.argv) < 4:
        print("Usage: hf_meta.py OWNER/NAME REVISION PATH [PATH ...]", file=sys.stderr)
        return 2
    repo, revision, paths = sys.argv[1], sys.argv[2], sys.argv[3:]
    json.dump(collect(repo, revision, paths), sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
