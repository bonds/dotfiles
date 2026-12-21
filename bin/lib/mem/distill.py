"""Clustering inbox candidates and checking them against curated docs."""

from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import re

from .core import HOME, INBOX, LADDER, _STOPWORDS
from .hot import hot_uncurated
from .inbox import inbox_candidates


#
# Two checks borrowed from the memory platforms this store deliberately does
# not use (agentmemory's decay and contradiction resolution, cognee's session
# distillation): a candidate nobody promotes should not sit in the inbox
# looking current forever, and a candidate the rules already answer — or
# contradict — is cheaper to resolve now than after it becomes a second,
# conflicting rule. Both are heuristics that PRINT for a human; neither edits,
# blocks nor decides anything.

DISTILL_STALE_DAYS = 30


# Strong negations only. A polarity test that also looked for "always/must/use"
# would fire on nearly every pair, because rules are mostly affirmative; the
# useful signal is the case where exactly one side of a pair is negated.
_NEGATION = re.compile(
    r"\b(?:never|don't|dont|do not|must not|mustn't|should not|shouldn't|avoid|"
    r"refuse|forbid|forbidden|disable|no longer|stop)\b",
    re.IGNORECASE,
)


def inbox_date(line: str) -> dt.date | None:
    """The `- [YYYY-MM-DD HH:MM]` stamp, if the line carries one."""
    match = re.match(r"- \[(\d{4}-\d{2}-\d{2})", line)
    if not match:
        return None
    try:
        return dt.date.fromisoformat(match.group(1))
    except ValueError:
        return None


def rule_paths() -> list[pathlib.Path]:
    """The documents a candidate must not contradict.

    MEM_RULES (colon-separated files or skill directories) exists so the test
    suite can check the heuristic against fixtures instead of whatever the
    machine's real rules happen to say this week.
    """
    override = os.environ.get("MEM_RULES")
    if override:
        paths: list[pathlib.Path] = []
        for part in override.split(":"):
            candidate = pathlib.Path(part).expanduser()
            if candidate.is_dir():
                paths.extend(sorted(candidate.glob("*/SKILL.md")))
            elif candidate.exists():
                paths.append(candidate)
        return paths
    paths = [HOME / "AGENTS.md", HOME / "DECISIONS.md"]
    paths += sorted((HOME / ".config" / "nix" / "agent-skills").glob("*/SKILL.md"))
    return [p for p in paths if p.exists()]


# Two-letter words that are English glue, not vocabulary. Without this, `rg`,
# `fd`, `pi` and `ls` — the actual subject of half the rules in AGENTS.md —
# would be dropped along with `is` and `to`, and a candidate about `rg` would
# match nothing at all.
_NOISE = {
    "is", "in", "it", "to", "of", "on", "or", "at", "as", "be", "by", "do",
    "if", "no", "so", "up", "us", "we", "an", "my", "me", "am", "not", "now",
}


def content_words(text: str) -> set[str]:
    """Words worth matching on: lower-case, long enough, not glue."""
    return {
        word
        for word in re.findall(r"[a-z0-9][a-z0-9._/+-]*", text.lower())
        if len(word) > 2 or (len(word) == 2 and word not in _NOISE)
        if word not in _STOPWORDS
    }


def rule_lines() -> list[dict]:
    """Every line of every rule document, once, with its content words."""
    lines: list[dict] = []
    for path in rule_paths():
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        label = str(path).replace(str(HOME), "~")
        in_frontmatter = False
        for number, raw in enumerate(text.splitlines(), 1):
            line = raw.strip()
            if line == "---":
                # SKILL.md frontmatter is metadata, not a rule.
                in_frontmatter = not in_frontmatter
                continue
            if in_frontmatter or not line:
                continue
            words = content_words(line)
            if len(words) < 2:
                continue
            lines.append(
                {
                    "file": label,
                    "line": number,
                    "text": line if len(line) <= 140 else line[:139] + "…",
                    "words": words,
                    "negated": bool(_NEGATION.search(line)),
                }
            )
    return lines


# A word that appears in more rule lines than this is the corpus's vocabulary,
# not its subject. Two shared words is a low bar only if they are distinctive:
# without this, "connection", "response" and "session" made 23 of 28 real inbox
# candidates look like contradictions, which is worse than no check at all.
DISTINCT_DF = 3


def rule_stats(corpus: list[dict]) -> dict[str, int]:
    """How many rule lines each word appears in."""
    df: dict[str, int] = {}
    for rule in corpus:
        for word in rule["words"]:
            df[word] = df.get(word, 0) + 1
    return df


def related_rules(
    words: set[str],
    negated: bool,
    corpus: list[dict],
    df: dict[str, int],
    limit: int = 2,
) -> list[dict]:
    """Existing rule lines that share DISTINCTIVE vocabulary with a candidate.

    A pair whose negation polarity differs is labelled a possible contradiction
    and sorted first, because that is the case where promoting the candidate
    would leave two rules that disagree.
    """
    scored = []
    for rule in corpus:
        shared = words & rule["words"]
        distinct = sorted(w for w in shared if df.get(w, 0) <= DISTINCT_DF)
        if len(distinct) < 2:
            continue
        scored.append((len(distinct), rule["negated"] != negated, rule, distinct))
    scored.sort(key=lambda item: (not item[1], -item[0]))
    return [
        {
            "file": rule["file"],
            "line": rule["line"],
            "text": rule["text"],
            "shared": distinct,
            "contradicts": contradicts,
        }
        for _, contradicts, rule, distinct in scored[:limit]
    ]


def distill_rows(cands, stale_days: int, corpus: list, df: dict) -> list:
    """Every candidate, aged, with the rules it may repeat or contradict.

    Shared by the audit and the brief so "stale", "contradicting" and "covered"
    mean the same thing in both — two definitions would drift.
    """
    today_date = dt.date.today()
    rows = []
    for line in cands:
        date = inbox_date(line)
        age = (today_date - date).days if date else None
        words = content_words(line)
        rows.append(
            {
                "line": line,
                "date": date.isoformat() if date else None,
                "age_days": age,
                "stale": age is not None and age > stale_days,
                "related": related_rules(words, bool(_NEGATION.search(line)), corpus, df),
            }
        )
    return rows


def distill_counts(rows: list) -> dict:
    """The numbers a report or a badge can carry, from the same rows."""
    clashes = [r for r in rows if any(x["contradicts"] for x in r["related"])]
    covered = [r for r in rows if r["related"] and r not in clashes]
    ages = [r["age_days"] for r in rows if r["age_days"] is not None]
    return {
        "count": len(rows),
        "oldest_days": max(ages) if ages else None,
        "stale": sum(1 for r in rows if r["stale"]),
        "contradicting": len(clashes),
        "covered": len(covered),
    }


def distill_summary(counts: dict, stale_days: int) -> str:
    age = f", oldest {counts['oldest_days']}d" if counts["oldest_days"] is not None else ""
    return (
        f"{counts['count']} candidate(s){age}; {counts['stale']} stale (>{stale_days}d), "
        f"{counts['contradicting']} contradicting, {counts['covered']} already covered"
    )


def distill_stats() -> dict:
    """The audit's counts for the real inbox, without printing anything."""
    cands = inbox_candidates()
    if not cands:
        return {"count": 0, "oldest_days": None, "stale": 0, "contradicting": 0, "covered": 0}
    corpus = rule_lines()
    return distill_counts(distill_rows(cands, DISTILL_STALE_DAYS, corpus, rule_stats(corpus)))


def hot_missing_clause(missing: list[dict]) -> str:
    """One clause for a report line; nothing at all when there is no miss."""
    if not missing:
        return ""
    return (f"; {len(missing)} repeated question(s) with no curated answer "
            f"(top: {missing[0]['query']!r}, {missing[0]['n']}x)")


def print_hot_missing(missing: list[dict]) -> None:
    if not missing:
        return
    print(f"\n{len(missing)} repeated question(s) with no curated answer — a question "
          "asked twice is the one case where a distilled answer pays for itself:")
    for row in missing:
        print(f"  {row['n']}x  \"{row['query']}\"  ({row['sessions']} session(s))")


def cmd_distill(args) -> int:
    cands = inbox_candidates()
    missing = hot_uncurated()
    if not cands:
        if getattr(args, "summary", False):
            print("0 candidate(s) — the inbox is empty" + hot_missing_clause(missing))
        else:
            print(f"mem: inbox is empty ({INBOX}) — nothing to distill")
            print_hot_missing(missing)
        return 0
    stale_days = getattr(args, "stale_days", DISTILL_STALE_DAYS)
    corpus = [] if getattr(args, "no_check", False) else rule_lines()
    df = rule_stats(corpus)
    rows = distill_rows(cands, stale_days, corpus, df)
    if getattr(args, "json", False):
        print(json.dumps({"stale_days": stale_days, "candidates": rows,
                          "repeated_uncurated": missing}, indent=2))
        return 0

    counts = distill_counts(rows)
    if getattr(args, "summary", False):
        # One line, for a report or a badge: the counts are the part that fits,
        # and the per-candidate detail is one `mem distill` away.
        print(distill_summary(counts, stale_days) + hot_missing_clause(missing))
        return 0

    print(f"{counts['count']} candidate(s) in {INBOX}")
    if counts["stale"]:
        print(
            f"{counts['stale']} stale (older than {stale_days}d) — promote or drop, "
            "an unresolved line should not look current forever"
        )
    if counts["contradicting"]:
        print(f"{counts['contradicting']} may contradict a rule that already exists — "
              "read those first")
    if counts["covered"]:
        print(f"{counts['covered']} may already be covered by a rule — "
              "check before adding a second one")
    print()
    for row in rows:
        print(row["line"])
        if row["stale"]:
            print(f"    STALE  {row['age_days']}d unresolved")
        for rel in row["related"]:
            label = "CONTRADICTS?" if rel["contradicts"] else "COVERED?"
            print(f"    {label:12} {rel['file']}:{rel['line']}  {rel['text']}")
    print_hot_missing(missing)
    print("\n" + LADDER)
    print("\nWhen done: delete the lines you promoted (do not edit them).")
    return 0
