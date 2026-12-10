#!/usr/bin/env python3
"""ci-state.py — summarise CI for one commit from GitHub's check data.

Usage: ci-state.py <ci.json>

  ci.json  {"check_runs": [...], "statuses": [...]}
           check_runs = `GET /repos/R/commits/SHA/check-runs` .check_runs
           statuses   = `GET /repos/R/commits/SHA/status`     .statuses

Prints:
  CI_STATE=success|failure|held|pending|none
  CI_FAILED=<comma-separated names>     (failure)
  CI_HELD=<comma-separated names>       (held)
  CI_PENDING=<comma-separated names>    (held, pending)

A check whose name matches the regex in PRR_CI_IGNORE is left out entirely
(preview deploys, flaky advisory jobs). Skipped / neutral / cancelled runs are
neither a failure nor pending: a cancelled run was superseded, not red.

PRR_CI_HOLD is a JSON list of check-run names (the repo profile's
`ci_hold_while_running`): while a check run with one of those exact names has
not completed, the state is `held`, not `pending`, and post-review.sh holds the
approve at once instead of waiting. A failure elsewhere still wins. Once it
completes it counts like any other check.
"""
import json
import os
import re
import sys

FAILED = {"failure", "timed_out", "startup_failure", "action_required"}


def summarise(data, ignore=None, hold=()):
    failed, pending, held, passed = [], [], [], 0
    skip = re.compile(ignore, re.I) if ignore else None
    hold = set(hold or ())

    def keep(name):
        return not (skip and skip.search(name))

    for r in data.get("check_runs") or []:
        name = r.get("name") or "?"
        if not keep(name):
            continue
        if r.get("status") != "completed":
            pending.append(name)
            if name in hold:
                held.append(name)
        elif r.get("conclusion") in FAILED:
            failed.append(name)
        elif r.get("conclusion") == "success":
            passed += 1
    for s in data.get("statuses") or []:
        name = s.get("context") or "?"
        if not keep(name):
            continue
        state = s.get("state")
        if state in ("failure", "error"):
            failed.append(name)
        elif state == "pending":
            pending.append(name)
        elif state == "success":
            passed += 1

    def uniq(xs):
        return sorted(set(xs))

    if failed:
        return "failure", uniq(failed), [], uniq(pending)
    if held:
        return "held", [], uniq(held), uniq(pending)
    if pending:
        return "pending", [], [], uniq(pending)
    return ("success" if passed else "none"), [], [], []


def hold_names(raw):
    """PRR_CI_HOLD → the names; empty or unreadable means no hold."""
    try:
        names = json.loads(raw) if raw else []
    except ValueError:
        return []
    return [n for n in names if isinstance(n, str) and n] if isinstance(names, list) else []


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    with open(sys.argv[1]) as fh:
        state, failed, held, pending = summarise(json.load(fh), os.environ.get("PRR_CI_IGNORE"),
                                                 hold_names(os.environ.get("PRR_CI_HOLD", "")))
    print(f"CI_STATE={state}")
    if failed:
        print("CI_FAILED=" + ", ".join(failed))
    if held:
        print("CI_HELD=" + ", ".join(held))
    if pending:
        print("CI_PENDING=" + ", ".join(pending))
