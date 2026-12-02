#!/usr/bin/env python3
"""scripts/validate-review.py — gate a reviewer-agent output before posting.

The reviewer's markdown body is posted verbatim as a GitHub PR review, so a
body that breaks the documented contract (wrong heading level, missing area
tag, pt-BR prose, verdict/severity contradiction) reaches the PR author and
has to be dismissed and reposted. This script is the mechanical pre-post gate
that catches those classes before anything is published.

The contract it enforces is the one documented in
`scripts/cron-review-pr.template.md` (OUTPUT REQUIREMENTS) and repeated in
each reviewer agent's "Output format" block:

  1. non-empty body, within GitHub's review-body limit
  2. the first content line is the h2 title `## Review: <scope> [<area>]`,
     with no leading blank line or preamble before it
  3. the title carries no unresolved `<scope>` / `<area>` placeholder
  4. the area tag is canonical (`backend` / `frontend`) or absent, matching the
     reviewer's area (absent for the universal reviewer)
  5. the body is English-only (no pt-BR prose)
  6. exactly one verdict line `## VERDICT: PASS|FAIL`, as the last content line
  7. severity labels are bold list labels (never headings) and no severity
     section is empty
  8. severity and verdict agree (>=1 BLOCKER/MAJOR/MINOR => FAIL; FAIL =>
     >=1 BLOCKER/MAJOR/MINOR)
  9. no meta-noise sections (Repo/Stack/Conventions/Workspace deltas/Verdict
     rule/Skills called) and no h1 anywhere
 10. the title and the verdict are the only h2 headings; sub-sections are h3
 11. the ADR severity floor: when the PR carries an ADR, a finding located
     in that ADR file is never NIT — it is MINOR or higher (opt-in, via
     --adr-file; the caller resolves the PR's ADR files)

Usage:
  validate-review.py <file> [--area backend|frontend] [--universal]
                     [--adr-file PATH ...]

Exit codes:
  0 — body satisfies the contract
  1 — body violates it (reasons on stdout, one per line)
  2 — usage error

The validator never rewrites the body. A failing body must be re-asked from
the reviewer child (see the template's resilience notes), not patched.

Area tag: the by-area reviewer agents (`reviewer-backend`,
`reviewer-frontend`) document `## Review: <scope> [<area>]` with a canonical
tag. The universal `reviewer` agent documents `## Review: <scope>` with no
tag, and its reviews cover repos that are neither backend nor frontend
(carespace-skills). Inventing a tag outside the canonical vocabulary is the
drift this check exists to stop — measured on 2026-11-07, bodies carrying
`[skills]` and `[tooling]` were posted on carespace-skills#15/#16.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# GitHub truncates review bodies past this size.
MAX_BODY_CHARS = 65536

# Canonical area vocabulary. `scripts/review-layouts-preview.html` and the
# by-area reviewer agents document exactly these two tags.
CANONICAL_AREAS = ("backend", "frontend")

SEVERITIES = ("BLOCKER", "MAJOR", "MINOR", "NIT")
BLOCKING_SEVERITIES = ("BLOCKER", "MAJOR", "MINOR")

TITLE_RE = re.compile(
    r"^## Review: (?P<scope>.+?)"
    r"(?: \[(?P<area>[A-Za-z][A-Za-z0-9_-]*)\])?$"
)
VERDICT_RE = re.compile(r"^## VERDICT: (?P<verdict>PASS|FAIL)$")
ANY_VERDICT_HEADING_RE = re.compile(r"^#{1,6}\s*VERDICT\b", re.IGNORECASE)
SEVERITY_LABEL_RE = re.compile(r"^\*\*(?P<sev>BLOCKER|MAJOR|MINOR|NIT)\*\*")
# The finding text may sit on the label's own line (canonical agent format) or
# follow it inline (`**MAJOR** — the migration drops tenant_id`). Both forms
# carry the same severity, so the label must be recognized either way.
SEVERITY_INLINE_RE = re.compile(
    r"^\*\*(?P<sev>BLOCKER|MAJOR|MINOR|NIT)\*\*\s*(?P<rest>\S.*)$"
)
SEVERITY_HEADING_RE = re.compile(r"^#{1,6}\s*(?P<sev>BLOCKER|MAJOR|MINOR|NIT)\b")
# A file path in a finding's locus: `docs/adr/0003-x.md`, `src/app.ts`,
# `prisma/schema.prisma`. The leading `(?<![\w/.-])` keeps the match from
# starting mid-token, so `xdocs/adr/y.md` is not read as `docs/adr/y.md`.
PATH_RE = re.compile(r"(?<![\w/.-])([\w.-]+(?:/[\w.-]+)*\.[A-Za-z0-9]+)")
BULLET_RE = re.compile(r"^\s*[-*+]\s+")
H1_RE = re.compile(r"^#\s+\S")
# Only the title and the verdict may be h2; sub-sections are h3. `^##\s` does not
# match `###` (the third character is '#', not whitespace).
H2_RE = re.compile(r"^##\s+\S")
# The literal placeholders the reviewer is told to replace. Copying them into
# the title is the documented failure the dispatcher test guards against.
PLACEHOLDER_RE = re.compile(r"<(scope|area)\b", re.IGNORECASE)
META_SECTION_RE = re.compile(
    r"^#{1,6}\s*(Repo|Stack|Conventions|Conventions used|Workspace deltas|"
    r"Verdict rule|Verdict Rule|Skills called|Skills Called|ai-env review)\b",
    re.IGNORECASE,
)

# Portuguese markers. The reviewer agents reason in pt-BR but the posted body
# is English-only, so pt-BR prose in the body is a real defect. Calibrated
# against the bodies actually posted in 2026-10/11 (zero hits on valid ones).
PT_HIGH_SIGNAL = (
    "não", "nao", "código", "codigo", "arquivo", "revisão", "revisao",
    "padrão", "padrao", "função", "funcao", "variável", "variavel",
    "necessário", "necessario", "implementação", "implementacao",
    "deveria", "está", "estão", "então", "portanto", "também", "tambem",
    "correção", "correcao", "verificação", "verificacao", "configuração",
    "atualizado", "execução", "execucao", "comportamento", "operação",
    "operação", "são", "sao", "isso", "essa", "esse", "aqui", "apenas",
    "somente", "parcialmente",
)
PT_LOW_SIGNAL = ("é", "ó", "ã", "õ", "ç", "ê", "â")

# A token adjacent to path characters is an identifier, not prose.
_PATH_CHARS = "/_-"


def mask_fences(text: str) -> list[str]:
    """Return the text's lines with fenced-code content blanked out.

    Headings inside a code fence are examples, not structure, so they must not
    trip the heading checks. Line count is preserved to keep error messages
    pointing at the right line.
    """
    out: list[str] = []
    fence: str | None = None
    for line in text.splitlines():
        stripped = line.strip()
        if fence is None:
            if stripped.startswith("```") or stripped.startswith("~~~"):
                fence = stripped[:3]
                out.append("")
                continue
            out.append(line)
        else:
            out.append("")
            if stripped.startswith(fence):
                fence = None
    return out


def is_path_adjacent(text: str, start: int, end: int) -> bool:
    """True when the match sits inside an identifier/path rather than prose."""
    before = text[start - 1] if start > 0 else ""
    after = text[end] if end < len(text) else ""
    if before in _PATH_CHARS or before == ".":
        return True
    if after in _PATH_CHARS:
        return True
    if after == "." and re.match(r"\.[A-Za-z0-9_]", text[end:]):
        return True
    return False


def find_pt_hits(text: str) -> list[tuple[str, int]]:
    """Return (token, count) for Portuguese markers found outside identifiers."""
    hits: dict[str, int] = {}
    for token in PT_HIGH_SIGNAL + PT_LOW_SIGNAL:
        pattern = re.compile(rf"(?<![A-Za-zÀ-ÿ]){re.escape(token)}(?![A-Za-zÀ-ÿ])")
        count = 0
        for match in pattern.finditer(text):
            if is_path_adjacent(text, match.start(), match.end()):
                continue
            count += 1
        if count:
            hits[token] = count
    return sorted(hits.items())


def severity_sections(masked: list[str]) -> dict[str, list[str]]:
    """Map each severity label to the content lines under it."""
    sections: dict[str, list[str]] = {}
    current: str | None = None
    for line in masked:
        label = SEVERITY_LABEL_RE.match(line)
        if label:
            current = label.group("sev")
            sections.setdefault(current, [])
            inline = SEVERITY_INLINE_RE.match(line)
            if inline:
                # `**MAJOR** — text`: the finding text is on the label's line.
                sections[current].append(inline.group("rest"))
            continue
        if current is None:
            continue
        if line.strip().startswith("#"):
            current = None
            continue
        sections[current].append(line)
    return sections


def has_content(lines: list[str]) -> bool:
    return any(line.strip() for line in lines)


def normalize_path(path: str) -> str:
    """Strip a leading `./` and any trailing punctuation from a path token."""
    cleaned = path.strip().strip("`").rstrip(".,;:")
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    return cleaned


def finding_locus(line: str) -> str | None:
    """Return the file path a finding points at, or None when it has none.

    The reviewer's output format puts the locus first: `- path/to/file.ext:42
    — what/why`. The first path in the line IS the locus; a later path is
    prose (e.g. "the ADR docs/adr/0003-x.md says X but the code does Y" is a
    finding about `src/foo.ts`, not about the ADR).
    """
    match = PATH_RE.search(line)
    return normalize_path(match.group(1)) if match else None


def is_adr_locus(locus: str, adr_files: list[str]) -> bool:
    """True when `locus` points at one of the PR's ADR files."""
    for adr in adr_files:
        adr_norm = normalize_path(adr)
        if not adr_norm:
            continue
        if locus == adr_norm or locus.endswith("/" + adr_norm):
            return True
        # The reviewer may cite the ADR by its file name alone
        # (`0003-adr-ships-with-its-change.md`). The ADR file names always
        # start with the 4-digit number, so a bare-name match is unambiguous.
        if "/" not in locus and locus == adr_norm.rsplit("/", 1)[-1]:
            return True
    return False


def adr_floor_problems(sections: dict[str, list[str]], adr_files: list[str]) -> list[str]:
    """Reject NIT findings located in an ADR file carried by the PR.

    The ADR is the durable decision record: the merge gate parses it
    (`scripts/adr-acceptance-check.sh`) and the human deciders accept THAT
    file. A NIT there does not block PASS, so the inconsistency would ship
    silently — hence the floor: in an ADR, every defect is MINOR or higher.
    """
    problems: list[str] = []
    for line in sections.get("NIT", []):
        locus = finding_locus(line)
        if not locus:
            continue
        if is_adr_locus(locus, adr_files):
            problems.append(
                f"finding in '{locus}' is graded NIT, but this PR carries an ADR: "
                "a defect in the ADR file is MINOR or higher — it blocks PASS. "
                "Re-grade it as MINOR (the validator never rewrites a body)"
            )
    return problems


def validate(
    text: str,
    expected_area: str | None = None,
    universal: bool = False,
    adr_files: list[str] | None = None,
) -> list[str]:
    """Return the list of contract violations; empty means the body is valid.

    `expected_area` is the area the reviewer is specialized in ("backend" /
    "frontend") and `universal` marks the area-agnostic reviewer. Both left
    unset means the caller does not know the reviewer's area, and the area
    tag is then checked for vocabulary only, not for presence or absence.

    `adr_files` is the list of ADR files the PR carries. When it is non-empty
    the ADR severity floor applies: a NIT whose locus is one of those files
    is a contract violation (it must be MINOR or higher).
    """
    problems: list[str] = []

    if not text.strip():
        return ["body is empty"]

    if len(text) > MAX_BODY_CHARS:
        problems.append(
            f"body is {len(text)} chars, over GitHub's {MAX_BODY_CHARS}-char limit"
        )

    masked = mask_fences(text)

    content_idx = [i for i, line in enumerate(masked) if line.strip()]
    if not content_idx:
        return problems + ["body has no content"]

    # 2. Title.
    title_idx = content_idx[0]
    first = masked[title_idx]
    title = TITLE_RE.match(first)
    if title_idx != 0:
        problems.append(
            f"line {title_idx + 1}: the title must be the FIRST line of the body; "
            f"a leading blank line or a preamble before it is not allowed"
        )
    if not title:
        if re.match(r"^#\s", first) and not re.match(r"^##\s", first):
            problems.append(
                f"line {title_idx + 1}: title must be h2 (`## Review: ...`), got h1"
            )
        elif re.match(r"^###+\s", first):
            problems.append(
                f"line {title_idx + 1}: title must be h2 (`## Review: ...`), got h3+"
            )
        else:
            problems.append(
                f"line {title_idx + 1}: first line must be the h2 title "
                f"`## Review: <scope>` (optionally `## Review: <scope> [<area>]`), "
                f"got: {first.strip()[:80]!r}"
            )
    else:
        placeholder = PLACEHOLDER_RE.search(first)
        if placeholder:
            problems.append(
                f"line {title_idx + 1}: title contains the literal placeholder "
                f"{placeholder.group(0)!r}; replace it with a concrete scope "
                f"(PR number, file path, or commit range)"
            )
        area = title.group("area")
        if area is None:
            # The universal reviewer documents a tag-less title; an area-specific
            # reviewer must carry its tag.
            if expected_area:
                problems.append(
                    f"line {title_idx + 1}: title is missing the area tag; "
                    f"this reviewer is area-specific and must write "
                    f"`## Review: <scope> [{expected_area}]`"
                )
        else:
            area = area.lower()
            if area not in CANONICAL_AREAS:
                problems.append(
                    f"line {title_idx + 1}: area tag [{area}] is not canonical; "
                    f"expected one of {', '.join(CANONICAL_AREAS)}, or no tag at all "
                    "for the universal reviewer"
                )
            elif universal:
                problems.append(
                    f"line {title_idx + 1}: title carries the area tag [{area}], but "
                    f"this reviewer is the universal reviewer, whose title is "
                    f"`## Review: <scope>` with no tag"
                )
            if expected_area and area != expected_area:
                problems.append(
                    f"line {title_idx + 1}: area tag [{area}] does not match the "
                    f"reviewer's area [{expected_area}]"
                )

    # 8. No h1 and no meta-noise sections.
    for i, line in enumerate(masked):
        if H1_RE.match(line):
            problems.append(
                f"line {i + 1}: h1 heading is not allowed; the title is the only "
                "top-level heading and it is h2"
            )
        meta = META_SECTION_RE.match(line)
        if meta:
            problems.append(
                f"line {i + 1}: meta-noise section {meta.group(1)!r} is not allowed"
            )

    # 8b. Only the title and the verdict are h2. Sub-sections are h3, so an
    # extra `## Section` is a level the contract does not allow.
    verdict_line_nums = {i for i in range(len(masked)) if VERDICT_RE.match(masked[i])}
    for i, line in enumerate(masked):
        if not H2_RE.match(line) or i == title_idx or i in verdict_line_nums:
            continue
        heading = line.lstrip("#").strip()
        problems.append(
            f"line {i + 1}: h2 section {heading!r} is not allowed; the title and "
            "the verdict are the only h2 headings, sub-sections use h3 (`###`)"
        )

    # 6. Severity labels must be bold labels, not headings.
    for i, line in enumerate(masked):
        sev_heading = SEVERITY_HEADING_RE.match(line)
        if sev_heading:
            problems.append(
                f"line {i + 1}: severity {sev_heading.group('sev')} must be a bold "
                "label (`**MAJOR**`), not a heading"
            )

    # 5. Verdict.
    verdict_lines = [
        i for i, line in enumerate(masked) if VERDICT_RE.match(line)
    ]
    for i, line in enumerate(masked):
        if ANY_VERDICT_HEADING_RE.match(line) and not VERDICT_RE.match(line):
            problems.append(
                f"line {i + 1}: verdict must be exactly `## VERDICT: PASS` or "
                "`## VERDICT: FAIL` (h2)"
            )
    if not verdict_lines:
        problems.append("no `## VERDICT: PASS` / `## VERDICT: FAIL` line found")
    else:
        if len(verdict_lines) > 1:
            problems.append(
                f"{len(verdict_lines)} verdict lines found; exactly one is allowed"
            )
        verdict = VERDICT_RE.match(masked[verdict_lines[0]]).group("verdict")
        last = content_idx[-1]
        if verdict_lines[0] != last:
            problems.append(
                f"line {last + 1}: verdict must be the last content line of the body"
            )
        # 7. Severity/verdict agreement.
        sections = severity_sections(masked)
        blocking = [
            sev for sev in BLOCKING_SEVERITIES if has_content(sections.get(sev, []))
        ]
        if blocking and verdict != "FAIL":
            problems.append(
                f"verdict is PASS but {', '.join(blocking)} findings are present; "
                "the verdict is binary for those tiers"
            )
        if verdict == "FAIL" and not blocking:
            problems.append(
                "verdict is FAIL but no BLOCKER/MAJOR/MINOR finding is present; "
                "NIT alone does not block PASS"
            )

    # 6. Empty severity sections.
    sections = severity_sections(masked)
    for sev, lines in sections.items():
        if not has_content(lines):
            problems.append(
                f"severity {sev} has no finding under it; remove the label or add the finding"
            )

    # 11. ADR severity floor (opt-in: only when the PR carries an ADR).
    if adr_files:
        problems.extend(adr_floor_problems(sections, adr_files))

    # 4. English only.
    hits = find_pt_hits(text)
    high = {t: c for t, c in hits if t in PT_HIGH_SIGNAL}
    low = {t: c for t, c in hits if t in PT_LOW_SIGNAL}
    if high or sum(low.values()) >= 3:
        detail = ", ".join(f"{t}×{c}" for t, c in sorted(high.items()))
        if low and sum(low.values()) >= 3:
            detail = (detail + ", " if detail else "") + ", ".join(
                f"{t}×{c}" for t, c in sorted(low.items())
            )
        problems.append(
            f"body is not English-only; Portuguese markers found: {detail}"
        )

    return problems


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", help="review body file, or - for stdin")
    parser.add_argument(
        "--area",
        choices=CANONICAL_AREAS,
        help="require this area tag (use for area-specific reviewers)",
    )
    parser.add_argument(
        "--universal",
        action="store_true",
        help="the reviewer is area-agnostic; its title must carry no area tag",
    )
    parser.add_argument(
        "--adr-file",
        action="append",
        default=[],
        dest="adr_files",
        metavar="PATH",
        help=(
            "an ADR file carried by the PR (repeatable). When given, a NIT "
            "whose locus is one of these files is a violation: a defect in "
            "the ADR is MINOR or higher."
        ),
    )
    args = parser.parse_args(argv[1:])

    if args.file == "-":
        text = sys.stdin.read()
    else:
        path = Path(args.file)
        if not path.is_file():
            print(f"✗ review body file not found: {path}", file=sys.stderr)
            return 2
        text = path.read_text(encoding="utf-8", errors="replace")

    problems = validate(text, args.area, args.universal, args.adr_files)
    if problems:
        print(f"✗ invalid review body ({len(problems)} problem(s)):")
        for problem in problems:
            print(f"  - {problem}")
        return 1

    print("✓ review body satisfies the output contract")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
