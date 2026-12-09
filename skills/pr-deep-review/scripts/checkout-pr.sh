#!/usr/bin/env bash
# checkout-pr.sh — stage PR metadata, diff, linked issues, ADR files, and a
# real git checkout at the exact HEAD_SHA inside $PRR_DIR/repo.
#
# Usage: checkout-pr.sh <owner/repo> <pr-number> <base-sha> <head-sha> <bot-login>
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_auth.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_FULL="${1:?usage: checkout-pr.sh <owner/repo> <pr-number> <base-sha> <head-sha> <bot-login>}"
PR_NUMBER="${2:?missing pr-number}"
BASE_SHA="${3:?missing base-sha}"
HEAD_SHA="${4:?missing head-sha}"
BOT_LOGIN="${5:-}"

TMP_ROOT="${TMPDIR:-/tmp}"
PRR_DIR="${PRR_DIR:-${TMP_ROOT%/}/prdr-${REPO_FULL##*/}-${PR_NUMBER}}"
mkdir -p "$PRR_DIR"
REPO_DIR="$PRR_DIR/repo"

TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
if [ -z "$TOKEN" ]; then
  echo "ERROR=no GitHub token available for checkout"
  exit 1
fi

# 1. Fetch PR JSON and check if HEAD moved since webhook delivery
if ! gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" > "$PRR_DIR/pr.json" 2>"$PRR_DIR/err.log"; then
  echo "ERROR=failed to fetch PR metadata: $(head -c 200 "$PRR_DIR/err.log")"
  exit 1
fi

LIVE_HEAD="$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("head") or {}).get("sha",""))' "$PRR_DIR/pr.json")"
if [ -n "$LIVE_HEAD" ] && [ "$LIVE_HEAD" != "$HEAD_SHA" ]; then
  echo "HEAD_MOVED=1"
  echo "LIVE_HEAD=$LIVE_HEAD"
  exit 0
fi
echo "HEAD_MOVED=0"

# 2. Fetch diff, changed files list, linked issues, previous bot review, and ADR files
gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" -H "Accept: application/vnd.github.v3.diff" > "$PRR_DIR/diff.patch" 2>/dev/null || true
gh api --paginate "repos/$REPO_FULL/pulls/$PR_NUMBER/files" > "$PRR_DIR/files.json" 2>/dev/null || echo "[]" > "$PRR_DIR/files.json"
python3 - "$PRR_DIR/files.json" > "$PRR_DIR/files.txt" <<'PY'
import json, sys
for f in json.load(open(sys.argv[1])):
    print(f"{f.get('status','?'):8s} +{f.get('additions',0)}/-{f.get('deletions',0)}  {f.get('filename','')}")
PY

# Linked issues from PR body (#123, closes #123, etc.)
PRR_DIR="$PRR_DIR" REPO_FULL="$REPO_FULL" python3 - <<'PY'
import json, os, re, urllib.request

pr = json.load(open(os.path.join(os.environ["PRR_DIR"], "pr.json")))
body = (pr.get("body") or "") + "\n" + (pr.get("title") or "")
nums = sorted(set(re.findall(r"(?:closes|fixes|resolves|ref|issue)?\s*#(\d+)", body, re.I)), key=int)[:5]
repo = os.environ["REPO_FULL"]
token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""

out = []
for n in nums:
    if str(n) == str(pr.get("number")):
        continue
    try:
        req = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/issues/{n}",
            headers={"Accept": "application/vnd.github+json",
                     "Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=15) as r:
            iss = json.loads(r.read().decode())
        if "pull_request" in iss:
            continue
        out.append(f"## Issue #{n}: {iss.get('title','')}\nState: {iss.get('state','')}\n\n{(iss.get('body') or '(empty)')[:4000]}\n")
    except Exception:
        pass

with open(os.path.join(os.environ["PRR_DIR"], "linked-issues.md"), "w") as fh:
    fh.write("\n---\n".join(out) if out else "(no linked issues found in PR body)\n")
PY

# Previous bot review (helpful for recheck / anti-loop)
if [ -n "$BOT_LOGIN" ]; then
  gh api "repos/$REPO_FULL/pulls/$PR_NUMBER/reviews?per_page=100" > "$PRR_DIR/reviews.json" 2>/dev/null || echo "[]" > "$PRR_DIR/reviews.json"
  PRR_DIR="$PRR_DIR" BOT_LOGIN="$BOT_LOGIN" python3 - <<'PY'
import json, os
bot = os.environ["BOT_LOGIN"].lower()
revs = [r for r in json.load(open(os.path.join(os.environ["PRR_DIR"], "reviews.json")))
        if (r.get("user") or {}).get("login", "").lower() == bot]
with open(os.path.join(os.environ["PRR_DIR"], "prev-review.md"), "w") as fh:
    if revs:
        last = revs[-1]
        fh.write(f"<!-- state={last.get('state')} commit={last.get('commit_id')} -->\n{last.get('body') or ''}\n")
    else:
        fh.write("(no previous review by this bot)\n")
PY
fi

# ADR files in diff
bash "$SCRIPT_DIR/adr-diff-files.sh" "$REPO_FULL" "$PR_NUMBER" > "$PRR_DIR/adr-files.txt" 2>/dev/null || true

# 3. Real git checkout at exact HEAD_SHA (shallow, fetching base + head for git diff/log/blame)
rm -rf "$REPO_DIR"
mkdir -p "$REPO_DIR"
AUTH_URL="https://x-access-token:${TOKEN}@github.com/${REPO_FULL}.git"

if ! (
  cd "$REPO_DIR"
  git init -q
  git remote add origin "$AUTH_URL"
  git fetch -q --depth=50 origin "$HEAD_SHA" "$BASE_SHA" 2>/dev/null || \
    git fetch -q --depth=50 origin "pull/${PR_NUMBER}/head" "$BASE_SHA"
  git checkout -q --detach "$HEAD_SHA"
  # Strip token from remote URL so no tool/log leaks it
  git remote set-url origin "https://github.com/${REPO_FULL}.git"
); then
  echo "ERROR=git checkout failed for $REPO_FULL@$HEAD_SHA"
  exit 1
fi

ACTUAL_SHA="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || true)"
if [ "$ACTUAL_SHA" != "$HEAD_SHA" ]; then
  echo "ERROR=checkout SHA mismatch (got $ACTUAL_SHA, expected $HEAD_SHA)"
  exit 1
fi

echo "PRR_DIR=$PRR_DIR"
echo "REPO_DIR=$REPO_DIR"
echo "FILES_COUNT=$(wc -l < "$PRR_DIR/files.txt" | tr -d ' ')"
echo "DIFF_LINES=$(wc -l < "$PRR_DIR/diff.patch" | tr -d ' ')"
echo "ADR_COUNT=$(wc -l < "$PRR_DIR/adr-files.txt" | tr -d ' ')"
