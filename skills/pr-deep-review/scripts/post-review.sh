#!/usr/bin/env bash
# post-review.sh — deterministic pre-post gate + GitHub PR review publisher
# for pr-deep-review.
#
# Usage: post-review.sh <owner/repo> <pr-number> <PASS|FAIL> <findings-file> [area]
# Reads HEAD_SHA, BOT_LOGIN, ACTION and PRR_DIR from the run env (source "<RUN_ENV>").
#
# Enforces, in order:
#   1. Script integrity check against SCRIPTS_SHA (exit 7 if scripts changed)
#   2. validate-review.py contract + ADR severity floor (exit 6 if violated)
#   3. The body's `## VERDICT:` matches the CLI verdict (exit 6)
#   4. PR is still OPEN (exit 3)
#   5. HEAD_SHA is still the PR head → else REVIEW_SKIPPED=head-moved, exit 0
#   6. No review by BOT_LOGIN on HEAD_SHA yet (duplicate delivery) → else
#      REVIEW_SKIPPED=duplicate, exit 0. A `/maestro review` (ACTION=rereview)
#      re-reviews the same head on purpose and skips this check.
#   7. Merge gate for PASS: the PR must merge into its base as the base is now.
#      GitHub's `mergeable` is read right before posting: false (conflicts,
#      `dirty`) → posted as COMMENT, APPROVE_HELD=conflict; still null after
#      PRR_MERGE_WAIT seconds (default 60; GitHub computes it lazily) → COMMENT,
#      APPROVE_HELD=mergeable-unknown. The PR diff is three-dot (merge base →
#      head): clean against an old base says nothing about the base today.
#      carespace-admin#1562 was approved on 2026-12-09 while dirty.
#   8. SHADOW=1 posts as COMMENT (never APPROVE / REQUEST_CHANGES)
#
# The review is posted with `commit_id` = HEAD_SHA, so it lands on the commit that
# was read even if a push races the post. The payload is kept in
# $PRR_DIR/review-payload.json.
#
# Test seams: PRR_DRY_RUN=1 posts nothing. Steps 4–7 run in a dry run only when
# PRR_PR_STATE_FILE (a `GET pulls/N` JSON) is set; PRR_REVIEWS_FILE replaces the
# reviews list.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_auth.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPO_FULL="${1:?usage: post-review.sh <owner/repo> <pr-number> <PASS|FAIL> <findings-file> [area]}"
PR_NUMBER="${2:?missing pr-number}"
VERDICT="${3:?missing verdict (PASS|FAIL)}"
FINDINGS_FILE="${4:?missing findings-file}"
EXPECTED_AREA="${5:-${REVIEW_AREA:-}}"

case "$VERDICT" in
  PASS|FAIL) ;;
  *) echo "ERROR=verdict must be PASS or FAIL (got: $VERDICT)" >&2; exit 4 ;;
esac

if [ ! -f "$FINDINGS_FILE" ]; then
  echo "ERROR=findings file not found: $FINDINGS_FILE" >&2
  exit 2
fi

# 1. Script integrity check
if [ -n "${SCRIPTS_SHA:-}" ]; then
  NOW_SHA="$(python3 "$SCRIPT_DIR/_fingerprint.py" 2>/dev/null || true)"
  if [ "$NOW_SHA" != "$SCRIPTS_SHA" ]; then
    echo "ERROR=skill scripts changed during run — refusing to post" >&2
    exit 7
  fi
fi

# 2. Validate review body contract + ADR severity floor
VALIDATOR="$SCRIPT_DIR/validate-review.py"
VALIDATOR_ARGS=()
if [ -n "$EXPECTED_AREA" ]; then
  VALIDATOR_ARGS+=(--area "$EXPECTED_AREA")
else
  VALIDATOR_ARGS+=(--universal)
fi

ADR_FILES=""
if [ -n "${PRR_DIR:-}" ] && [ -f "$PRR_DIR/adr-files.txt" ]; then
  ADR_FILES="$(cat "$PRR_DIR/adr-files.txt")"
else
  ADR_FILES="$(bash "$SCRIPT_DIR/adr-diff-files.sh" "$REPO_FULL" "$PR_NUMBER" 2>/dev/null || true)"
fi

if [ -n "$ADR_FILES" ]; then
  while IFS= read -r adr_path; do
    [ -n "$adr_path" ] && VALIDATOR_ARGS+=(--adr-file "$adr_path")
  done <<< "$ADR_FILES"
fi

if ! python3 "$VALIDATOR" "$FINDINGS_FILE" "${VALIDATOR_ARGS[@]}"; then
  echo "ERROR=review body violates output contract — fix findings.md and retry post-review.sh" >&2
  exit 6
fi

# 3. Verify body verdict matches CLI verdict argument
BODY_VERDICT="$(grep -E '^## VERDICT: (PASS|FAIL)$' "$FINDINGS_FILE" | tail -n 1 | awk '{print $3}')"
if [ "$BODY_VERDICT" != "$VERDICT" ]; then
  echo "ERROR=CLI verdict ($VERDICT) does not match body verdict ($BODY_VERDICT)" >&2
  exit 6
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
LIVE=1
[ "${PRR_DRY_RUN:-}" = "1" ] && [ -z "${PRR_PR_STATE_FILE:-}" ] && LIVE=0

pr_state() {  # → $TMP/pr-state.json (empty when GitHub could not be read)
  if [ -n "${PRR_PR_STATE_FILE:-}" ]; then
    cp "$PRR_PR_STATE_FILE" "$TMP/pr-state.json" 2>/dev/null || : > "$TMP/pr-state.json"
  else
    gh api "repos/$REPO_FULL/pulls/$PR_NUMBER" > "$TMP/pr-state.json" 2>/dev/null || : > "$TMP/pr-state.json"
  fi
}
field() {  # field <state|head> — from $TMP/pr-state.json
  python3 - "$TMP/pr-state.json" "$1" <<'PY' 2>/dev/null || true
import json, sys
try:
    pr = json.load(open(sys.argv[1]))
except Exception:
    pr = {}
pr = pr if isinstance(pr, dict) else {}
print({"state": str(pr.get("state") or "").upper(),
       "head": str((pr.get("head") or {}).get("sha") or "")}[sys.argv[2]])
PY
}

HOLD=""; NOTE=""
if [ "$LIVE" = "1" ]; then
  HEAD_SHA="${HEAD_SHA:-}"
  if ! [[ "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    echo "ERROR=HEAD_SHA is not set (source the RUN_ENV first) — nothing posted" >&2
    exit 2
  fi
  pr_state

  # 4. Check PR is still OPEN
  STATE="$(field state)"
  if [ "$STATE" != "OPEN" ]; then
    echo "SKIP=PR $REPO_FULL#$PR_NUMBER is ${STATE:-UNKNOWN}"
    exit 3
  fi

  # 5. Head moved — the review would land on a commit that is no longer the PR
  HEAD_NOW="$(field head)"
  if [ "$HEAD_NOW" != "$HEAD_SHA" ]; then
    echo "REVIEW_SKIPPED=head-moved"; echo "HEAD_NOW=${HEAD_NOW:-unknown}"
    exit 0
  fi

  # 6. Duplicate delivery — another run already reviewed this head
  if [ -n "${BOT_LOGIN:-}" ] && [ "${ACTION:-}" != "rereview" ]; then
    if [ -n "${PRR_REVIEWS_FILE:-}" ]; then
      cp "$PRR_REVIEWS_FILE" "$TMP/reviews.json" 2>/dev/null || echo "[]" > "$TMP/reviews.json"
    else
      gh api --paginate "repos/$REPO_FULL/pulls/$PR_NUMBER/reviews?per_page=100" > "$TMP/reviews.json" 2>/dev/null || echo "[]" > "$TMP/reviews.json"
    fi
    DUP="$(python3 - "$TMP/reviews.json" "$BOT_LOGIN" "$HEAD_SHA" <<'PY' 2>/dev/null || true
import json, re, sys
raw, bot, sha = open(sys.argv[1]).read(), sys.argv[2].lower(), sys.argv[3]
reviews = []
for chunk in re.split(r"\]\s*\[", raw.strip()):   # --paginate concatenates arrays
    chunk = chunk if chunk.startswith("[") else "[" + chunk
    chunk = chunk if chunk.endswith("]") else chunk + "]"
    try:
        reviews += json.loads(chunk)
    except Exception:
        pass
print(1 if any((r.get("user") or {}).get("login", "").lower() == bot and r.get("commit_id") == sha
               for r in reviews if isinstance(r, dict)) else 0)
PY
)"
    if [ "$DUP" = "1" ]; then
      echo "REVIEW_SKIPPED=duplicate"
      exit 0
    fi
  fi

  # 7. Merge gate — only an approve is held; a FAIL blocks whatever the merge state
  if [ "$VERDICT" = "PASS" ]; then
    MWAIT="${PRR_MERGE_WAIT:-60}"; MWAITED=0
    while :; do
      MERGE_OUT="$(python3 "$SCRIPT_DIR/merge-state.py" "$TMP/pr-state.json" 2>/dev/null || true)"
      MERGE_STATE="$(echo "$MERGE_OUT" | sed -n 's/^MERGE_STATE=//p')"; MERGE_STATE="${MERGE_STATE:-unknown}"
      if [ "$MERGE_STATE" != "unknown" ] || [ "$MWAITED" -ge "$MWAIT" ]; then break; fi
      sleep 15; MWAITED=$((MWAITED + 15)); pr_state
    done
    MBASE="$(echo "$MERGE_OUT" | sed -n 's/^BASE_REF=//p')"; MBASE="${MBASE:-the base branch}"
    MSTATE="$(echo "$MERGE_OUT" | sed -n 's/^MERGEABLE_STATE=//p')"
    case "$MERGE_STATE" in
      conflict) HOLD="conflict"
                NOTE="> ⏸️ **Not approving — this PR has conflicts with \`${MBASE}\`** (GitHub: \`mergeable_state=${MSTATE:-dirty}\`). The review below read the PR against an older \`${MBASE}\`, not against what \`${MBASE}\` has today. Bring \`${MBASE}\` into the branch (merge, no rebase) and resolve the conflicts: the next push gets a fresh review." ;;
      unknown)  HOLD="mergeable-unknown"
                NOTE="> ⏸️ **Not approving yet — GitHub had not worked out whether this PR merges into \`${MBASE}\`** after ${MWAIT}s. The review below found no blocking issues. Comment \`/maestro review\` in a minute to try again." ;;
    esac
  fi
fi

# 8. Pick the event (SHADOW=1 always posts as COMMENT)
if [ "${SHADOW:-0}" = "1" ] || [ -n "$HOLD" ]; then
  EVENT="COMMENT"; FLAG="--comment"
elif [ "$VERDICT" = "PASS" ]; then
  EVENT="APPROVE"; FLAG="--approve"
else
  EVENT="REQUEST_CHANGES"; FLAG="--request-changes"
fi

# Body: the validated findings, with the hold note under the `## Review:` heading
python3 - "$FINDINGS_FILE" "$NOTE" "${HEAD_SHA:-}" "$EVENT" > "$TMP/payload.json" <<'PY'
import json, sys
path, note, sha, event = sys.argv[1:5]
lines = open(path).read().rstrip("\n").split("\n")
if note:
    lines[1:1] = ["", note]
payload = {"event": event, "body": "\n".join(lines) + "\n"}
if sha:
    payload["commit_id"] = sha
json.dump(payload, sys.stdout)
PY
[ -z "${PRR_DIR:-}" ] || [ ! -d "$PRR_DIR" ] || cp "$TMP/payload.json" "$PRR_DIR/review-payload.json"

if [ "${PRR_DRY_RUN:-}" = "1" ]; then
  echo "POSTED=dry-run VERDICT=$VERDICT EVENT=$EVENT SHADOW=${SHADOW:-0}"
  [ -z "$HOLD" ] || echo "APPROVE_HELD=$HOLD"
  exit 0
fi

if ! gh api "repos/$REPO_FULL/pulls/$PR_NUMBER/reviews" --method POST --input "$TMP/payload.json" > "$TMP/posted.json" 2> "$TMP/post.err"; then
  echo "ERROR=posting the review failed: $(head -c 300 "$TMP/post.err")" >&2
  exit 5
fi

echo "POSTED=1 VERDICT=$VERDICT FLAG=$FLAG EVENT=$EVENT SHADOW=${SHADOW:-0}"
[ -z "$HOLD" ] || echo "APPROVE_HELD=$HOLD"
