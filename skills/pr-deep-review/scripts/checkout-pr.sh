#!/usr/bin/env bash
# checkout-pr.sh — stage PR metadata, diff, linked issues, ADR files, and a
# real git checkout inside $PRR_DIR/repo: at GitHub's test merge of HEAD_SHA into
# the current base tip when that merge is current (CHECKOUT_REF=merge), else at
# the exact HEAD_SHA (CHECKOUT_REF=head). refs/prr/head always names HEAD_SHA.
#
# Usage: checkout-pr.sh <owner/repo> <pr-number> <base-sha> <head-sha> <bot-login>
#
# Merge state (merge-state.py, also written to $PRR_DIR/merge-state.txt):
#   clean      test merge == [current base tip, HEAD_SHA] → checked out there;
#              effective.patch = base tip → merge, what the PR changes in the base
#              as it is now (diff.patch starts at the merge base, which can be old)
#   conflict   the PR does not merge into its base; post-review.sh holds a PASS
#   unknown    GitHub had not computed `mergeable` after PRR_MERGE_WAIT seconds
#   stale      the test merge is missing or built from an older base or head
#
# Test seams: PRR_GIT_REMOTE (clone from this URL instead of GitHub).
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

# 1b. Merge state — GitHub computes `mergeable` lazily: a null is read again every
# 15 s for up to PRR_MERGE_WAIT seconds (default 60)
cp "$PRR_DIR/pr.json" "$PRR_DIR/.pr-state.json"
MWAIT="${PRR_MERGE_WAIT:-60}"; MWAITED=0
while :; do
  MS="$(python3 "$SCRIPT_DIR/merge-state.py" "$PRR_DIR/.pr-state.json" 2>/dev/null)"
  MERGE_STATE="$(echo "$MS" | sed -n 's/^MERGE_STATE=//p')"; MERGE_STATE="${MERGE_STATE:-unknown}"
  { [ "$MERGE_STATE" = unknown ] && [ "$MWAITED" -lt "$MWAIT" ]; } || break
  sleep 15; MWAITED=$((MWAITED + 15))
  gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" > "$PRR_DIR/.pr-state.json" 2>/dev/null || : > "$PRR_DIR/.pr-state.json"
done
MERGEABLE_STATE="$(echo "$MS" | sed -n 's/^MERGEABLE_STATE=//p')"
MERGE_COMMIT=""; BASE_TIP=""
if [ "$MERGE_STATE" = mergeable ]; then
  MBASE="$(echo "$MS" | sed -n 's/^BASE_REF=//p')"
  MSHA="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("merge_commit_sha") or "")' "$PRR_DIR/.pr-state.json" 2>/dev/null)"
  [ -z "$MBASE" ] || BASE_TIP="$(gh api "repos/$REPO_FULL/branches/$MBASE" --jq '.commit.sha' 2>/dev/null)"
  : > "$PRR_DIR/.merge-commit.json"
  [[ "$MSHA" =~ ^[0-9a-f]{40}$ ]] && gh api "repos/$REPO_FULL/git/commits/$MSHA" > "$PRR_DIR/.merge-commit.json" 2>/dev/null
  MS="$(python3 "$SCRIPT_DIR/merge-state.py" "$PRR_DIR/.pr-state.json" "$HEAD_SHA" "$BASE_TIP" "$PRR_DIR/.merge-commit.json" 2>/dev/null)"
  MERGE_STATE="$(echo "$MS" | sed -n 's/^MERGE_STATE=//p')"; MERGE_STATE="${MERGE_STATE:-stale}"
  [ "$MERGE_STATE" != clean ] || MERGE_COMMIT="$(echo "$MS" | sed -n 's/^MERGE_COMMIT=//p')"
fi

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
AUTH_URL="${PRR_GIT_REMOTE:-https://x-access-token:${TOKEN}@github.com/${REPO_FULL}.git}"

if ! (
  cd "$REPO_DIR"
  git init -q
  git remote add origin "$AUTH_URL"
  git fetch -q --depth=50 origin "$HEAD_SHA" "$BASE_SHA" 2>/dev/null || \
    git fetch -q --depth=50 origin "pull/${PR_NUMBER}/head" "$BASE_SHA"
  git checkout -q --detach "$HEAD_SHA"
  git update-ref refs/prr/head "$HEAD_SHA"
); then
  git -C "$REPO_DIR" remote set-url origin "https://github.com/${REPO_FULL}.git" 2>/dev/null
  echo "ERROR=git checkout failed for $REPO_FULL@$HEAD_SHA"
  exit 1
fi

# 3b. When the test merge is current, read the PR there: the code as it would land
CHECKOUT_REF="head"; CHECKOUT_SHA="$HEAD_SHA"; EFFECTIVE_STATUS="none"
: > "$PRR_DIR/effective.patch"
if [ -n "$MERGE_COMMIT" ]; then
  if (
    cd "$REPO_DIR"
    git fetch -q --depth=50 origin "+refs/pull/${PR_NUMBER}/merge:refs/prr/merge" 2>/dev/null || exit 1
    [ "$(git rev-parse refs/prr/merge)" = "$MERGE_COMMIT" ] || exit 1
    [ "$(git rev-parse "$MERGE_COMMIT^1")" = "$BASE_TIP" ] || exit 1
    git update-ref refs/prr/base "$BASE_TIP"
    git diff "$BASE_TIP" "$MERGE_COMMIT" > "$PRR_DIR/effective.patch" || exit 1
    git checkout -q --detach "$MERGE_COMMIT"
  ); then
    CHECKOUT_REF=merge; CHECKOUT_SHA="$MERGE_COMMIT"; EFFECTIVE_STATUS=ok
  else
    # the test merge moved or could not be fetched: stay on the head
    : > "$PRR_DIR/effective.patch"; EFFECTIVE_STATUS=missing
    git -C "$REPO_DIR" checkout -q --detach "$HEAD_SHA" 2>/dev/null
  fi
fi
# Strip token from remote URL so no tool/log leaks it
git -C "$REPO_DIR" remote set-url origin "https://github.com/${REPO_FULL}.git"

ACTUAL_SHA="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || true)"
if [ "$ACTUAL_SHA" != "$CHECKOUT_SHA" ]; then
  echo "ERROR=checkout SHA mismatch (got $ACTUAL_SHA, expected $CHECKOUT_SHA)"
  exit 1
fi
printf 'MERGE_STATE=%s\nMERGEABLE_STATE=%s\nMERGE_COMMIT=%s\nBASE_TIP=%s\nCHECKOUT_REF=%s\nEFFECTIVE_STATUS=%s\n' \
  "$MERGE_STATE" "${MERGEABLE_STATE:-unknown}" "$MERGE_COMMIT" "$BASE_TIP" "$CHECKOUT_REF" "$EFFECTIVE_STATUS" \
  > "$PRR_DIR/merge-state.txt"

echo "PRR_DIR=$PRR_DIR"
echo "REPO_DIR=$REPO_DIR"
echo "FILES_COUNT=$(wc -l < "$PRR_DIR/files.txt" | tr -d ' ')"
echo "DIFF_LINES=$(wc -l < "$PRR_DIR/diff.patch" | tr -d ' ')"
echo "ADR_COUNT=$(wc -l < "$PRR_DIR/adr-files.txt" | tr -d ' ')"
cat "$PRR_DIR/merge-state.txt"
echo "EFFECTIVE_LINES=$(wc -l < "$PRR_DIR/effective.patch" | tr -d ' ')"
