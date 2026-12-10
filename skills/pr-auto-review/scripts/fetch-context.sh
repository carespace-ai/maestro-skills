#!/usr/bin/env bash
# fetch-context.sh — stage everything the review needs for one PR into files,
# so the skill reads only what it needs instead of dumping API JSON into context.
#
# Usage: fetch-context.sh <REPO_FULL> <PR_NUMBER> <BASE_SHA> [BOT_LOGIN]
#
# $HEAD_SHA (from the guard's run env) is the commit this run reviews. If the PR
# head has already moved past it, nothing is staged for review: HEAD_MOVED=1 is
# printed and written to status.env, and post-review.sh then posts nothing — the
# run of the newer push reviews the PR.
#
# Writes to $PRR_DIR (default ${TMPDIR:-/tmp}/prr-<repo>-<pr>/):
#   pr.json            title, body, author, labels, size, head sha
#   linked-issues.md   bodies of the issues the PR closes (the PR's purpose)
#   files.txt          changed paths, one per line
#   diff.patch         full unified diff (rebuilt from per-file patches when the
#                      whole-PR diff is too large for GitHub to serve)
#   diff-unread.txt    text files whose patch could not be fetched (read them at HEAD)
#   effective.patch    the change the PR makes to its base AS THE BASE IS NOW: the
#                      diff from the base tip to GitHub's test merge (refs/pull/N/merge).
#                      Staged only when MERGE_STATE=clean. diff.patch starts at the
#                      merge base, which can be days old.
#   review-ref.txt     the commit to read full files at: the test merge when
#                      MERGE_STATE=clean, else HEAD_SHA
#   context-layer.md   Context Layer nodes (AGENTS.md) read at BASE_SHA — root in
#                      full, nearest nodes in full while they fit, the rest excerpted
#   nodes/             full text of every staged node (for the excerpted ones)
#   profile.md         the repo's review profile (repos/<repo>/review.md) + the
#                      checklist of each stack the changed files belong to
#   risk-files.txt     changed files on a risk path — read in full, never skimmed
#   human-files.txt    changed files the bot never approves on its own (human_paths)
#   relations.md       cross-repo contracts this PR touches and what to verify
#   cross/<repo>/      sparse copy of the other side of each touched contract
#   linked-prs.md      PRs in other carespace repos that this PR's body points at
#   status.env         DIFF_STATUS / CONTEXT_STATUS / HUMAN_FILES / HEAD_MOVED /
#                      MERGE_STATE / CI_IGNORE / CI_HOLD — post-review.sh refuses to APPROVE a PR whose
#                      diff could not be read or that touches a human-only path
#                      (and re-reads the merge state itself before posting)
#   ci.txt             check status at fetch time (informational, often pending)
#   prior-blockers.md  body of the bot's latest CHANGES_REQUESTED review (if any)
#   incremental.patch  what changed since the commit of the bot's previous review,
#                      limited to this PR's files: since the block (recheck) or
#                      since the last clean read (delta, with delta-files.txt)
#
# The Context Layer is read from the BASE sha on purpose: a PR must not be able
# to rewrite the reviewer's instructions by editing AGENTS.md in its own diff.
#
# Merge state (merge-state.py): GitHub computes `mergeable` lazily, so a null is
# read again every 15 s for up to PRR_MERGE_WAIT seconds (default 60). The test
# merge is used only when its parents are exactly [current base tip, HEAD_SHA].
#
# Test seams: PRR_PR_STATE_FILE (a `GET pulls/N` JSON instead of the live PR) and
# PRR_PIN_MERGE_BASE=<sha> (eval-stage.sh: take the files and the diff from
# `compare/<sha>...$HEAD_SHA` instead of the live PR, whose head has moved on).
#
# Prints KEY=VALUE summary lines. Exits non-zero only if the PR itself can't be read.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_auth.sh"

REPO="${1:?REPO_FULL}"; PR="${2:?PR_NUMBER}"; BASE_SHA="${3:?BASE_SHA}"; BOT="${4:-}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_ROOT="${TMPDIR:-/tmp}"
DIR="${PRR_DIR:-${TMP_ROOT%/}/prr-${REPO##*/}-$PR}"
MAX_NODES="${PRR_MAX_NODES:-12}"        # nodes fetched per PR (budgets: context-assemble.py)
rm -rf "$DIR"; mkdir -p "$DIR/nodes"
# Fail closed: until the diff is staged, this PR counts as unreadable.
printf 'DIFF_STATUS=missing\nCONTEXT_STATUS=error\n' > "$DIR/status.env"

# Only fields every gh release knows: an unknown --json field fails the whole call,
# and the gh in the Maestro container is older than the one on a laptop.
gh pr view "$PR" --repo "$REPO" \
  --json number,title,body,author,labels,additions,deletions,changedFiles,headRefOid,baseRefName \
  > "$DIR/pr.json" || { echo "ERROR=cannot read PR $REPO#$PR"; exit 1; }

# `gh pr diff` below serves the CURRENT head; the review is pinned to $HEAD_SHA.
# If they differ, the diff would not be the commit being reviewed — stand down.
HEAD_NOW="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("headRefOid",""))' "$DIR/pr.json" 2>/dev/null)"
PIN="${PRR_PIN_MERGE_BASE:-}"
[ -z "$PIN" ] || [[ "$PIN" =~ ^[0-9a-f]{40}$ && "${HEAD_SHA:-}" =~ ^[0-9a-f]{40}$ ]] \
  || { echo "ERROR=PRR_PIN_MERGE_BASE needs a 40-character merge base and HEAD_SHA"; exit 1; }
if [ -z "$PIN" ] && [ -n "${HEAD_SHA:-}" ] && [ -n "$HEAD_NOW" ] && [ "$HEAD_NOW" != "$HEAD_SHA" ]; then
  printf 'DIFF_STATUS=missing\nCONTEXT_STATUS=error\nHEAD_MOVED=1\n' > "$DIR/status.env"
  echo "PRR_DIR=$DIR"; echo "HEAD_MOVED=1"; echo "HEAD_NOW=$HEAD_NOW"
  exit 0
fi

# Changed files (with per-file patches) — one retry, the list drives everything below
for _try in 1 2; do
  if [ -n "$PIN" ]; then
    gh api "repos/$REPO/compare/$PIN...$HEAD_SHA" --jq '.files' > "$DIR/.files.json" 2> "$DIR/.files.err" && break
  else
    gh api --paginate "repos/$REPO/pulls/$PR/files?per_page=100" > "$DIR/.files.json" 2> "$DIR/.files.err" && break
  fi
  sleep 2
done
python3 "$HERE/diff-fallback.py" --names "$DIR/.files.json" > "$DIR/files.txt" 2>/dev/null
if [ -n "$PIN" ]; then
  CHANGED="$(wc -l < "$DIR/files.txt" | tr -d ' ')"
else
  CHANGED="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("changedFiles",0))' "$DIR/pr.json" 2>/dev/null || echo 0)"
fi

# Diff — the whole-PR diff when GitHub serves it, else stitched from per-file patches.
# Never leave an empty diff looking like "nothing to flag".
: > "$DIR/diff-unread.txt"
pr_diff() {
  if [ -n "$PIN" ]; then
    gh api "repos/$REPO/compare/$PIN...$HEAD_SHA" -H 'Accept: application/vnd.github.diff'
  else
    gh pr diff "$PR" --repo "$REPO"
  fi
}
if pr_diff > "$DIR/diff.patch" 2> "$DIR/.diff.err" && [ -s "$DIR/diff.patch" ]; then
  DIFF_STATUS=ok; DIFF_UNREAD=0
elif [ "$CHANGED" = "0" ] && [ ! -s "$DIR/files.txt" ] && [ ! -s "$DIR/.files.err" ]; then
  DIFF_STATUS=ok; DIFF_UNREAD=0          # genuinely empty PR
else
  FB="$(python3 "$HERE/diff-fallback.py" "$DIR/.files.json" "$DIR/diff.patch" "$DIR/diff-unread.txt" "$CHANGED" 2>/dev/null)"
  DIFF_STATUS="$(echo "$FB" | sed -n 's/^DIFF_STATUS=//p')"; DIFF_UNREAD="$(echo "$FB" | sed -n 's/^DIFF_UNREAD=//p')"
  DIFF_STATUS="${DIFF_STATUS:-missing}"; DIFF_UNREAD="${DIFF_UNREAD:-0}"
fi
gh pr checks "$PR" --repo "$REPO" > "$DIR/ci.txt" 2>&1 || true

# Merge state — what the PR does to its base as the base is NOW. diff.patch starts at
# the merge base, which can be days old (a branch that fell behind, a stacked PR
# retargeted after its parent was squash-merged). When GitHub's test merge of the
# head into the current base tip exists, files are read there and effective.patch is
# the change that lands. A PR that does not merge is still reviewed from its head;
# post-review.sh then holds the approve.
REVIEW_REF="${HEAD_SHA:-$HEAD_NOW}"; BASE_TIP=""; EFFECTIVE_STATUS=none; : > "$DIR/effective.patch"
MWAIT="${PRR_MERGE_WAIT:-60}"; MWAITED=0
while :; do
  if [ -n "${PRR_PR_STATE_FILE:-}" ]; then
    cp "$PRR_PR_STATE_FILE" "$DIR/.pr-state.json" 2>/dev/null || : > "$DIR/.pr-state.json"
  else
    gh api "repos/$REPO/pulls/$PR" > "$DIR/.pr-state.json" 2>/dev/null || : > "$DIR/.pr-state.json"
  fi
  MS="$(python3 "$HERE/merge-state.py" "$DIR/.pr-state.json" 2>/dev/null)"
  MERGE_STATE="$(echo "$MS" | sed -n 's/^MERGE_STATE=//p')"; MERGE_STATE="${MERGE_STATE:-unknown}"
  [ "$MERGE_STATE" = unknown ] && [ "$MWAITED" -lt "$MWAIT" ] || break
  sleep 15; MWAITED=$((MWAITED + 15))
done
MERGEABLE_STATE="$(echo "$MS" | sed -n 's/^MERGEABLE_STATE=//p')"
if [ "$MERGE_STATE" = mergeable ]; then
  MBASE="$(echo "$MS" | sed -n 's/^BASE_REF=//p')"
  MSHA="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("merge_commit_sha") or "")' "$DIR/.pr-state.json" 2>/dev/null)"
  [ -z "$MBASE" ] || BASE_TIP="$(gh api "repos/$REPO/branches/$MBASE" --jq '.commit.sha' 2>/dev/null)"
  : > "$DIR/.merge-commit.json"
  [[ "$MSHA" =~ ^[0-9a-f]{40}$ ]] && gh api "repos/$REPO/git/commits/$MSHA" > "$DIR/.merge-commit.json" 2>/dev/null
  MS="$(python3 "$HERE/merge-state.py" "$DIR/.pr-state.json" "$REVIEW_REF" "$BASE_TIP" "$DIR/.merge-commit.json" 2>/dev/null)"
  MERGE_STATE="$(echo "$MS" | sed -n 's/^MERGE_STATE=//p')"; MERGE_STATE="${MERGE_STATE:-stale}"
  if [ "$MERGE_STATE" = clean ]; then
    REVIEW_REF="$(echo "$MS" | sed -n 's/^REVIEW_REF=//p')"
    if gh api "repos/$REPO/compare/$BASE_TIP...$REVIEW_REF" -H 'Accept: application/vnd.github.diff' \
         > "$DIR/effective.patch" 2>/dev/null; then
      EFFECTIVE_STATUS=ok
    else
      : > "$DIR/effective.patch"; EFFECTIVE_STATUS=missing   # too large to serve: read diff.patch
    fi
  fi
fi
[[ "$REVIEW_REF" =~ ^[0-9a-f]{40}$ ]] || REVIEW_REF="${HEAD_SHA:-}"
echo "$REVIEW_REF" > "$DIR/review-ref.txt"

# Linked issues — first 3, bodies capped
: > "$DIR/linked-issues.md"
# Asked through GraphQL, not as a `gh pr view` JSON field (older gh
# rejects that field). Optional context: a failure here leaves the file empty.
gh api graphql -f owner="${REPO%%/*}" -f name="${REPO##*/}" -F pr="$PR" \
  -f query='query($owner:String!,$name:String!,$pr:Int!){repository(owner:$owner,name:$name){pullRequest(number:$pr){closingIssuesReferences(first:3){nodes{number}}}}}' \
  --jq '.data.repository.pullRequest.closingIssuesReferences.nodes[].number' 2>/dev/null |
while read -r n; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  gh issue view "$n" --repo "$REPO" --json number,title,body \
    --jq '"## #\(.number) \(.title)\n\n\(.body // "" | .[0:2000])\n"' >> "$DIR/linked-issues.md" 2>/dev/null
done

# Context Layer — pick nodes from the base tree (priority order), stage each one in
# full under nodes/, then let context-assemble.py decide what is inlined vs excerpted.
CONTEXT_STATUS=ok
for _try in 1 2; do
  gh api "repos/$REPO/git/trees/$BASE_SHA?recursive=1" \
    --jq '.tree[] | select(.type=="blob") | .path' > "$DIR/.tree.txt" 2>/dev/null && break
  : > "$DIR/.tree.txt"; CONTEXT_STATUS=error; sleep 2
done
[ -s "$DIR/.tree.txt" ] && CONTEXT_STATUS=ok
: > "$DIR/.nodes.tsv"; i=0; NODES_DROPPED=0
while read -r node; do
  [ -n "$node" ] || continue
  if [ "$i" -ge "$MAX_NODES" ]; then NODES_DROPPED=$((NODES_DROPPED + 1)); continue; fi
  f="$DIR/nodes/$(printf '%02d' "$i")-$(echo "$node" | tr '/' '_')"
  gh api "repos/$REPO/contents/$node?ref=$BASE_SHA" -H 'Accept: application/vnd.github.raw' > "$f" 2>/dev/null \
    && [ -s "$f" ] || { rm -f "$f"; continue; }
  printf '%s\t%s\n' "$node" "$f" >> "$DIR/.nodes.tsv"; i=$((i + 1))
done < <(python3 "$HERE/context-nodes.py" "$DIR/files.txt" "$DIR/.tree.txt")
ASM="$(python3 "$HERE/context-assemble.py" "$DIR/.nodes.tsv" "$DIR/context-layer.md" "$BASE_SHA")" \
  || { : > "$DIR/context-layer.md"; ASM=$'CONTEXT_NODES=0\nCONTEXT_NODES_EXCERPTED=0'; CONTEXT_STATUS=error; }
[ "$CONTEXT_STATUS" = ok ] && [ "$i" -eq 0 ] && CONTEXT_STATUS=none

# Review profile — repo notes + stack checklists + the risk files of this PR
PROF="$(python3 "$HERE/resolve-profile.py" "$REPO" "$DIR/files.txt" "$DIR" 2>/dev/null)" \
  || { PROF=$'PROFILE=error\nSTACKS=\nRISK_FILES=0\nCI_IGNORE=\nCI_HOLD='; : > "$DIR/profile.md"; : > "$DIR/risk-files.txt"; }
CI_IGNORE="$(echo "$PROF" | sed -n 's/^CI_IGNORE=//p')"
CI_HOLD="$(echo "$PROF" | sed -n 's/^CI_HOLD=//p')"

# Cross-repo contracts — which edges of relations.json this PR touches, then a
# sparse copy of the other side so the check is done against real code
REL="$(python3 "$HERE/resolve-relations.py" "$REPO" "$DIR/files.txt" "$DIR" 2>/dev/null)" \
  || { REL=$'RELATIONS=0\nRELATION_IDS='; : > "$DIR/relations.md"; : > "$DIR/cross.tsv"; }
CROSS="$(bash "$HERE/fetch-cross.sh" "${REPO%%/*}" "$DIR" 2>/dev/null)" || CROSS="CROSS_STAGED=0"

# Linked PRs — `owner/repo#N` or pull URLs in the body that point at another repo
python3 - "$DIR/pr.json" "$REPO" > "$DIR/.linked.txt" <<'PY'
import json, re, sys
pr, repo = json.load(open(sys.argv[1])), sys.argv[2]
owner = repo.split("/")[0]
body = pr.get("body") or ""
refs = re.findall(rf"\b{re.escape(owner)}/([\w.-]+)#(\d+)", body) + \
       re.findall(rf"github\.com/{re.escape(owner)}/([\w.-]+)/pull/(\d+)", body)
seen = []
for r, n in refs:
    if f"{owner}/{r}" != repo and (r, n) not in seen:
        seen.append((r, n))
print("\n".join(f"{owner}/{r} {n}" for r, n in seen[:5]))
PY
: > "$DIR/linked-prs.md"
while read -r lrepo ln; do
  [ -n "$lrepo" ] || continue
  gh api "repos/$lrepo/pulls/$ln" \
    --jq '"- \(.base.repo.full_name)#\(.number) — \(.title) — **\(if .merged then "merged" elif .state == "closed" then "closed" elif .draft then "draft" else "open" end)** (base `\(.base.ref)`)"' \
    >> "$DIR/linked-prs.md" 2>/dev/null || echo "- $lrepo#$ln — could not be read" >> "$DIR/linked-prs.md"
done < "$DIR/.linked.txt"

# A profile that could not be resolved cannot say which paths need a human, so
# it counts as "unknown" and post-review.sh holds the approve.
HUMAN_FILES="$(echo "$PROF" | sed -n 's/^HUMAN_FILES=//p')"; HUMAN_FILES="${HUMAN_FILES:-unknown}"
printf 'DIFF_STATUS=%s\nDIFF_UNREAD=%s\nCONTEXT_STATUS=%s\nHUMAN_FILES=%s\nMERGE_STATE=%s\nCI_IGNORE=%s\nCI_HOLD=%s\n' \
  "$DIFF_STATUS" "$DIFF_UNREAD" "$CONTEXT_STATUS" "$HUMAN_FILES" "$MERGE_STATE" "$CI_IGNORE" "$CI_HOLD" > "$DIR/status.env"

# Prior blockers — what the bot asked for last time (recheck mode reads this)
: > "$DIR/prior-blockers.md"
if [ -n "$BOT" ]; then
  gh api "repos/$REPO/pulls/$PR/reviews?per_page=100" \
    --jq "[.[] | select(.user.login==\"$BOT\" and .state==\"CHANGES_REQUESTED\")] | last | .body // empty" \
    > "$DIR/prior-blockers.md" 2>/dev/null
fi

# Incremental diff — from the commit of the bot's previous review to the current head.
#   recheck: from the commit the block was posted on, so a push after a block
#            gets read like any other
#   delta:   from the last commit the bot read and found clean ($DELTA_BASE, set
#            by the guard), so a push is reviewed for what it changed
# REVIEW_SCOPE=delta only when that diff could be built; otherwise the whole PR
# is reviewed again.
: > "$DIR/incremental.patch"; : > "$DIR/delta-files.txt"; INCREMENTAL_STATUS=none; PREV_SHA=""
if [ "${MODE:-}" = delta ] && [[ "${DELTA_BASE:-}" =~ ^[0-9a-f]{7,40}$ ]]; then
  PREV_SHA="$DELTA_BASE"
elif [ "${MODE:-}" != delta ] && [ -s "$DIR/prior-blockers.md" ]; then
  PREV_SHA="$(grep -o 'maestro-pr-review sha=[0-9a-f]\{7,40\}' "$DIR/prior-blockers.md" | tail -1 | sed 's/.*sha=//')"
  [ -n "$PREV_SHA" ] || PREV_SHA=unknown
fi
if [ -n "$PREV_SHA" ]; then
  [ "$PREV_SHA" != unknown ] || PREV_SHA=""
  # `ahead` = the previous commit is an ancestor of the head. After a force-push
  # or rebase it is not, and the compare would be against their merge base, not
  # against what was read — so that counts as missing.
  INCREMENTAL_STATUS=missing     # force-push, unreadable compare, no marker → full re-read
  if [ -n "$PREV_SHA" ] && [ "$PREV_SHA" = "$HEAD_NOW" ]; then
    INCREMENTAL_STATUS=ok        # same commit as the block: nothing new to read
  elif [ -n "$PREV_SHA" ] && [ -n "$HEAD_NOW" ] && [ "$PREV_SHA" != "$HEAD_NOW" ] \
     && [ "$(gh api "repos/$REPO/compare/$PREV_SHA...$HEAD_NOW" --jq .status 2>/dev/null)" = ahead ] \
     && gh api "repos/$REPO/compare/$PREV_SHA...$HEAD_NOW" -H 'Accept: application/vnd.github.diff' \
          > "$DIR/.incremental.raw" 2>/dev/null \
     && python3 "$HERE/diff-fallback.py" --only "$DIR/files.txt" "$DIR/.incremental.raw" "$DIR/incremental.patch" 2>/dev/null; then
    INCREMENTAL_STATUS=ok
  else
    : > "$DIR/incremental.patch"
  fi
fi
REVIEW_SCOPE=full
if [ "${MODE:-}" = delta ] && [ "$INCREMENTAL_STATUS" = ok ]; then
  REVIEW_SCOPE=delta
  sed -n 's/^diff --git a\/.* b\/\(.*\)$/\1/p' "$DIR/incremental.patch" | sort -u > "$DIR/delta-files.txt"
  printf 'REVIEW_SCOPE=delta\nDELTA_BASE=%s\n' "$PREV_SHA" >> "$DIR/status.env"
fi
# Facts for the review footer (render-review.py)
printf 'PROFILE=%s\nRELATION_IDS=%s\n' "$(echo "$PROF" | sed -n 's/^PROFILE=//p' | head -1)" \
  "$(echo "$REL" | sed -n 's/^RELATION_IDS=//p' | head -1)" >> "$DIR/status.env"

echo "PRR_DIR=$DIR"
echo "FILES=$(wc -l < "$DIR/files.txt" | tr -d ' ')"
echo "DIFF_LINES=$(wc -l < "$DIR/diff.patch" | tr -d ' ')"
echo "DIFF_STATUS=$DIFF_STATUS"
echo "DIFF_UNREAD=$DIFF_UNREAD"
echo "MERGE_STATE=$MERGE_STATE"
echo "MERGEABLE_STATE=${MERGEABLE_STATE:-unknown}"
echo "REVIEW_REF=$REVIEW_REF"
echo "EFFECTIVE_STATUS=$EFFECTIVE_STATUS"
echo "EFFECTIVE_LINES=$(wc -l < "$DIR/effective.patch" | tr -d ' ')"
echo "CONTEXT_STATUS=$CONTEXT_STATUS"
echo "$ASM" | grep -E '^CONTEXT_NODES(_EXCERPTED)?='
echo "CONTEXT_NODES_DROPPED=$NODES_DROPPED"
echo "$PROF" | grep -E '^(PROFILE|STACKS|RISK_FILES|HUMAN_FILES)='
echo "$REL"
echo "$CROSS"
echo "LINKED_PRS=$(grep -c '^- ' "$DIR/linked-prs.md")"
echo "LINKED_ISSUES=$(grep -c '^## #' "$DIR/linked-issues.md")"
echo "HAS_PRIOR_BLOCKERS=$([ -s "$DIR/prior-blockers.md" ] && echo 1 || echo 0)"
echo "INCREMENTAL_STATUS=$INCREMENTAL_STATUS"
echo "INCREMENTAL_LINES=$(wc -l < "$DIR/incremental.patch" | tr -d ' ')"
echo "REVIEW_SCOPE=$REVIEW_SCOPE"
echo "DELTA_FILES=$(wc -l < "$DIR/delta-files.txt" | tr -d ' ')"
