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


if __name__ == "__main__":
    unittest.main()
