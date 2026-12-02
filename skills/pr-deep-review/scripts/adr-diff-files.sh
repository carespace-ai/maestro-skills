#!/usr/bin/env bash
# adr-diff-files.sh — list ADR files carried by a PR's diff (added/modified),
# one path per line. Portable python3 implementation (no jq required).
#
# Usage: adr-diff-files.sh <owner/repo> <pr-number>
# Exit 0: authoritative list on stdout (empty if none).
# Exit 2: list could not be determined (auth/network/API error).
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_auth.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${ADR_CHECK_CONFIG:-$SCRIPT_DIR/adr-acceptance.json}"
repo="${1:-}"
pr="${2:-}"

if [ -z "$repo" ] || [ -z "$pr" ]; then
  echo "usage: $0 <owner/repo> <pr-number>" >&2
  exit 2
fi
if [ ! -f "$CONFIG" ]; then
  echo "adr-diff-files: config not found: $CONFIG" >&2
  exit 2
fi

REPO="$repo" PR="$pr" CONFIG="$CONFIG" python3 - <<'PY'
import json, os, re, sys, urllib.request

repo = os.environ["REPO"]
pr = os.environ["PR"]
config_path = os.environ["CONFIG"]

try:
    cfg = json.load(open(config_path))
    adr_dir = ((cfg.get("repos") or {}).get(repo) or {}).get("adr_dir") \
        or (cfg.get("defaults") or {}).get("adr_dir") \
        or "docs/adr"
    adr_dir = adr_dir.rstrip("/")
except Exception as e:
    print(f"adr-diff-files: invalid config ({e})", file=sys.stderr)
    sys.exit(2)

files_file = os.environ.get("ADR_FILES_JSON")
if files_file:
    try:
        files = json.load(open(files_file))
    except Exception as e:
        print(f"adr-diff-files: cannot read {files_file} ({e})", file=sys.stderr)
        sys.exit(2)
else:
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    files = []
    page = 1
    while True:
        url = f"https://api.github.com/repos/{repo}/pulls/{pr}/files?per_page=100&page={page}"
        req = urllib.request.Request(
            url,
            headers={"Accept": "application/vnd.github+json",
                     **({"Authorization": f"Bearer {token}"} if token else {})})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                batch = json.loads(r.read().decode())
        except Exception as e:
            print(f"adr-diff-files: API error ({e})", file=sys.stderr)
            sys.exit(2)
        if not batch:
            break
        files.extend(batch)
        if len(batch) < 100:
            break
        page += 1

pat = re.compile(rf"^{re.escape(adr_dir)}/[0-9]{{4}}-[^/]+\.md$")
for f in files:
    if f.get("status") in ("added", "modified") and pat.match(f.get("filename") or ""):
        print(f["filename"])
PY
