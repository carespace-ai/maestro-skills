#!/usr/bin/env bash
# should-run.sh — webhook guard for pr-deep-review.
# Reads the GitHub webhook payload from $CLAUDEHUB_INPUT_KWARGS (merged over
# the Maestro trigger's default inputs) and prints KEY=VALUE lines ending with
# DECISION=RUN|SKIP (+ REASON). Always exits 0; the skill acts on DECISION.
#
# Also writes all exported vars to RUN_ENV so subsequent Bash tool calls can
# `source "<RUN_ENV>"` without re-typing PR-controlled strings.
#
# Test seams (no network): PRR_BOT_LOGIN, PRR_REVIEWS_FILE, PRR_PERMISSION, PRR_PR_FILE.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/_auth.sh"
export PRR_SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

python3 - <<'PY'
import hashlib, json, os, re, shlex, subprocess, sys, urllib.request

ENV = {}

def out(**kw):
    for k, v in kw.items():
        print(f"{k}={v}")
        ENV[k] = str(v)

def finish():
    ENV["S"] = os.environ.get("PRR_SCRIPTS", "")
    try:
        ENV["SCRIPTS_SHA"] = subprocess.run(
            [sys.executable, os.path.join(ENV["S"], "_fingerprint.py")],
            capture_output=True, text=True, timeout=20).stdout.strip()
    except Exception:
        ENV["SCRIPTS_SHA"] = ""
    if ENV.get("REPO_FULL") and ENV.get("PR_NUMBER"):
        ENV["PRR_DIR"] = os.environ.get("PRR_DIR") or \
            f"/tmp/prdr-{ENV['REPO_FULL'].split('/')[-1]}-{ENV['PR_NUMBER']}"
    home = os.environ.get("PRR_HOME") or os.path.expanduser("~/.prr")
    try:
        os.makedirs(home, mode=0o700, exist_ok=True)
        key = hashlib.sha1(os.environ.get("CLAUDEHUB_INPUT_KWARGS", "").encode()).hexdigest()[:12]
        path = os.path.join(home, f"run-deep-{key}.env")
        with open(path, "w") as fh:
            fh.write("".join(f"export {k}={shlex.quote(v)}\n" for k, v in ENV.items()
                             if re.fullmatch(r"[A-Z_][A-Z0-9_]*", k)))
        print(f"RUN_ENV={path}")
    except OSError as e:
        print(f"WARN=could not write the run env file ({e})")
    sys.exit(0)

def skip(reason):
    out(DECISION="SKIP", REASON=reason)
    finish()

def run(mode, reason):
    out(MODE=mode, DECISION="RUN", REASON=reason)
    finish()

def gh_api(path):
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    req = urllib.request.Request(
        f"https://api.github.com/{path.lstrip('/')}",
        headers={"Accept": "application/vnd.github+json",
                 **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode())

payload_raw = os.environ.get("CLAUDEHUB_INPUT_KWARGS", "").strip()
if not payload_raw:
    skip("no CLAUDEHUB_INPUT_KWARGS (no webhook payload)")
try:
    p = json.loads(payload_raw)
except Exception as e:
    skip(f"payload is not valid JSON ({e})")

repo_full = (p.get("repository") or {}).get("full_name") or ""
repo_name = repo_full.split("/")[-1] if repo_full else ""
action = p.get("action") or ""
shadow = "1" if (p.get("prr_shadow") or os.environ.get("PRR_SHADOW") == "1") else "0"
out(REPO_FULL=repo_full, REPO_NAME=repo_name, ACTION=action, SHADOW=shadow)
if not repo_full:
    skip("payload has no repository.full_name")

allow = p.get("prr_repos") or []
if allow and repo_full not in allow and repo_name not in allow:
    skip(f"repo not in prr_repos allowlist ({repo_full})")

# Resolve canonical review area (matches validate-review.py CANONICAL_AREAS)
area_map = {
    "carespace-admin": "backend",
    "carespace-ui": "frontend",
}
review_area = (p.get("prr_area") or area_map.get(repo_name, "")).strip().lower()
if review_area not in ("backend", "frontend", ""):
    review_area = ""
reviewer_ref = {
    "backend": "reviewer-backend.md",
    "frontend": "reviewer-frontend.md",
}.get(review_area, "reviewer-base.md")
out(REVIEW_AREA=review_area, REVIEWER_REF=reviewer_ref)

if "pull_request" in p:
    event, pr = "pull_request", p["pull_request"]
elif "comment" in p and "issue" in p:
    event, pr = "issue_comment", None
    if not (p["issue"].get("pull_request")):
        skip("comment is on an issue, not a PR")
else:
    skip("payload is neither a pull_request nor an issue_comment event")

try:
    bot = os.environ.get("PRR_BOT_LOGIN") or gh_api("user").get("login", "")
except Exception as e:
    skip(f"cannot resolve bot login via GitHub API ({e})")
out(BOT_LOGIN=bot)

def bot_reviews(number):
    f = os.environ.get("PRR_REVIEWS_FILE")
    if f:
        reviews = json.load(open(f))
    else:
        reviews = gh_api(f"repos/{repo_full}/pulls/{number}/reviews?per_page=100")
    return [r for r in reviews if (r.get("user") or {}).get("login", "").lower() == bot.lower()]

def latest_state(reviews):
    decisive = [r for r in reviews if r.get("state") in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED")]
    if not decisive:
        return ""
    last = decisive[-1]
    if last["state"] == "DISMISSED":
        body = last.get("body") or ""
        return "OVERRIDDEN" if "## VERDICT: FAIL" in body else "STALE"
    return last["state"]

def can_write(login):
    perm = os.environ.get("PRR_PERMISSION")
    if not perm:
        try:
            perm = gh_api(f"repos/{repo_full}/collaborators/{login}/permission").get("permission", "")
        except Exception as e:
            skip(f"cannot read permission of {login} ({e})")
    return perm in ("admin", "maintain", "write"), perm

forced = False

if event == "issue_comment":
    number = p["issue"].get("number")
    body = ((p.get("comment") or {}).get("body") or "").strip()
    commenter = ((p.get("comment") or {}).get("user") or {}).get("login", "")
    out(PR_NUMBER=number, COMMENTER=commenter)
    m = re.match(r"^/maestro\s+(approve|review)\b", body, re.I) if action == "created" else None
    if not m:
        skip("comment is not a /maestro approve or /maestro review command")
    command = m.group(1).lower()
    if commenter.lower() == bot.lower():
        skip("comment authored by the bot itself")
    ok, perm = can_write(commenter)
    if not ok:
        skip(f"commenter {commenter} lacks write access (permission={perm})")
    if command == "approve":
        if latest_state(bot_reviews(number)) != "CHANGES_REQUESTED":
            skip("no active bot CHANGES_REQUESTED review to clear")
        out(OVERRIDE_BY=commenter)
        run("override", f"/maestro approve by {commenter}")
    try:
        f = os.environ.get("PRR_PR_FILE")
        pr = json.load(open(f)) if f else gh_api(f"repos/{repo_full}/pulls/{number}")
    except Exception as e:
        skip(f"cannot read PR for /maestro review ({e})")
    action, forced = "rereview", True
    out(ACTION=action, REQUESTED_BY=commenter)

number = pr.get("number") or p.get("number")
head = pr.get("head") or {}
base = pr.get("base") or {}
author = (pr.get("user") or {}).get("login", "")
head_ref = head.get("ref", "")
head_sha = head.get("sha", "")
labels = [l.get("name", "") for l in (pr.get("labels") or [])]
out(PR_NUMBER=number, HEAD_SHA=head_sha, BASE_SHA=base.get("sha", ""),
    BASE_REF=base.get("ref", ""), HEAD_REF=head_ref, AUTHOR=author)

if pr.get("state") == "closed":
    skip("PR is closed")

if action == "labeled":
    if (p.get("label") or {}).get("name") != "maestro:override":
        skip("label is not maestro:override")
    if latest_state(bot_reviews(number)) != "CHANGES_REQUESTED":
        skip("no active bot CHANGES_REQUESTED review to clear")
    sender = (p.get("sender") or {}).get("login", "")
    ok, perm = can_write(sender) if sender else (False, "")
    if not ok:
        skip(f"{sender or 'unknown sender'} added maestro:override without write access (permission={perm})")
    out(OVERRIDE_BY=sender)
    run("override", f"maestro:override label by {sender}")

if action not in ("opened", "reopened", "ready_for_review", "synchronize", "rereview"):
    skip(f"action {action!r} is not reviewed")
if pr.get("draft"):
    skip("PR is a draft")

if (head_ref.startswith("release-please--")
        or any(l.startswith("autorelease:") for l in labels)
        or author.lower().startswith("release-please")):
    skip("release-please PR")

if author.lower() == bot.lower():
    skip("PR authored by the reviewing bot (GitHub forbids self-approval)")
if re.search(r"\[bot\]$|^dependabot|^renovate", author, re.I):
    skip(f"bot-authored PR ({author})")
if re.search(r"maestro|claudehub", author, re.I) or \
        re.match(r"^(claude/context-layer|pipeline/|bmad/)", head_ref):
    skip(f"Maestro automation PR (author={author}, head={head_ref})")

reviews = bot_reviews(number)
state = latest_state(reviews)

# Idempotency — skip if the bot already posted a review on this exact commit_id
if not forced and any((r.get("commit_id") or "") == head_sha for r in reviews):
    skip("this head SHA was already reviewed (duplicate delivery)")

if action == "synchronize":
    if state == "OVERRIDDEN":
        skip("new push, but a human overrode the bot on this PR — stay out")
    if state == "CHANGES_REQUESTED":
        run("recheck", "new push on a PR the bot blocked — full re-review verifying previous findings")
    run("full", "new push — re-review the new head")

if state == "CHANGES_REQUESTED":
    run("recheck", f"{action} on a PR the bot blocked — verify previous findings")
run("full", f"PR {action}")
PY
