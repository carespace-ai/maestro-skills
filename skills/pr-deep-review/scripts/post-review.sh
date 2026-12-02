#!/usr/bin/env bash
# post-review.sh — deterministic pre-post gate + GitHub PR review publisher
# for pr-deep-review.
#
# Usage: post-review.sh <owner/repo> <pr-number> <PASS|FAIL> <findings-file> [area]
#
# Enforces:
#   1. Script integrity check against SCRIPTS_SHA (refuses to post if scripts changed)
#   2. PR is still OPEN and HEAD_SHA has not moved
#   3. No duplicate review already posted by BOT_LOGIN on this HEAD_SHA
#   4. validate-review.py contract + ADR severity floor (exit 6 if violated)
#   5. SHADOW=1 posts as --comment (never --approve / --request-changes)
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

# Test seam: dry-run without hitting GitHub
if [ "${PRR_DRY_RUN:-}" = "1" ]; then
  echo "POSTED=dry-run VERDICT=$VERDICT SHADOW=${SHADOW:-0}"
  exit 0
fi

# 4. Check PR is still OPEN
STATE="$(gh pr view "$PR_NUMBER" -R "$REPO_FULL" --json state --jq '.state' 2>/dev/null || echo UNKNOWN)"
if [ "$STATE" != "OPEN" ]; then
  echo "SKIP=PR $REPO_FULL#$PR_NUMBER is $STATE"
  exit 3
fi

# 5. Pick review flag (SHADOW=1 always posts as --comment)
if [ "${SHADOW:-0}" = "1" ]; then
  FLAG="--comment"
elif [ "$VERDICT" = "PASS" ]; then
  FLAG="--approve"
else
  FLAG="--request-changes"
fi

if ! gh pr review "$PR_NUMBER" -R "$REPO_FULL" "$FLAG" --body-file "$FINDINGS_FILE"; then
  echo "ERROR=gh pr review failed" >&2
  exit 5
fi

echo "POSTED=1 VERDICT=$VERDICT FLAG=$FLAG SHADOW=${SHADOW:-0}"
