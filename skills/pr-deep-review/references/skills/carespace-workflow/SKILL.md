---
name: carespace-workflow
description: |
  CareSpace trunk-based development workflow — branches, commits, PRs, CI gates,
  labels, releases, rollback. Use when committing, opening PRs, releasing to
  production, or troubleshooting CI reds in any carespace-ai/* repo
  (carespace-admin, carespace-ui, carespace-strapi, carespace-posture-engine,
  carespace-3d-body, carespace-poseestimation, carespace-media-converter,
  carespace-mobile-ios, carespace-nginx-proxy).

  Based on the CareSpace Developer Handbook (cutover 14 September 2026). Source
  of truth for trunk-based + release-please + tag-driven production deploys.

  Trigger: implementation agent about to commit, open PR, release, rollback,
  or answer "why is this CI red" in a Carespace repo.
license: MIT
metadata:
  version: "0.2.0"
  author: fabiano
  stack: cross-stack
  domain: git-workflow
  workspace: carespace
  scope: per-workspace
  activation: "Rodar `./setup.sh --here` em /Volumes/External/work/carespace/ — skill só fica disponível dentro do workspace Carespace, não em outros."
---

# CareSpace Workflow (trunk-based, post-cutover)

Since the cutover of 14 September 2026, CareSpace moved to **trunk-based
development** with `master` as the only long-lived branch in all carespace-ai/*
repos. `develop` is frozen (read-only) where it still exists.

This skill captures the workflow rules so any agent that commits, opens a PR,
releases, or debugs CI in a Carespace repo applies them correctly.

## 1. Workspace detection

```bash
REMOTE=$(git remote get-url origin 2>/dev/null)
case "$REMOTE" in
  *carespace-ai/*) WORKSPACE="carespace" ;;
  *) echo "ERROR: carespace-workflow only applies to carespace-ai/* repos"; exit 1 ;;
esac
```

If `WORKSPACE != "carespace"`, **stop and tell the user** — this skill does not apply.

## 2. The 5 principles (explain everything else)

1. **One trunk.** `master` is the only long-lived branch. `develop` is frozen (read-only).
2. **Small, short-lived branches.** Weeks-old branches fight a trunk that moves daily.
3. **PR title is the commit.** Squash merges only — the title becomes the squash commit subject on master, and release-please reads it to decide the next version.
4. **Gates never pass by omission.** Heavy suite only runs when `ready-to-merge` label is added. Until then the gate is red on purpose.
5. **Production is a decision, not a side effect.** Nothing deploys to prod on merge. A `v*` tag does, and creating it is an explicit act by whoever manages releases.

## 3. Branches

**Pattern (enforced by policy check):**

```
^(feat|fix|refactor|test|docs|chore|perf|hotfix)/[0-9]+-[a-z0-9-]+$
```

**Exempt (bots only — never use these for human branches):** `dependabot/*`, `renovate/*`, `claude/*`, `revert-*`, `release-please--*`

**Rules:**
- Lower-case only, hyphens only, issue number right after the slash.
- **Always branch off `origin/master`** — never off a stale local.
- A branch that does not match cannot be fixed by renaming the PR. Push the same commits under a compliant name and open a new PR.

```bash
git fetch origin
git switch -c feat/1201-kiosk-pairing origin/master
```

## 4. Commits (Conventional Commits, enforced by commitlint + husky)

```
type(scope): subject in lower case, 72 chars max
```

**Accepted types and release effects:**

| Type | Use it for | Release effect |
|---|---|---|
| `feat` | new behaviour a user can notice | minor bump |
| `fix`, `hotfix` | bug fix | patch bump |
| `perf`, `refactor` | same behaviour, better | listed, no bump on their own |
| `test`, `docs`, `chore`, `build`, `ci`, `revert` | everything around the product | listed, no bump on their own |
| `feat!:` or `BREAKING CHANGE:` footer | a change that breaks a consumer | major bump |

**Rules:**
- Subject lower-case, ≤72 chars.
- **Never `--no-verify`.** husky + commitlint will reject anything else.
- `carespace-ui` pre-push hook also runs affected Playwright specs against DEV — needs `e2e/.env` (copy `e2e/.env.example`, ask a teammate for test credentials). Without it: `Missing credentials for role "user"`, push refused.

```bash
# ✅ Good
git commit -m "feat(kiosk): pair a tablet with a 6-digit code"

# ❌ Will be rejected
git commit -m "Fix: pr feedback"
git commit -m "Update PatientCalendarPage.tsx"  # no type, no scope
```

## 5. Pull requests

Open early as draft (light suite runs on every push).

**Every new commit on an open PR ends with a fresh review request** (user rule, 2026-10-13) — fix commits, merges from master, empty retrigger commits:

```bash
~/Work/ai-env/scripts/pr-rerequest-review.sh carespace-ai/<repo> <N>
```

The script removes and re-adds each reviewer (pending requests, past review authors, CODEOWNERS). `gh pr edit --add-reviewer` alone does nothing for a reviewer who is still pending, so they get no notification about the new commit.

**Required fields:**

| Field | Rule | Why |
|---|---|---|
| **Title** | `type(scope)!?: subject` (same types as commits) | becomes the squash commit + changelog line |
| **Body** | `Closes #N` (or `Fixes` / `Resolves`) | links the work and closes the issue on merge |
| **Impact contract** | `mobile-impact:` and `v1-impact:` lines, values `none · additive · breaking` | the impact check pings mobile / v1 reviewers when API surface moves |

**Title quality (changelog test):**
- ✅ Reads well in a changelog: `fix(triage): inactive patients resolve in both windows`
- ❌ Tells the reader nothing: `fix: pr feedback`, `feat: changes`, `Update PatientCalendarPage.tsx`

**One PR per branch.** The old convention of twin PRs to `develop` and `master` is gone with `develop`.

```bash
gh pr create --base master \
  --title "feat(kiosk): pair a tablet with a 6-digit code" \
  --body "Closes #1201

mobile-impact: none
v1-impact: none"
```

### PR que carrega um ADR (`carespace-admin`)

Mudança de **comportamento** em fluxo crítico (`docs/adr/README.md` › *Critical flows*) é decidida em um ADR **antes** de implementada. Desde o ADR-0003 (`carespace-admin#1308`):

- O ADR vai **no PR da própria issue**, escrito como **`Status: accepted`** desde o primeiro commit. Não existe PR "só de ADR" (exceto para decisão sem issue de implementação).
- **Aceite (ADR-0014, `carespace-admin#1420`, substitui a regra de aceite do ADR-0003):** cada decisor (Willian Schaitel e Fabiano Gomes; regra clínica pede também o owner clínico) aceita sendo o **autor** da PR, **aprovando o head atual** dela, ou comentando `ADR-NNNN accepted`. O review do Fabiano conta, automático ou não. O PR **só mergeia depois** de todos. Numa PR da frota (autor `fabiano-carespace`), o Fabiano já aceitou ao abrir e basta o Willian aprovar o head.
- O `merge-cron` do `ai-env` **cobra** isso: PR com ADR sem os aceites fica parada (gate `scripts/adr-acceptance-check.sh`). Um push novo derruba as aprovações antigas, e o aceite por aprovação volta a faltar.
- Urgente (incidente, security fix, prazo legal): `ADR-0003 accepted (urgent: <motivo>)` mergeia com os decisores disponíveis; o ausente confirma depois, na PR mergeada.
- **Nunca** faça um commit depois para trocar `proposed` → `accepted`: o commit de status dismissa o approval e custa outra rodada de review.

**Piso de severidade no arquivo do ADR (2026-11-18):** quando a PR carrega um ADR, **qualquer defeito no arquivo do ADR é MINOR ou superior — nunca NIT**. O ADR é o registro durável da decisão: o gate de merge faz *parse* dele (`Status:`, `Deciders:`) e falha fechado, e os decisores aprovam **aquele arquivo**. NIT não bloqueia PASS, e a inconsistência entraria no master em silêncio (ou travaria o gate depois).

O que isso pega na prática: `**Issue**:` ou `**Deciders**:` vazio, `**Critical flow**:` fora da lista do `docs/adr/README.md` › *Critical flows*, seção do template faltando, `Status:` fora de `accepted`, ADR que descreve uma coisa e o código faz outra. Preencha o ADR inteiro **antes** de pedir review — cada placeholder é uma rodada inteira devolvida.

**Corrigir o ADR depois do aceite o torna stale:** o gate compara a data do último commit no ADR com a data do comentário de aceite (e uma aprovação só vale no head em que foi dada). Editar o ADR depois do aceite → `adr:stale` → a PR fica esperando o decisor **re-aceitar**. Se a correção vier de um review e tocar o ADR, avise o decisor.

**O que o revisor (humano ou bot) NÃO pode fazer:** comentar `ADR-NNNN accepted` por conta própria — o aceite é do decisor, e a identidade do bot (`fabiano-carespace`) é o mesmo login de um dos decisores no org.

**Exceção — ordem explícita do decisor (2026-11-30):** quando o Fabiano manda na conversa ("add você o comentário"), o agente posta `ADR-NNNN accepted` por ele (`gh pr comment <N> -R <owner>/<repo> --body "ADR-NNNN accepted"`) e roda de novo `scripts/adr-acceptance-check.sh` do `ai-env`. Só o ADR e a PR que ele indicou, só o aceite do `fabiano-carespace` (nunca em nome de outro decisor), `(urgent: …)` só com o motivo dado por ele, e nunca num tick de cron sem mensagem dele. A regra completa está no `cron-implementation-merge.template.md` §3.1.

### PR with conflicts against master (`CONFLICTING` / `DIRTY`)

A branch that fell behind master shows `mergeable=CONFLICTING` (with
`mergeStateStatus=DIRTY`). No approval and no CI rerun clears it — the merge is
refused until the conflict is resolved **in the branch itself**.

```bash
gh pr view <N> --json mergeable,mergeStateStatus
```

**Fix:**

1. `cd <worktree>`; confirm `git rev-parse --show-toplevel`, the branch, and that
   `git status --short` is empty.
2. `git fetch origin master`, then see what master changed on the PR's paths:
   `git log --oneline origin/<branch>..origin/master -- <paths>`.
3. `git merge origin/master` — a **real 2-parent merge commit**. Never copy
   master's tree into a single-parent commit, and **never rebase**: rewriting
   history dismisses the approvals the PR already has. A repo-local guide does
   not override this — `carespace-admin/CLAUDE.md` prescribes rebase +
   `--force-with-lease` and calls a merge commit "a confusing squash line",
   but the fleet rule is the merge commit, and force-pushing is never allowed.
4. Resolve each conflict by intent: keep **master** on the parts unrelated to
   the PR, keep the **PR** on the files the PR actually changes. For files the
   PR never touched, take master.
5. Validate scoped (tests / lint / typecheck ratchet on what changed). In
   `carespace-ui`, a merge can move `scripts/typecheck/baseline` — re-measure it
   from the CI log after pushing.
6. Commit the merge in English (`chore: merge origin/master into <branch>`).
   Never `--no-verify`.
7. `git push` — same flags as any other push; never `--no-verify`.
8. Confirm `gh pr view <N> --json mergeable,mergeStateStatus` → `MERGEABLE` / `CLEAN`.
9. **Re-request review** — a merge commit is a new commit:
   `~/Work/ai-env/scripts/pr-rerequest-review.sh carespace-ai/<repo> <N>`.

`BLOCKED` and `UNSTABLE` are different: they arrive with `mergeable=MERGEABLE`
(a required check still pending, or a non-required check red) and need no
conflict work — the reviewer or the merge-cron handles them.

## 6. CI gates — by repo

Both primary repos split CI into light (every push) + heavy (label-gated).

### carespace-ui

- **Light (every push):** body-composition gate tests · Vitest unit (4 shards) · patch coverage · build · lint (changed files) · prettier (whole repo) · guard · policy
- **Heavy (with `ready-to-merge`):** E2E suite (affected or full scope, reported by E2E gate)
- **Required on master:** all of light + E2E gate

### carespace-admin

- **Light (every push):** unit + integration on ephemeral DB · guard · policy
- **Heavy (with `ready-to-merge`):** black-box e2e against a running server
- **Required on master:** gate, policy

### carespace-strapi (partial — gap)

- Has: `prod-carespace-strapi.yml`, `tests.yml`, `uffizzi-preview.yml`, `validate-branch-origin.yml`
- Missing: `release-please.yml`, `promote-prod.yml`, `rollback.yml`, `pr-policy.yml`
- Flag as "in transition to trunk-based" in PR comments on strapi — do NOT assume release-please or rollback work until workflows are added.

### `guard` workflow (both primary repos)

Watches `.github/`, `scripts/`, and `Dockerfile`. A PR that touches them needs:
1. The `ci-change-approved` label, AND
2. A code-owner review (Fabiano or Willian per CODEOWNERS)

Without both, `guard` stays red.

### Known gap — carespace-admin heavy suite

The heavy job needs `E2E_*` secrets and a reachable server that are not configured yet, so it fails today and `gate` with it. Until that's fixed, admin merges use the **admin bypass on gate** once light + guard + policy are green. Do not treat a red heavy as your bug unless the log says otherwise.

## 7. Labels that change CI

| Label | Repos | Effect |
|---|---|---|
| `ready-to-merge` | both | runs the heavy suite; the gate is red without it |
| `ci-change-approved` | both | lets guard pass on a PR touching `.github/`, `scripts/`, `Dockerfile` |
| `preview` | ui | builds a Uffizzi preview environment |
| `skip-e2e` | ui | escape hatch: E2E gate reports without running the suite; needs justification in PR |
| `autorelease: pending` | both | release-please bookkeeping on release PRs |
| `autorelease: tagged` | both | relabel after creating the release |

## 8. DEV deploys (auto on merge to master)

Every merge to `master` triggers `staging.yml` — builds image, tags with 7-char commit SHA, pushes to carespace registry, updates DEV container app. Back-to-back merges cancel the older deploy, so DEV converges on the newest commit.

| Repo | Container app | Image repository | Typical time |
|---|---|---|---|
| carespace-admin | develop-backend | carespace-admindev:\<sha\> | 10-12 min |
| carespace-ui | DEV frontend | \<IMAGE_NAME\>:\<sha\> (DEV env var) | 6-8 min |
| carespace-strapi | (prod-carespace-strapi.yml) | per workflow | — |

After merge: check `Actions → Build & Deploy … Dev`. Green run = revision reached `Running`. Nothing manual.

## 9. Release to production (release managers)

1. **release-please** maintains one open PR per repo titled `chore(master): release X.Y.Z`. It rewrites after every merge with the changelog built from PR titles and the version computed from commit types. **Nobody picks version numbers.**
2. **Merge the release PR.** Fixes version in `package.json` and `CHANGELOG.md`. Merge itself deploys to DEV like any other.
3. **Wait for DEV** to run that commit. Admin's `promote-prod.yml` refuses to promote a SHA the DEV app is not running yet.
4. **Create the GitHub release** with tag `vX.Y.Z` on master:
   ```bash
   gh release create v1.0.2 \
     --repo carespace-ai/carespace-admin \
     --target master \
     --title v1.0.2 \
     --generate-notes
   ```
5. **Relabel** the release PR from `autorelease: pending` to `autorelease: tagged`. Until automated, release-please refuses to open the next release PR while a merged one still says `pending`.
6. **Watch `promote-prod.yml`.** Admin checks that DEV runs this exact SHA and is healthy, then builds the tag in the PRODUCTION environment and deploys; UI builds the tag and deploys. Both wait for the new revision to reach `Running`.

**Planned simplification (in review):** Removing `skip-github-release` from `release-please.yml` makes steps 2-4 collapse into the merge. Tracked at carespace-admin #961 and carespace-ui #1159 (issues #958 and #1156). Until they merge, the steps are manual.

**Who may tag:** `prod-tags` ruleset lets only the **Admins team** create, move, or delete `v*` tags. Release admin first, verify the API, then the UI. Merging a release PR is a production decision — do not merge one to "clean up the PR list".

## 10. Rollback

Redeploy a known-good image, no rebuild.

```bash
# Option A: UI — Actions → rollback.yml → Run workflow
# Option B: CLI
gh workflow run rollback.yml
# Then give it a previous v* tag or 7-character SHA in the workflow_dispatch inputs.
```

The job checks the image exists in the registry, points the production container app at it, waits for the revision to run. ~1 min.

**Pre-cutover image** is tagged `prod-baseline-2026-09-14` in both repos. Anything newer is a `v*` tag.

**Rollback is a signal, not a fix.** Open an issue, ship the fix as a normal PR, release again.

## 11. Preview environments

Put the `preview` label on a UI or admin PR. `uffizzi-preview.yml` builds a `:pr-N` image and dispatches to `carespace-uffizzi-env`, which spins up a production-like stack at `https://deployment-N-default.uffizzi.carespace.ai` with its own seeded database. Services without a PR are built from master. Removing the label or closing the PR tears it down.

## 12. Troubleshooting (common reds)

| Symptom | Cause | Fix |
|---|---|---|
| policy red | branch name, title, or missing `Closes #N` | rename the branch and reopen, edit the title, add the line |
| guard red | you touched CI or scripts | ask for `ci-change-approved` and a code-owner review |
| E2E gate / gate red, "add the ready-to-merge label" | heavy suite not requested | add the label when the PR is ready |
| commit refused by commitlint | type not in the list, upper-case subject, header >72 chars | reword; `git commit --amend` |
| push refused, "Missing credentials for role user" (ui) | pre-push E2E hook without `e2e/.env` | create `e2e/.env` from the example with shared test users |
| Prettier (whole repo) red on a file you did not touch | a generated file landed on master unformatted | add it to `.prettierignore` in your PR and say so |
| Approval disappeared after your push | stale reviews dismissed on every push | re-request review (`pr-rerequest-review.sh`) — you do that after every push anyway |
| PR stuck at `CONFLICTING` / "This branch has conflicts" | master moved past the fork-point and touched the same files | merge master into the branch (§5), resolve keeping the PR's own changes, commit, push, re-request review |
| release-please "untagged, merged release PRs outstanding" | a merged release PR still labelled `autorelease: pending` | relabel `autorelease: tagged`, rerun the workflow |
| `promote-prod.yml` refuses to promote | DEV app not running this SHA yet | wait for DEV to converge, retry |

## 13. Cheatsheet

```bash
# Start
git fetch origin
git switch -c feat/1201-kiosk-pairing origin/master

# Commit
git commit -m "feat(kiosk): pair a tablet with a 6-digit code"

# Open the PR
gh pr create --base master \
  --title "feat(kiosk): pair a tablet with a 6-digit code" \
  --body "Closes #1201

mobile-impact: none
v1-impact: none"

# Ask for the heavy suite
gh pr edit --add-label ready-to-merge

# Keep up with master (real 2-parent merge commit — never rebase: it rewrites
# history and dismisses the approvals the PR already has)
git fetch origin
git merge origin/master

# Release (release managers)
gh release create v1.0.2 --target master --title v1.0.2 --generate-notes

# Roll back
gh workflow run rollback.yml
```

## 14. When this skill must be invoked

The implementing agent must invoke `carespace-workflow` before:
- Running `git commit` (to verify the commit message format the husky hook will accept)
- Running `gh pr create` (to fill title/body/labels correctly)
- Running `gh release create` (to follow the tag + relabel sequence)
- Running `gh workflow run rollback.yml` (to know which SHA/tag to give)
- Answering any "why is CI red" question in a Carespace repo

The implementing agent must invoke `carespace-workflow` at least once per task that involves git operations; the skill's heuristics must be applied, not just remembered.
