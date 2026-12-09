#!/usr/bin/env bash
# merge-state.py — whether a PR merges into its base, and which commit shows the result.
set -uo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
T="$(mktemp -d)"
kv() { echo "$1" | sed -n "s/^$2=//p"; }
HEAD=1111111111111111111111111111111111111111
TIP=2222222222222222222222222222222222222222
OLD=3333333333333333333333333333333333333333
MERGE=4444444444444444444444444444444444444444
pr() { echo "$1" > "$T/pr.json"; }
commit() { echo "$1" > "$T/commit.json"; }
gate() { python3 "$SCRIPTS/merge-state.py" "$T/pr.json"; }
stage() { python3 "$SCRIPTS/merge-state.py" "$T/pr.json" "$HEAD" "$TIP" "$T/commit.json"; }

# carespace-admin#1562 at ready_for_review: what the webhook payload carried
pr '{"state":"open","mergeable":false,"mergeable_state":"dirty","merge_commit_sha":null,"base":{"ref":"master"}}'
OUT="$(gate)"
[ "$(kv "$OUT" MERGE_STATE)" = conflict ] || fail "dirty → conflict (got: $OUT)"; pass "mergeable=false → conflict"
[ "$(kv "$OUT" MERGEABLE_STATE)" = dirty ] && [ "$(kv "$OUT" BASE_REF)" = master ] || fail "state and base ref (got: $OUT)"; pass "reports mergeable_state and base ref"
OUT="$(stage)"
[ "$(kv "$OUT" MERGE_STATE)" = conflict ] && [ "$(kv "$OUT" REVIEW_REF)" = "$HEAD" ] || fail "conflict reads at head (got: $OUT)"; pass "conflict → files read at head"

pr '{"state":"open","mergeable":null,"mergeable_state":"unknown"}'
[ "$(kv "$(gate)" MERGE_STATE)" = unknown ] || fail "null → unknown"; pass "mergeable=null → unknown"
pr 'not json'
[ "$(kv "$(gate)" MERGE_STATE)" = unknown ] || fail "unreadable → unknown"; pass "unreadable PR → unknown (fails closed)"
[ "$(kv "$(python3 "$SCRIPTS/merge-state.py" "$T/nope.json")" MERGE_STATE)" = unknown ] || fail "missing file → unknown"; pass "missing PR file → unknown"
pr '{"state":"closed","merged":true,"mergeable":null,"merge_commit_sha":"'$MERGE'"}'
[ "$(kv "$(gate)" MERGE_STATE)" = closed ] || fail "merged PR → closed"; pass "merged PR → closed"

pr '{"state":"open","mergeable":true,"mergeable_state":"clean","merge_commit_sha":"'$MERGE'","base":{"ref":"master"}}'
[ "$(kv "$(gate)" MERGE_STATE)" = mergeable ] || fail "gate: true → mergeable"; pass "gate: mergeable=true → mergeable"
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$TIP'"},{"sha":"'$HEAD'"}]}'
OUT="$(stage)"
[ "$(kv "$OUT" MERGE_STATE)" = clean ] && [ "$(kv "$OUT" REVIEW_REF)" = $MERGE ] && [ "$(kv "$OUT" MERGE_COMMIT)" = $MERGE ] || fail "clean merge (got: $OUT)"; pass "test merge of [base tip, head] → clean, read at the merge"
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$OLD'"},{"sha":"'$HEAD'"}]}'
OUT="$(stage)"
[ "$(kv "$OUT" MERGE_STATE)" = stale ] && [ "$(kv "$OUT" REVIEW_REF)" = $HEAD ] || fail "older base → stale (got: $OUT)"; pass "test merge built on an older base → stale, read at head"
[ -z "$(kv "$OUT" MERGE_COMMIT)" ] || fail "stale must not name a merge commit"; pass "stale names no merge commit"
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$TIP'"},{"sha":"'$OLD'"}]}'
[ "$(kv "$(stage)" MERGE_STATE)" = stale ] || fail "older head → stale"; pass "test merge of an older head → stale"
commit '{"sha":"'$OLD'","parents":[{"sha":"'$TIP'"},{"sha":"'$HEAD'"}]}'
[ "$(kv "$(stage)" MERGE_STATE)" = stale ] || fail "other commit → stale"; pass "commit is not the PR's merge commit → stale"
rm -f "$T/commit.json"
[ "$(kv "$(stage)" MERGE_STATE)" = stale ] || fail "unreadable commit → stale"; pass "unreadable merge commit → stale"
pr '{"state":"open","mergeable":true,"merge_commit_sha":null}'
commit '{"sha":"","parents":[]}'
[ "$(kv "$(stage)" MERGE_STATE)" = stale ] || fail "no merge sha → stale"; pass "mergeable without a merge commit → stale"
pr '{"state":"open","mergeable":false,"base":{"ref":"ma`ster$(id)"}}'
[ "$(kv "$(gate)" BASE_REF)" = 'masterid' ] || fail "base ref is sanitised (got: $(kv "$(gate)" BASE_REF))"; pass "base ref keeps only safe characters"

# ── fetch-context.sh: the review reads the PR as it would land on the base today ──
G="$T/gh"; mkdir -p "$G"
cat > "$G/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
path=""; for a in "$@"; do case "$a" in repos/*) path="$a"; break ;; esac; done
case "$1 $2" in
  "pr view") printf '{"number":7,"title":"t","body":"","author":{"login":"a"},"labels":[],"additions":1,"deletions":1,"changedFiles":1,"headRefOid":"%s","baseRefName":"master"}\n' "$STUB_HEAD_NOW"; exit 0 ;;
  "pr diff") printf 'diff --git a/x.ts b/x.ts\n--- a/x.ts\n+++ b/x.ts\n@@ -1 +1 @@\n-a\n+PR-HEAD-SIDE\n'; exit 0 ;;
  "pr checks") exit 0 ;;
  "api graphql") exit 1 ;;
esac
case "$path" in
  repos/o/r/pulls/7) cat "$STUB_PR_STATE" ;;
  repos/o/r/pulls/7/files*) echo '[{"filename":"x.ts","changes":2,"patch":"@@ -1 +1 @@\n-a\n+b"}]' ;;
  repos/o/r/branches/master) echo "$STUB_TIP" ;;
  repos/o/r/git/commits/*) cat "$STUB_COMMIT" ;;
  repos/o/r/compare/*)
    case "$*" in
      *vnd.github.diff*) printf 'diff --git a/x.ts b/x.ts\n--- a/x.ts\n+++ b/x.ts\n@@ -1 +1 @@\n-a\n+COMPARE %s\n' "${path#repos/o/r/compare/}" ;;
      *.files*) echo '[{"filename":"x.ts","changes":2,"patch":"@@ -1 +1 @@\n-a\n+b"}]' ;;
      *) echo '{}' ;;
    esac ;;
  *) echo '[]' ;;
esac
exit 0
SH
chmod +x "$G/gh"
fc() {  # fc <pr-state json> [extra env...] — runs fetch-context.sh against the stub
  echo "$1" > "$T/state.json"; shift; : > "$T/gh.log"
  env PATH="$G:$PATH" STUB_LOG="$T/gh.log" STUB_PR_STATE="$T/state.json" STUB_TIP="$TIP" STUB_COMMIT="$T/commit.json" \
      STUB_HEAD_NOW="${STUB_HEAD_NOW:-$HEAD}" PRR_DIR="$T/run" PRR_MERGE_WAIT=0 HEAD_SHA="$HEAD" "$@" \
      bash "$SCRIPTS/fetch-context.sh" o/r 7 "$OLD" "" 2>&1
}
OPEN_OK='{"state":"open","mergeable":true,"mergeable_state":"clean","merge_commit_sha":"'$MERGE'","base":{"ref":"master"}}'
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$TIP'"},{"sha":"'$HEAD'"}]}'
OUT="$(fc "$OPEN_OK")"
[ "$(kv "$OUT" MERGE_STATE)" = clean ] || fail "fetch-context: clean merge (got: $OUT)"; pass "fetch-context: mergeable PR → MERGE_STATE=clean"
[ "$(cat "$T/run/review-ref.txt")" = $MERGE ] || fail "review-ref is the test merge"; pass "files are read at the test merge"
grep -q "COMPARE $TIP...$MERGE" "$T/run/effective.patch" || fail "effective.patch is base tip → merge"; pass "effective.patch = current base tip → test merge"
[ "$(kv "$OUT" EFFECTIVE_STATUS)" = ok ] || fail "effective status ok"; pass "EFFECTIVE_STATUS=ok"
grep -q PR-HEAD-SIDE "$T/run/diff.patch" || fail "diff.patch stays the PR diff"; pass "diff.patch stays the PR's own diff (inline comments anchor there)"
grep -q '^MERGE_STATE=clean$' "$T/run/status.env" || fail "status.env MERGE_STATE"; pass "status.env carries MERGE_STATE"
OUT="$(fc '{"state":"open","mergeable":false,"mergeable_state":"dirty","merge_commit_sha":null,"base":{"ref":"master"}}')"
[ "$(kv "$OUT" MERGE_STATE)" = conflict ] && [ "$(cat "$T/run/review-ref.txt")" = $HEAD ] || fail "dirty → conflict at head (got: $OUT)"; pass "fetch-context: dirty PR → conflict, read at head"
[ ! -s "$T/run/effective.patch" ] || fail "no effective diff for a conflict"; pass "no effective diff for a conflicting PR"
grep -q 'branches/master' "$T/gh.log" && fail "a conflicting PR needs no base tip lookup"; pass "no merge lookups for a conflict"
OUT="$(fc '{"state":"open","mergeable":null,"mergeable_state":"unknown","base":{"ref":"master"}}')"
[ "$(kv "$OUT" MERGE_STATE)" = unknown ] && [ "$(cat "$T/run/review-ref.txt")" = $HEAD ] || fail "null → unknown (got: $OUT)"; pass "fetch-context: mergeable still null → unknown, read at head"
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$OLD'"},{"sha":"'$HEAD'"}]}'
OUT="$(fc "$OPEN_OK")"
[ "$(kv "$OUT" MERGE_STATE)" = stale ] && [ "$(cat "$T/run/review-ref.txt")" = $HEAD ] || fail "old merge → stale (got: $OUT)"; pass "fetch-context: test merge on an older base → stale, read at head"
commit '{"sha":"'$MERGE'","parents":[{"sha":"'$TIP'"},{"sha":"'$HEAD'"}]}'
OUT="$(STUB_HEAD_NOW=$OLD fc "$OPEN_OK")"
[ "$(kv "$OUT" HEAD_MOVED)" = 1 ] || fail "head moved still stands down (got: $OUT)"; pass "head moved still stands down"
# eval pin: the live PR moved on; files and diff come from merge base → HEAD_SHA
OUT="$(STUB_HEAD_NOW=$OLD fc '{"state":"open","mergeable":false,"mergeable_state":"dirty","base":{"ref":"master"}}' PRR_PIN_MERGE_BASE=$TIP)"
[ -z "$(kv "$OUT" HEAD_MOVED)" ] || fail "pinned case ignores the live head (got: $OUT)"; pass "pinned eval: live head ignored"
grep -q "COMPARE $TIP...$HEAD" "$T/run/diff.patch" || fail "pinned diff is merge base → HEAD_SHA"; pass "pinned eval: diff = merge base → HEAD_SHA"
grep -q "compare/$TIP...$HEAD --jq .files" "$T/gh.log" || fail "pinned files from compare"; pass "pinned eval: files from compare"
grep -q 'pr diff' "$T/gh.log" && fail "pinned eval must not read the live diff"; pass "pinned eval never reads the live PR diff"
[ "$(kv "$OUT" MERGE_STATE)" = conflict ] || fail "pinned eval reads the recorded merge state (got: $OUT)"; pass "pinned eval: recorded merge state"
OUT="$(fc "$OPEN_OK" PRR_PIN_MERGE_BASE=abc)"; echo "$OUT" | grep -q '^ERROR=PRR_PIN_MERGE_BASE' || fail "bad pin refused"; pass "a malformed pin is refused"
echo "ALL PASS"
