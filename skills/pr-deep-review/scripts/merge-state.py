#!/usr/bin/env python3
"""merge-state.py — does this PR merge into its base, and which commit shows the result?

Usage: merge-state.py <pr.json> [<head-sha> <base-tip-sha> <merge-commit.json>]

  pr.json            GET repos/R/pulls/N (state, mergeable, mergeable_state,
                     merge_commit_sha, head, base)
  head-sha           the commit this run reviews (HEAD_SHA)
  base-tip-sha       GET repos/R/branches/<base ref> .commit.sha — the base as it is
                     now. The PR's own base.sha can lag behind it, so it is not used.
  merge-commit.json  GET repos/R/git/commits/<merge_commit_sha>

Prints KEY=VALUE lines:
  MERGEABLE=true|false|null
  MERGEABLE_STATE=<GitHub's value, or unknown>
  BASE_REF=<base branch name>
  MERGE_STATE=
    conflict   mergeable=false: the PR does not merge into its base (dirty)
    unknown    mergeable=null: GitHub has not computed it yet. It does so lazily,
               on the first read after the base or the head moves, so the caller
               reads the PR again before deciding.
    closed     the PR is closed or merged: there is no merge to look at
    mergeable  mergeable=true (only <pr.json> given — the approve gate)
    clean      mergeable=true and GitHub's test merge (refs/pull/N/merge) is exactly
               [base tip, head]: MERGE_COMMIT is the PR as it would land today
    stale      mergeable=true, but the test merge is missing or was built from an
               older base or head
  MERGE_COMMIT=<sha>   only when clean
  REVIEW_REF=<sha>     the commit to read files at: MERGE_COMMIT when clean, else head-sha

An unreadable pr.json counts as unknown, so a caller that holds on unknown fails closed.
"""
import json
import re
import sys

SHA = re.compile(r"[0-9a-f]{40}")


def load(path):
    try:
        with open(path) as fh:
            doc = json.load(fh)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def decide(pr, head="", base_tip="", merge_commit=None):
    """Return the KEY=VALUE pairs as an ordered list of tuples."""
    mergeable = pr.get("mergeable")
    out = [
        ("MERGEABLE", {True: "true", False: "false"}.get(mergeable, "null")),
        ("MERGEABLE_STATE", re.sub(r"[^a-z_]", "", str(pr.get("mergeable_state") or "unknown").lower()) or "unknown"),
        ("BASE_REF", re.sub(r"[^A-Za-z0-9._/-]", "", str((pr.get("base") or {}).get("ref") or ""))),
    ]
    if not pr:
        state = "unknown"
    elif pr.get("state") == "closed" or pr.get("merged"):
        state = "closed"
    elif mergeable is False:
        state = "conflict"
    elif mergeable is not True:
        state = "unknown"
    elif merge_commit is None:
        state = "mergeable"
    else:
        sha = str(pr.get("merge_commit_sha") or "")
        parents = [str((p or {}).get("sha") or "") for p in (merge_commit.get("parents") or [])]
        ok = (SHA.fullmatch(sha) and SHA.fullmatch(head or "") and SHA.fullmatch(base_tip or "")
              and str(merge_commit.get("sha") or "") == sha and parents == [base_tip, head])
        state = "clean" if ok else "stale"
        if ok:
            out.append(("MERGE_COMMIT", sha))
    out.insert(3, ("MERGE_STATE", state))
    if head or state == "clean":
        out.append(("REVIEW_REF", dict(out).get("MERGE_COMMIT") or head))
    return out


if __name__ == "__main__":
    if len(sys.argv) not in (2, 5):
        sys.exit(__doc__)
    pr = load(sys.argv[1])
    if len(sys.argv) == 5:
        pairs = decide(pr, sys.argv[2], sys.argv[3], load(sys.argv[4]))
    else:
        pairs = decide(pr)
    print("\n".join(f"{k}={v}" for k, v in pairs))
