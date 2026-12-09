#!/usr/bin/env python3
"""Offline unit tests for pr-deep-review scripts (no network required)."""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


def run_cmd(cmd, env=None):
    full_env = os.environ.copy()
    if env:
        full_env.update(env)
    return subprocess.run(cmd, capture_output=True, text=True, env=full_env, timeout=20)


def parse_kv(stdout):
    out = {}
    for line in stdout.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


class TestPrDeepReview(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.reviews_file = Path(self.tmp.name) / "reviews.json"
        self.reviews_file.write_text("[]")
        self.base_env = {
            "PRR_HOME": self.tmp.name,
            "PRR_BOT_LOGIN": "maestro-review[bot]",
            "PRR_REVIEWS_FILE": str(self.reviews_file),
        }

    def tearDown(self):
        self.tmp.cleanup()

    def _payload(self, repo="carespace-ai/carespace-admin", action="opened",
                 draft=False, sha="abc1234", allow=None, shadow=True):
        return json.dumps({
            "action": action,
            "repository": {"full_name": repo},
            "prr_repos": allow if allow is not None else ["carespace-admin", "carespace-ui"],
            "prr_shadow": shadow,
            "pull_request": {
                "number": 1525,
                "state": "open",
                "draft": draft,
                "user": {"login": "dev-user"},
                "head": {"ref": "feat/test", "sha": sha},
                "base": {"ref": "master", "sha": "base000"},
                "labels": [],
            },
        })

    def test_runs_for_admin_backend_and_ui_frontend(self):
        res = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": self._payload("carespace-ai/carespace-admin"),
        })
        kv = parse_kv(res.stdout)
        self.assertEqual(res.returncode, 0)
        self.assertEqual(kv["DECISION"], "RUN")
        self.assertEqual(kv["REVIEW_AREA"], "backend")
        self.assertEqual(kv["REVIEWER_REF"], "reviewer-backend.md")
        self.assertEqual(kv["SHADOW"], "1")

        res_ui = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": self._payload("carespace-ai/carespace-ui"),
        })
        kv_ui = parse_kv(res_ui.stdout)
        self.assertEqual(kv_ui["DECISION"], "RUN")
        self.assertEqual(kv_ui["REVIEW_AREA"], "frontend")
        self.assertEqual(kv_ui["REVIEWER_REF"], "reviewer-frontend.md")

    def test_skips_repo_outside_allowlist_and_drafts(self):
        res = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": self._payload("carespace-ai/carespace-mobile"),
        })
        self.assertEqual(parse_kv(res.stdout)["DECISION"], "SKIP")

        res_draft = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": self._payload(draft=True),
        })
        self.assertEqual(parse_kv(res_draft.stdout)["DECISION"], "SKIP")

    def test_runs_for_release_please_prs(self):
        payload = json.loads(self._payload("carespace-ai/carespace-ui"))
        payload["pull_request"]["head"]["ref"] = "release-please--branches--master--components--carespace-ui"
        payload["pull_request"]["labels"] = [{"name": "autorelease: pending"}]
        res = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": json.dumps(payload),
        })
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["DECISION"], "RUN")
        self.assertEqual(kv["REVIEW_AREA"], "frontend")

    def test_skips_duplicate_commit_id(self):
        self.reviews_file.write_text(json.dumps([
            {"user": {"login": "maestro-review[bot]"}, "state": "COMMENTED", "commit_id": "abc1234", "body": "## VERDICT: PASS"}
        ]))
        res = run_cmd(["bash", str(SCRIPTS / "should-run.sh")], {
            **self.base_env, "CLAUDEHUB_INPUT_KWARGS": self._payload(sha="abc1234"),
        })
        kv = parse_kv(res.stdout)
        self.assertEqual(kv["DECISION"], "SKIP")
        self.assertIn("already reviewed", kv["REASON"])

    def test_adr_diff_files_detects_adr(self):
        files_json = Path(self.tmp.name) / "files.json"
        files_json.write_text(json.dumps([
            {"filename": "docs/adr/0015-auth-flow.md", "status": "added"},
            {"filename": "src/app.ts", "status": "modified"},
        ]))
        res = run_cmd(
            ["bash", str(SCRIPTS / "adr-diff-files.sh"), "carespace-ai/carespace-admin", "1525"],
            {"ADR_FILES_JSON": str(files_json)},
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), "docs/adr/0015-auth-flow.md")

    def test_post_review_gate_accepts_valid_and_rejects_bad_contract(self):
        prr_dir = Path(self.tmp.name) / "prr"
        prr_dir.mkdir()
        (prr_dir / "adr-files.txt").write_text("")

        good = prr_dir / "good.md"
        good.write_text("## Review: #1525 [backend]\n\n### Findings\nNo blocking issues found.\n\n## VERDICT: PASS\n")
        res = run_cmd(
            ["bash", str(SCRIPTS / "post-review.sh"), "carespace-ai/carespace-admin", "1525", "PASS", str(good), "backend"],
            {"PRR_DRY_RUN": "1", "PRR_DIR": str(prr_dir), "SHADOW": "1"},
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("POSTED=dry-run", res.stdout)

        bad = prr_dir / "bad.md"
        bad.write_text("## Review: #1525 [backend]\n\n### Findings\n**MAJOR**\n- `src/app.ts:10` — Missing auth guard.\n\n## VERDICT: PASS\n")
        res_bad = run_cmd(
            ["bash", str(SCRIPTS / "post-review.sh"), "carespace-ai/carespace-admin", "1525", "PASS", str(bad), "backend"],
            {"PRR_DRY_RUN": "1", "PRR_DIR": str(prr_dir), "SHADOW": "1"},
        )
        self.assertEqual(res_bad.returncode, 6)


HEAD = "1" * 40
TIP = "2" * 40
OLD = "3" * 40
GOOD_BODY = "## Review: #1562 [backend]\n\n### Findings\nNo blocking issues found.\n\n## VERDICT: PASS\n"
FAIL_BODY = ("## Review: #1562 [backend]\n\n### Findings\n**BLOCKER**\n"
             "- `src/a.ts:3` — Crashes when the list is empty: `items[0].id` on `[]`.\n\n## VERDICT: FAIL\n")


class TestMergeGate(unittest.TestCase):
    """carespace-admin#1562: approved on 2026-12-09 while it conflicted with master."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "adr-files.txt").write_text("")
        (self.dir / "reviews.json").write_text("[]")

    def tearDown(self):
        self.tmp.cleanup()

    def post(self, pr_state, verdict="PASS", body=GOOD_BODY, **env):
        (self.dir / "pr.json").write_text(json.dumps(pr_state))
        findings = self.dir / "findings.md"
        findings.write_text(body)
        full = {"PRR_DRY_RUN": "1", "PRR_DIR": str(self.dir), "SHADOW": "0", "PRR_MERGE_WAIT": "0",
                "PRR_PR_STATE_FILE": str(self.dir / "pr.json"), "PRR_REVIEWS_FILE": str(self.dir / "reviews.json"),
                "HEAD_SHA": HEAD, "BOT_LOGIN": "maestro-review[bot]", "ACTION": "ready_for_review"}
        full.update(env)
        res = run_cmd(["bash", str(SCRIPTS / "post-review.sh"), "carespace-ai/carespace-admin", "1562",
                       verdict, str(findings), "backend"], full)
        payload_file = self.dir / "review-payload.json"
        payload = json.loads(payload_file.read_text()) if payload_file.exists() else {}
        return res, parse_kv(res.stdout.replace(" ", "\n")), payload

    @staticmethod
    def pr(mergeable, mergeable_state, state="open", head=HEAD):
        return {"state": state, "mergeable": mergeable, "mergeable_state": mergeable_state,
                "head": {"sha": head}, "base": {"ref": "master"}}

    def test_merge_state_copies_are_identical(self):
        other = SCRIPTS.parent.parent / "pr-auto-review" / "scripts" / "merge-state.py"
        self.assertEqual((SCRIPTS / "merge-state.py").read_text(), other.read_text())

    def test_conflicting_pr_is_not_approved(self):
        res, kv, payload = self.post(self.pr(False, "dirty"))
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertEqual(kv["EVENT"], "COMMENT")
        self.assertEqual(kv["APPROVE_HELD"], "conflict")
        self.assertEqual(payload["event"], "COMMENT")
        self.assertEqual(payload["commit_id"], HEAD)
        lines = payload["body"].split("\n")
        self.assertEqual(lines[0], "## Review: #1562 [backend]")
        self.assertIn("has conflicts with `master`", lines[2])
        self.assertEqual(lines[-2], "## VERDICT: PASS")

    def test_unknown_mergeability_is_not_approved(self):
        res, kv, payload = self.post(self.pr(None, "unknown"))
        self.assertEqual(kv["APPROVE_HELD"], "mergeable-unknown")
        self.assertEqual(payload["event"], "COMMENT")
        self.assertIn("/maestro review", payload["body"])

    def test_unreadable_pr_state_skips_instead_of_approving(self):
        (self.dir / "broken.json").write_text("gh: HTTP 502")
        res, kv, _ = self.post({}, PRR_PR_STATE_FILE=str(self.dir / "broken.json"))
        self.assertEqual(res.returncode, 3)
        self.assertNotIn("POSTED", kv)

    def test_mergeable_pr_is_approved_on_the_reviewed_commit(self):
        res, kv, payload = self.post(self.pr(True, "clean"))
        self.assertEqual(kv["EVENT"], "APPROVE")
        self.assertNotIn("APPROVE_HELD", kv)
        self.assertEqual(payload["commit_id"], HEAD)
        self.assertEqual(payload["body"], GOOD_BODY)

    def test_unstable_ci_is_not_a_merge_hold(self):
        _, kv, _ = self.post(self.pr(True, "unstable"))
        self.assertEqual(kv["EVENT"], "APPROVE")

    def test_conflict_never_softens_a_block(self):
        res, kv, payload = self.post(self.pr(False, "dirty"), verdict="FAIL", body=FAIL_BODY)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertEqual(kv["EVENT"], "REQUEST_CHANGES")
        self.assertNotIn("APPROVE_HELD", kv)

    def test_shadow_mode_still_comments(self):
        _, kv, payload = self.post(self.pr(True, "clean"), SHADOW="1")
        self.assertEqual(payload["event"], "COMMENT")
        self.assertNotIn("APPROVE_HELD", kv)

    def test_head_moved_posts_nothing(self):
        res, kv, payload = self.post(self.pr(True, "clean", head=OLD))
        self.assertEqual(res.returncode, 0)
        self.assertEqual(kv["REVIEW_SKIPPED"], "head-moved")
        self.assertEqual(payload, {})

    def test_closed_pr_posts_nothing(self):
        res, _, payload = self.post(self.pr(None, "unknown", state="closed"))
        self.assertEqual(res.returncode, 3)
        self.assertEqual(payload, {})

    def test_duplicate_head_posts_nothing_unless_asked(self):
        (self.dir / "reviews.json").write_text(json.dumps(
            [{"user": {"login": "maestro-review[bot]"}, "state": "APPROVED", "commit_id": HEAD}]))
        res, kv, _ = self.post(self.pr(True, "clean"))
        self.assertEqual(kv.get("REVIEW_SKIPPED"), "duplicate", res.stdout)
        _, kv2, _ = self.post(self.pr(True, "clean"), ACTION="rereview")
        self.assertEqual(kv2["EVENT"], "APPROVE")

    def test_live_post_needs_head_sha(self):
        res, _, _ = self.post(self.pr(True, "clean"), HEAD_SHA="")
        self.assertEqual(res.returncode, 2)


def git(cwd, *args):
    res = subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True,
                         env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                              "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})
    if res.returncode:
        raise RuntimeError(res.stderr)
    return res.stdout.strip()


class TestCheckoutAtMerge(unittest.TestCase):
    """checkout-pr.sh reads the PR as it would land on the base today."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        work = t / "work"
        work.mkdir()
        git(work, "init", "-q", "-b", "master")
        (work / "a.ts").write_text("export const a = 1;\n")
        (work / "guard.ts").write_text("export function guard() { return 'old'; }\n")
        git(work, "add", "."); git(work, "commit", "-qm", "base")
        self.merge_base = git(work, "rev-parse", "HEAD")
        git(work, "checkout", "-qb", "feat")
        (work / "b.ts").write_text("import { guard } from './guard';\nexport const b = guard();\n")
        git(work, "add", "."); git(work, "commit", "-qm", "pr")
        self.head = git(work, "rev-parse", "HEAD")
        git(work, "checkout", "-q", "master")
        (work / "guard.ts").write_text("export function guard(x: string) { return x; }\n")
        git(work, "commit", "-qam", "master moved")
        self.tip = git(work, "rev-parse", "HEAD")
        git(work, "merge", "-q", "--no-ff", "-m", "test merge", "feat")
        self.merge = git(work, "rev-parse", "HEAD")
        git(work, "reset", "-q", "--hard", self.tip)
        self.remote = t / "remote.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(work), str(self.remote)], check=True)
        git(self.remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        git(self.remote, "update-ref", "refs/pull/7/head", self.head)
        git(self.remote, "update-ref", "refs/pull/7/merge", self.merge)
        self.bin = t / "bin"
        self.bin.mkdir()
        stub = self.bin / "gh"
        stub.write_text(r"""#!/usr/bin/env bash
path=""; for a in "$@"; do case "$a" in repos/*) path="$a"; break ;; esac; done
case "$path" in
  repos/o/r/pulls/7) cat "$STUB_PR" ;;
  repos/o/r/branches/master) echo "$STUB_TIP" ;;
  repos/o/r/git/commits/*) cat "$STUB_COMMIT" ;;
  repos/o/r/pulls/7/files*) echo '[{"filename":"b.ts","status":"added","additions":2,"deletions":0}]' ;;
  *) echo '[]' ;;
esac
""")
        stub.chmod(0o755)
        self.prr = t / "prr"

    def tearDown(self):
        self.tmp.cleanup()

    def checkout(self, mergeable, mergeable_state, parents=None):
        t = Path(self.tmp.name)
        (t / "pr.json").write_text(json.dumps({
            "number": 7, "state": "open", "body": "", "title": "t", "mergeable": mergeable,
            "mergeable_state": mergeable_state, "merge_commit_sha": self.merge if mergeable else None,
            "head": {"sha": self.head}, "base": {"ref": "master", "sha": self.tip}}))
        (t / "commit.json").write_text(json.dumps(
            {"sha": self.merge, "parents": [{"sha": p} for p in (parents or [self.tip, self.head])]}))
        res = run_cmd(["bash", str(SCRIPTS / "checkout-pr.sh"), "o/r", "7", self.tip, self.head, ""], {
            "PATH": f"{self.bin}:{os.environ['PATH']}", "GH_TOKEN": "x", "PRR_DIR": str(self.prr),
            "PRR_GIT_REMOTE": f"file://{self.remote}", "PRR_MERGE_WAIT": "0",
            "STUB_PR": str(t / "pr.json"), "STUB_TIP": self.tip, "STUB_COMMIT": str(t / "commit.json")})
        self.assertNotIn("ERROR=", res.stdout, res.stdout + res.stderr)
        return parse_kv(res.stdout)

    def test_clean_pr_is_checked_out_at_the_test_merge(self):
        kv = self.checkout(True, "clean")
        self.assertEqual(kv["MERGE_STATE"], "clean")
        self.assertEqual(kv["CHECKOUT_REF"], "merge")
        repo = self.prr / "repo"
        self.assertEqual(git(repo, "rev-parse", "HEAD"), self.merge)
        self.assertEqual(git(repo, "rev-parse", "refs/prr/head"), self.head)
        self.assertIn("guard(x: string)", (repo / "guard.ts").read_text())
        effective = (self.prr / "effective.patch").read_text()
        self.assertIn("+export const b = guard();", effective)
        self.assertNotIn("guard.ts", effective)   # master's own change is not the PR's
        self.assertEqual(git(repo, "remote", "get-url", "origin"), "https://github.com/o/r.git")

    def test_conflicting_pr_is_checked_out_at_head(self):
        kv = self.checkout(False, "dirty")
        self.assertEqual(kv["MERGE_STATE"], "conflict")
        self.assertEqual(kv["CHECKOUT_REF"], "head")
        self.assertEqual(git(self.prr / "repo", "rev-parse", "HEAD"), self.head)
        self.assertEqual((self.prr / "effective.patch").read_text(), "")

    def test_merge_on_an_older_base_is_not_used(self):
        kv = self.checkout(True, "clean", parents=[self.merge_base, self.head])
        self.assertEqual(kv["MERGE_STATE"], "stale")
        self.assertEqual(git(self.prr / "repo", "rev-parse", "HEAD"), self.head)

    def test_mergeability_still_unknown_reads_head(self):
        kv = self.checkout(None, "unknown")
        self.assertEqual(kv["MERGE_STATE"], "unknown")
        self.assertEqual(kv["CHECKOUT_REF"], "head")


if __name__ == "__main__":
    unittest.main()
