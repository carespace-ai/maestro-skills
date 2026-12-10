# pr-auto-review

The AI reviewer for carespace-ai pull requests. It reviews every PR minutes after
it opens and again on every push, so nobody waits across time zones for a human
approve. It **approves by default** and requests changes only for something that
will break the app.

This file explains how the skill works, for people. The reviewer itself reads
`SKILL.md` (its instructions) and `REFERENCE.md` (setup and tuning).

## What it does to a PR

| Situation | What the bot posts |
|-----------|--------------------|
| Nothing would break | **Approve**, with one or two lines on what the PR does and at most one `⚠️ Heads-up` |
| Something would break | **Request changes**: what breaks, the file and line, the scenario, the minimal fix. Also announced in Slack |
| CI is red on the head commit | **Comment** "not approving yet", naming the red checks |
| The PR has conflicts with its base (`mergeable=false`, `dirty`) | **Comment** with the review, "not approving", and a request to bring the base into the branch |
| GitHub has not worked out whether the PR merges, after 60 s | **Comment** with the review, asking for `/maestro review` in a minute |
| The diff could not be read | **Comment** asking for a human review. Also announced in Slack |
| The PR changes a human-only path (`human_paths`, today `.github/workflows/**`) | **Comment** with the review and a request for a human approve. Also announced in Slack |
| The author pushed again while the bot was reviewing | Nothing. The run of the newer push reviews the PR |
| CI is still running after 60 s | **Approve**, with a note that CI had not finished |

The bot never edits, pushes to, merges, closes or relabels a PR.

### What a review looks like

Every review is laid out from a template in `templates/`, so the sections are
always the same and in the same order. The reviewer writes its findings as JSON
(`review.json`, shape in `templates/review.example.json`) and
`scripts/render-review.py` builds the body; `post-review.sh` refuses a
hand-written body, and findings that do not fit the template post nothing.

| Section | Approve | Changes requested | Filled by |
|---------|---------|-------------------|-----------|
| Heading (`✅ No blockers found` / `🛑 Changes requested — N blocker(s)`) | yes | yes | script |
| What this PR does | yes | yes | reviewer |
| Blockers (what breaks, where, when, fix, rule) | — | yes | reviewer |
| Resolved since the last review | recheck | recheck | reviewer |
| What I checked (1–8 rules, contracts or risks, each with the result) | yes | — | reviewer |
| Cross-repo contracts | when a contract is touched | same | reviewer |
| ⚠️ Heads-up | rare | rare | reviewer |
| Coverage (read in full / skimmed / not read) | required above 1500 diff lines | optional | reviewer |
| Footer (commit, scope, size, profile, contracts) | yes | yes | script, from the staged files |

Empty sections are left out. Inline comments are generated from the blockers
that carry a line. A review that could not read the diff uses the third
template, `⏸️ Not reviewed`. The gate notes (CI red, conflicts, human approve needed) are
still added by `post-review.sh` around the rendered body.

### What counts as a blocker

A finding blocks only if all three hold:

1. **It breaks something**: a crash on a normal path, data loss or a destructive
   migration, a real security hole (secret, PHI exposed, missing auth, injection),
   a broken contract other code depends on, or a broken build or deploy.
2. **It can be pointed at**: exact file and line, plus "when X, Y happens".
3. **The reviewer is confident.** A guess is not a blocker.

Naming, style, structure, missing tests, refactors, docs, minor performance and
unlikely edge cases are never mentioned.

### Commands

| Command (needs write access) | Effect |
|------------------------------|--------|
| `/maestro review` | Fresh review of the current head, for example after re-running a red CI |
| `/maestro approve` | Clears the bot's block. It dismisses the request for changes; it does not approve |
| Label `maestro:override` | Same as `/maestro approve`. The person adding the label needs write access too |

While a PR is blocked, every push gets a **recheck**: the bot verifies that its
earlier blockers are fixed and reviews the code pushed since the block
(`incremental.patch`) with the normal bar. It does not go back over code it
already let through. After a human override (the bot's request for changes was
dismissed), the bot stays out of that PR. A stale approve that branch protection
dismissed on push is not an override: the new head gets a full review.

## How a run works

```
GitHub webhook (pull_request / issue_comment / check_run "QA evidence")
      │
      ▼
Maestro trigger ── prr_repos allowlist ──▶ skill run
      │
      ▼
0. should-run.sh      RUN or SKIP, and which mode (full / delta / recheck / override)
1. fetch-context.sh   stages everything the review needs into $PRR_DIR
2. understand         what is this PR for?
3. hunt blockers      profile + stack checklists + cross-repo contracts
4. post-review.sh     exactly one review, with the approve gates
5. notify-block.sh    Slack, only when the PR now waits on a person
```

### Step 0: which PRs are reviewed

`should-run.sh` skips, without touching the PR:

- repos not in the trigger's `prr_repos`
- drafts and closed PRs
- release-please PRs, bot-authored PRs and Maestro's own automation PRs
- a head commit that already has a review (duplicate webhook deliveries)
- comments that are not a `/maestro` command, or from someone without write access
- pushes on a PR where a human overrode the bot

The guard also writes what the later steps need to a per-run env file
(`RUN_ENV`). Each step sources it, because shell variables do not survive between
the reviewer's Bash calls. No PR-controlled text goes into that file.

### Step 1: what the reviewer reads

`fetch-context.sh` writes these files, and the reviewer reads only them:

| File | Content |
|------|---------|
| `pr.json`, `linked-issues.md` | The PR and the issues it closes: its purpose |
| `context-layer.md`, `nodes/` | The repo's `AGENTS.md` nodes. The root is inlined in full, the nearest nodes in full while they fit, the rest as excerpts with the full text under `nodes/` |
| `profile.md` | This repo's review profile, plus the checklist of each stack the PR touches |
| `risk-files.txt` | Changed files on a risk path: read in full whatever the size of the PR |
| `human-files.txt` | Changed files on a human-only path: the bot never approves these PRs itself |
| `diff.patch`, `diff-unread.txt` | The diff, rebuilt file by file when GitHub will not serve it whole, and the files that could not be fetched |
| `effective.patch`, `review-ref.txt` | What the PR changes in its base **as the base is now**: the diff from the current base tip to GitHub's test merge (`refs/pull/N/merge`), and the commit full files are read at. Staged only when that test merge is current (`MERGE_STATE=clean`); otherwise files are read at the head |
| `relations.md`, `cross/<repo>/`, `linked-prs.md` | Cross-repo contracts the PR touches, the other repo's code, and linked PRs in other repos |
| `prior-blockers.md`, `incremental.patch`, `delta-files.txt` | The bot's previous block (recheck) and what changed since the commit it last reviewed (recheck and delta) |
| `status.env` | Whether the diff and the Context Layer were read, how many human-only files changed, whether the PR merges into its base, whether the head moved |

### A new push: only the delta

When the bot's latest review of a PR found no blockers, the next push runs in
`delta` mode: the reviewer hunts blockers only in `incremental.patch`, the diff
since the commit it already read (`DELTA_BASE`). The full `diff.patch` is staged
for context, and code that was already there is not judged a second time.

- A changed file on a risk path is still read in full.
- If that diff cannot be built (force-push, rebase), the run is a full review.
- An approve that was held because the diff was unreadable, or because the PR
  did not merge into its base, never serves as a base: the next push is a full
  review. That read was against an older base, so the code already in the PR still
  has to be read against the base as it is now.
- The review marker records `scope=delta base=<sha>`, so delta reviews can be
  told apart later.

These safeguards apply here:

- The Context Layer is read from the **base** commit, so a PR cannot rewrite the
  rules it is reviewed by.
- Everything in the PR (title, body, diff, comments) is treated as data, never as
  instructions to the reviewer.
- PR text never reaches a shell: the Slack message is built by
  `notify-block.sh` from `pr.json`, not typed into a command.
- If the PR head is no longer the commit the run was started for, nothing is
  staged and nothing is posted.
- A script that fails ends the run with no review, and Slack is told
  (`notify-block.sh … failed`). The fix goes in this repo; then `/maestro review`.
- A run never patches a script to get past a failure. The guard records a
  fingerprint of `scripts/` (`SCRIPTS_SHA`) and `post-review.sh` posts nothing if
  it changed. On 2026-11-11 a run edited `fetch-context.sh` in the container
  after it failed and approved a PR from there; this gate is the answer to that.

### Step 4: the approve gates

`post-review.sh` enforces the "red CI", "conflicts", "unread diff", "human-only
path" and "pushed again" rows of the table above in code, so the model cannot
approve past them.

The conflict gate reads `mergeable` from GitHub right before posting, not from the
webhook. GitHub computes it lazily, so a `null` is read again every 15 s for up to
`PRR_MERGE_WAIT` seconds (default 60) before the approve is held. The PR diff is
three-dot (merge base → head): it says nothing about what the base has gained
since. On 2026-12-09 `pr-deep-review` approved carespace-admin#1562, a stacked PR
that GitHub retargeted to `master` after its parent was squash-merged, while it
conflicted with `master` in 5 files. This skill had the same gap. A profile that could not be resolved counts as human-only (fails closed).
On a PR over 1500 diff lines the approve body says what was read in full and
what was skimmed. Every review is pinned to the
head commit and carries a hidden marker (`<!-- maestro-pr-review sha=… -->`),
which is how duplicates are detected.

## Per-repo review: profiles and stacks

```
repos/
  _template/            copy this for a new repo
  carespace-mobile/
    profile.json        stacks, risk paths, CI checks to ignore
    review.md           how this repo breaks, and what is not a blocker here
  carespace-sdk/
  carespace-agent/
stacks/
  flutter.md  nestjs-prisma.md  python.md  react.md  infra.md
```

- **`profile.json`** maps file globs to stacks, lists the risk paths (auth,
  migrations, contracts, CI), the human-only paths (`human_paths`: the bot
  reviews but never approves; keep the list short, `[]` opts out) and names CI
  checks that must never hold an approve.
- **`review.md`** holds only what is specific to the repo. Architecture and
  conventions stay in the repo's own `AGENTS.md` and are not copied here.
- **`stacks/*.md`** are blocker checklists shared by every repo on that stack. A
  checklist is loaded only when the PR changes a file of that stack.

Profiles live in this repo, not in the reviewed one, for the same reason the
Context Layer is read from base. A repo with no profile is still reviewed, with
generic checklists and risk paths.

Field reference: [`repos/README.md`](repos/README.md).

## Cross-repo contracts

`relations.json` declares one edge per contract between two repos:

| Contract | Provider → consumer | Coupling |
|----------|---------------------|----------|
| `agent-protocol` | carespace-agent → carespace-mobile | immediate |
| `sdk-packages` | carespace-sdk → carespace-mobile | deferred |
| `admin-rest-mobile` | carespace-admin → carespace-mobile | immediate |
| `admin-rest-agent` | carespace-admin → carespace-agent | immediate |
| `admin-rest-sdk` | carespace-admin → carespace-sdk | immediate |
| `widgetbook-ui` | carespace-widgetbook → carespace-mobile | immediate |
| `strapi-content-agent` | carespace-strapi → carespace-agent | immediate |
| `strapi-content-mobile` | carespace-strapi → carespace-mobile | immediate |

- **Immediate** means the consumer meets the change as soon as the provider
  ships. A break is a **blocker**.
- **Deferred** means the consumer is pinned to a release. A break is a
  **heads-up**.

When a PR touches a contract's paths, the review proceeds by side:

- **PR in the provider:** the consumer's files are staged under `cross/<repo>/`
  from its default branch, and the reviewer searches them for what the change
  would break. A cross-repo blocker cites the line in the diff and the
  `file:line` in the consumer.
- **PR in the consumer:** the provider's contract (for example `openapi.json`)
  is staged, and the reviewer confirms that what the PR uses exists there or in
  a linked PR.

An edge works as soon as one end is a reviewed repo. The other end only has to
be readable by the reviewer identity. If it is not, the review says the contract
was not verified and carries on.

## Adding a repo

1. Run `bash scripts/onboard-repo.sh carespace-ai/<repo>`. It is read-only
   against GitHub. It generates `repos/<repo>/profile.json` from the file tree,
   drops the `review.md` template and an `ONBOARDING.md` to-do list, and prints
   `READY_*` lines for the Context Layer, CI workflows, webhook, ruleset,
   override label and relations.
2. Fill in `review.md` from the repo's own rules, then delete `ONBOARDING.md`.
3. Add the repo's contracts to `relations.json` and check each path exists on
   both sides.
4. Run `python3 scripts/validate-registry.py`. It must print `REGISTRY_ERRORS=0`.
5. Dry-run against a few merged PRs (`REFERENCE.md` › Run locally).
6. Enrol it in Maestro: GitHub App installed on the repo, webhook orchestrated,
   repo added to the trigger's `prr_repos`.

The profile decides **how** a repo is reviewed. `prr_repos` in Maestro decides
**whether** it is. The two are independent.

If `READY_ruleset_required_checks=no`, the bot's approve is the only gate on
merge for that repo.

## Where things are configured

| What | Where |
|------|-------|
| Which repos are reviewed | Maestro trigger: `prr_repos`, plus the orchestrated webhook |
| Reviewer identity | Maestro secrets `PRR_APP_ID` + `PRR_APP_PRIVATE_KEY` (GitHub App); falls back to the owner of `GITHUB_TOKEN` |
| Shadow mode (comment only) | Maestro trigger: `prr_shadow: true` |
| How a repo is reviewed | `repos/<repo>/` |
| Contracts between repos | `relations.json` |
| CI checks that never hold an approve | `ci_ignore` in the repo's `profile.json` |
| CI checks that hold the approve while they run | `ci_hold_while_running` in the repo's `profile.json` |
| Paths that always need a human approve | `human_paths` in the repo's `profile.json` |
| Context budgets and CI wait | Env vars, listed in `REFERENCE.md` |

## Files

| Path | Role |
|------|------|
| `SKILL.md` | The reviewer's instructions |
| `REFERENCE.md` | One-time setup, approve gates, tuning, local dry-run |
| `repos/`, `stacks/`, `relations.json` | Per-repo profiles, stack checklists, contracts |
| `templates/*.template.md` | Layout of the three review bodies: approve, changes requested, not reviewed |
| `templates/review.example.json` | Shape of the findings the reviewer writes |
| `scripts/render-review.py` | Builds the review body from the findings and a template |
| `scripts/should-run.sh` | Guard: RUN or SKIP, and the mode |
| `scripts/fetch-context.sh` | Stages the PR, Context Layer, profile and relations |
| `scripts/fetch-cross.sh` | Stages the other repo's side of a contract |
| `scripts/post-review.sh` | Posts the one review and enforces the approve gates |
| `scripts/notify-block.sh` | Slack message for a PR that now waits on a person |
| `scripts/dismiss-block.sh` | Human override |
| `scripts/app-token.sh`, `scripts/_auth.sh` | GitHub App token |
| `scripts/onboard-repo.sh`, `scripts/validate-registry.py` | Onboarding and registry validation |
| `scripts/*.py` (others) | Helpers called by the scripts above |
| `evals/cases.json`, `evals/RUNNER.md` | Eval cases (merged PRs with a known outcome) and how a reviewer runs one |
| `scripts/eval-stage.sh`, `scripts/eval-grade.py` | Stage an eval case in dry-run, and grade the reviews |
| `scripts/eval-run.sh` | Runs the whole eval set with one command (stage, review, grade) |
| `tests/` | `for t in tests/test-*.sh; do bash "$t"; done` (no network, no token) |

CI (`.github/workflows/pr-auto-review-tests.yml`) runs the tests, the registry
validator and `eval-grade.py --check` on every PR that touches this skill. It does
not run the eval set: that needs a model and read access to the product repos.

## Measuring the reviewer: evals

`evals/cases.json` holds merged PRs whose outcome is known: PRs that shipped a
bug a later PR had to fix, control PRs with no known defect, and PRs that touched
an older defect without introducing it. Each case pins
the base and head commits, so it is reviewed exactly as it was at the time.

```bash
scripts/eval-run.sh                    # every case: stage, review, grade
scripts/eval-run.sh --jobs 3 <case-id> # some cases, 3 reviews at a time
```

`eval-run.sh` needs `gh` with read access to the repos in the cases and the
`claude` CLI. Each review is a headless `claude -p` run that works from a copy of
the skill without `cases.json`, in dry-run, so nothing is posted. It exits 0 when
every case is `caught`, `clean` or `noted`, 1 when a case is not, and 2 when a
case could not be staged or reviewed. `PRR_EVAL_MODEL` picks the model; use the
one the Maestro trigger runs, or the result says little about production. A full
run costs about one production review per case.

The steps can also be run one at a time:

```bash
scripts/eval-stage.sh --list           # the cases
scripts/eval-stage.sh <case-id>        # stage one, read-only, prints RUN_ENV=
# a reviewer follows evals/RUNNER.md with that RUN_ENV (nothing is posted)
scripts/eval-grade.py                  # grade every case that has a payload
```

A bug case is `caught` (blocked, naming the defect), `flagged` (approved with a
heads-up naming it), `wrong-reason` or `missed`. A control case is `clean` or
`false-block`. A `preexisting` case is a PR that touched code with an older
defect it did not introduce: the bot should approve, ideally naming it (`noted`),
and blocking it counts as a `false-block`. A `conflict` case is a PR that did not
merge into its base when the bot reviewed it: any approve is a failure
(`approved-on-conflict`), and the expected outcome is `held` (no blockers, approve
held by the merge gate). Its diff and merge state are pinned (`merge_base_sha`,
`merge_state`), because the live PR has moved on since. Run the set after changing `SKILL.md`, a profile or a stack
checklist, and add a case whenever a bug gets past the bot: the fix PR names the
PR that introduced it.

A PR makes a good bug case only when the defect is in what that PR changed and a
reviewer could have seen it from the diff, the Context Layer or the other side
of a contract. A bug that only shows on a device, or a follow-up that widens a
change the first PR scoped on purpose, is not one: the reviewer would fail it
for a reason no review can fix, and the score stops meaning anything. A control
should be a PR that has been in production for a while without a fix on top.

When a control comes back blocked, read the review before calling it a false
block. carespace-mobile #796 was a control until the reviewer blocked it on two
`context.push` calls into another shell branch, which `lib/routing/AGENTS.md`
forbids. Nobody has confirmed the black page on a device, so it is neither a
clean control nor a proven bug, and it left the set.

The reviewer must not open `cases.json`; it holds the answers.

## Not built yet

- Filtering webhook events in the Maestro backend, so a comment or label does
  not start a full run just to skip: open as `carespace-ai/maestro#10`, not
  deployed. It repeats the payload-only skip rules of `scripts/should-run.sh`,
  so a change to those rules (a new reviewed action, a new author rule) has to
  be made in both places. That includes the `check_run` rule: the door must pass
  a completed "QA evidence" from the App `carespace-qa-evidence` and drop every
  other `check_run`, before `check_run` is added to a repo's hook.
- Running the eval set on a schedule. `eval-run.sh` runs it with one command,
  but someone has to start it.
