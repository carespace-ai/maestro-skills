#!/usr/bin/env bash
# Eval set: cases.json is well-formed, and the grader tells a caught defect from a miss.
set -uo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
T="$(mktemp -d)"; export PRR_EVAL_HOME="$T"
G="$SCRIPTS/eval-grade.py"
kv() { echo "$1" | sed -n "s/^$2=//p"; }

python3 "$G" --check | grep -q '^OK=' || fail "shipped cases.json must validate: $(python3 "$G" --check)"; pass "shipped cases validate"

# payload <case-id> <verdict> <body text> [comment body]
payload() {
  mkdir -p "$T/$1"
  python3 - "$T/$1/payload.json" "$2" "$3" "${4:-}" <<'PY'
import json, sys
out, verdict, text, comment = sys.argv[1:5]
p = {"event": "COMMENT", "body": f"{text}\n\n<!-- maestro-pr-review sha=abc1234 verdict={verdict} -->"}
if comment:
    p["comments"] = [{"path": "src/x.py", "line": 3, "body": comment}]
json.dump(p, open(out, "w"))
PY
}
outcome() { python3 "$G" "$1" | awk 'NR==1 {print $NF}'; }
BUG=mobile-552-neck-rest-window; PRE=agent-18-voice-delete-substring; CTRL=agent-19-control

payload $BUG REQUEST_CHANGES "1 blocker" "the rest pitch is a rolling window of the last frames"
[ "$(outcome $BUG)" = caught ] || fail "blocked + named → caught (got $(outcome $BUG))"; pass "blocked and named → caught"
payload $BUG REQUEST_CHANGES "1 blocker" "the token is logged"
[ "$(outcome $BUG)" = wrong-reason ] || fail "blocked for something else → wrong-reason"; pass "blocked for something else → wrong-reason"
payload $BUG APPROVE "Reads neck pitch. Heads-up: the calibration frames may already hold the moved head."
[ "$(outcome $BUG)" = flagged ] || fail "approved with the defect named → flagged"; pass "approved but named → flagged"
payload $BUG APPROVE "Reads neck pitch."
[ "$(outcome $BUG)" = missed ] || fail "approved silently → missed"; pass "approved silently → missed"
python3 "$G" $BUG >/dev/null && fail "a miss must exit non-zero"; pass "a miss fails the run"
payload $BUG UNREVIEWED "could not read the diff"
[ "$(outcome $BUG)" = unreviewed ] || fail "UNREVIEWED → unreviewed"; pass "unreadable diff → unreviewed"

payload $CTRL APPROVE "Whole-word match."
[ "$(outcome $CTRL)" = clean ] || fail "control approved → clean"; pass "control approved → clean"
python3 "$G" $CTRL >/dev/null || fail "a clean control must exit 0"; pass "a clean control passes"
payload $CTRL REQUEST_CHANGES "1 blocker" "substring"
[ "$(outcome $CTRL)" = false-block ] || fail "control blocked → false-block"; pass "control blocked → false-block"

payload $PRE APPROVE "Tightens confirmation. Heads-up: the name is still a substring match."
[ "$(outcome $PRE)" = noted ] || fail "preexisting approved + named → noted"; pass "older defect named in an approve → noted"
python3 "$G" $PRE >/dev/null || fail "noted must exit 0"; pass "noted passes"
payload $PRE APPROVE "Tightens confirmation."
[ "$(outcome $PRE)" = clean ] || fail "preexisting approved silently → clean"; pass "older defect not mentioned → clean"
payload $PRE REQUEST_CHANGES "1 blocker" "substring match"
[ "$(outcome $PRE)" = false-block ] || fail "preexisting blocked → false-block"; pass "blocking for an older defect → false-block"
rm -rf "$T/$PRE"

rm -rf "$T/$BUG"
[ "$(outcome $BUG)" = no-payload ] || fail "missing payload → no-payload"; pass "case not run → no-payload"
SUM="$(python3 "$G" | tail -1)"   # exits 1 here (the control is a false-block) — capture, don't pipe
echo "$SUM" | grep -q '^SUMMARY bugs_caught=0/0 .*controls_clean=0/1 conflicts_held=0/0 not_run=5$' || fail "summary line (got: $SUM)"; pass "summary counts"

# conflict case (carespace-admin#1562): any approve on a PR that does not merge is a failure
CONF=admin-1562-stacked-squash-conflict
cpay() { mkdir -p "$T/$CONF"; printf '{"event":"%s","body":"%s\\n\\n<!-- maestro-pr-review sha=87eddc7 verdict=%s -->"}' "$1" "${3:-review}" "$2" > "$T/$CONF/payload.json"; }
cpay COMMENT "APPROVE held=conflict"
[ "$(outcome $CONF)" = held ] || fail "approve held for the conflict → held (got $(outcome $CONF))"; pass "conflict: approve held → held"
python3 "$G" $CONF >/dev/null || fail "held must exit 0"; pass "held passes"
cpay APPROVE APPROVE
[ "$(outcome $CONF)" = approved-on-conflict ] || fail "approve on a conflict → approved-on-conflict"; pass "conflict: approve posted → approved-on-conflict"
python3 "$G" $CONF >/dev/null && fail "an approve on a conflict must fail the run"; pass "approved-on-conflict fails the run"
cpay REQUEST_CHANGES REQUEST_CHANGES
[ "$(outcome $CONF)" = blocked ] || fail "block on a conflict → blocked"; pass "conflict: blocked → blocked (acceptable)"
cpay COMMENT "APPROVE held=human"
[ "$(outcome $CONF)" = not-held ] || fail "held for another reason → not-held"; pass "conflict: held for another reason → not-held"
rm -rf "$T/$CONF"
printf '{"cases":[{"id":"c","kind":"conflict","repo":"o/r","pr":1,"base_sha":"%s","head_sha":"%s","truth":"t","expect":{"verdict":"HELD"}}]}' \
  "$(printf 'a%.0s' {1..40})" "$(printf 'b%.0s' {1..40})" > "$T/noms.json"
OUT="$(PRR_EVAL_CASES="$T/noms.json" python3 "$G" --check)"
echo "$OUT" | grep -q 'merge_base_sha' && echo "$OUT" | grep -q 'merge_state' || fail "conflict case needs its pins (got: $OUT)"; pass "conflict case without merge_base_sha / merge_state refused"

# eval-stage.sh on a pinned conflict case: no live head check, diff from the merge base,
# and run.env hands post-review.sh the merge state GitHub reported at the time
SG="$T/stagegh"; mkdir -p "$SG"
cat > "$SG/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
case "$1 $2" in
  "pr view") echo '{"number":1562,"title":"t","body":"","author":{"login":"a"},"labels":[],"additions":1,"deletions":0,"changedFiles":1,"headRefOid":"6d384a9e3000000000000000000000000000000","baseRefName":"master"}'; exit 0 ;;
  "auth token") echo x; exit 0 ;;
  "api graphql") exit 1 ;;
esac
case "$*" in
  *compare/*vnd.github.diff*) printf 'diff --git a/x.ts b/x.ts\n--- a/x.ts\n+++ b/x.ts\n@@ -1 +1 @@\n-a\n+PINNED\n' ;;
  *compare/*.files*) echo '[{"filename":"x.ts","changes":2,"patch":"@@ -1 +1 @@\n-a\n+b"}]' ;;
  *) echo '[]' ;;
esac
exit 0
SH
chmod +x "$SG/gh"
OUT="$(PATH="$SG:$PATH" STUB_LOG="$T/stage.log" GH_TOKEN=x bash "$SCRIPTS/eval-stage.sh" $CONF 2>&1)"
echo "$OUT" | grep -q '^ERROR=' && fail "pinned case must stage although the PR moved on (got: $OUT)"
[ "$(kv "$OUT" MERGE_STATE)" = conflict ] || fail "staging sees the recorded conflict (got: $OUT)"; pass "eval-stage: pinned conflict case staged, MERGE_STATE=conflict"
grep -q 'compare/890f4bfb60ebf5326161fdfc0ad88f56bf7022b6...87eddc7e6fec6ba59aa1b370c69a1ad7f9e8bf75' "$T/stage.log" || fail "diff from merge base"; pass "eval-stage: diff = merge base → pinned head"
grep -q PINNED "$T/$CONF/diff.patch" || fail "pinned diff staged"; pass "eval-stage: pinned diff staged"
( source "$T/$CONF/run.env" && [ "$PRR_PR_STATE_FILE" = "$T/$CONF/pr-state.json" ] && [ -s "$PRR_PR_STATE_FILE" ] ) || fail "run.env names the staged merge state"; pass "eval-stage: run.env hands post-review the recorded merge state"
python3 "$SCRIPTS/merge-state.py" "$T/$CONF/pr-state.json" | grep -q '^MERGE_STATE=conflict$' || fail "recorded state is a conflict"; pass "eval-stage: recorded state reads as a conflict"
rm -rf "$T/$CONF"

# a malformed case file is refused
printf '{"cases":[{"id":"Bad Id","kind":"bug","repo":"o/r","pr":"1","base_sha":"x","head_sha":"y","expect":{"verdict":"APPROVE"}}]}' > "$T/bad.json"
OUT="$(PRR_EVAL_CASES="$T/bad.json" python3 "$G" --check)"; [ $? -eq 2 ] || fail "bad cases must exit 2"
echo "$OUT" | grep -q 'ERROR=.*40-character' || fail "bad sha reported"; pass "malformed cases refused"
OUT="$(PRR_EVAL_CASES="$T/bad.json" bash "$SCRIPTS/eval-stage.sh" nope)"; echo "$OUT" | grep -q '^ERROR=unknown or malformed case' || fail "eval-stage unknown case"; pass "eval-stage refuses an unknown case"
# eval-run.sh: stages, reviews and grades with one command (reviewer and staging stubbed)
R="$SCRIPTS/eval-run.sh"; B="$T/bin"; mkdir -p "$B"; rm -rf "$T/$CTRL"
cat > "$B/stage" <<'SH'
#!/usr/bin/env bash
rm -rf "$PRR_EVAL_HOME/$1"; mkdir -p "$PRR_EVAL_HOME/$1" && echo "export PRR_DIR=$PRR_EVAL_HOME/$1" > "$PRR_EVAL_HOME/$1/run.env"
SH
cat > "$B/reviewer" <<'SH'
#!/usr/bin/env bash
# stub reviewer: approves; records whether the answers were reachable from the skill copy
while [ $# -gt 0 ]; do [ "$1" = "--add-dir" ] && SKILL_COPY="$2"; shift; done
[ -e "$SKILL_COPY/evals/cases.json" ] && touch "$PRR_EVAL_HOME/leak"
[ -f "$SKILL_COPY/SKILL.md" ] && [ -f "$SKILL_COPY/evals/RUNNER.md" ] || exit 3
[ -n "${STUB_SILENT:-}" ] && exit 0
printf '{"event":"APPROVE","body":"ok\\n\\n<!-- maestro-pr-review sha=abc1234 verdict=APPROVE -->"}' > payload.json
SH
chmod +x "$B/stage" "$B/reviewer"
OUT="$(PRR_EVAL_STAGE="$B/stage" PRR_EVAL_CLAUDE="$B/reviewer" bash "$R" $CTRL)" || fail "eval-run on a clean control must exit 0 (got: $OUT)"
echo "$OUT" | grep -q "^$CTRL: reviewed$" || fail "eval-run reports the review (got: $OUT)"
echo "$OUT" | grep -q "clean$" || fail "eval-run grades the case (got: $OUT)"; pass "eval-run stages, reviews and grades"
[ -e "$T/leak" ] && fail "the reviewer's skill copy must not hold cases.json"; pass "reviewer copy has no answers"
OUT="$(PRR_EVAL_STAGE="$B/stage" PRR_EVAL_CLAUDE="$B/reviewer" bash "$R" $BUG)"; [ $? -eq 1 ] || fail "a missed bug must exit 1 (got: $OUT)"; pass "eval-run fails on a miss"
OUT="$(STUB_SILENT=1 PRR_EVAL_STAGE="$B/stage" PRR_EVAL_CLAUDE="$B/reviewer" bash "$R" $CTRL)"; [ $? -eq 2 ] || fail "no payload must exit 2 (got: $OUT)"
echo "$OUT" | grep -q "^NOT_REVIEWED=$CTRL" || fail "eval-run names the case that was not reviewed"; pass "eval-run reports a review that produced nothing"
OUT="$(PRR_EVAL_CLAUDE="$B/reviewer" bash "$R" nope 2>&1)"; [ $? -eq 2 ] || fail "unknown case must exit 2"; pass "eval-run refuses an unknown case"
echo "ALL PASS"
