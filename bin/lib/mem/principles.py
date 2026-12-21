"""Clustering summaries into principle proposals and auditing them."""

from __future__ import annotations

import datetime as dt
import json
import pathlib
import re

from .archive import write_atomic
from .core import (
    HOME,
    PRINCIPLES,
    RAW_DIR,
    SUMMARIES,
    _DOC_ENV,
    _STOPWORDS,
    die,
    dotfiles_edit_checkout,
    git_toplevel,
    learnings_root,
    today,
)
from .summarize import SUMMARY_MODEL, chat, deepinfra_key, summary_cost


MAX_PRINCIPLES = 3


PRINCIPLE_PROMPT = """The summaries below come from separate sessions that share \
one signal (an error signature, a file, or a command). Several may describe the
same underlying lesson.

Propose at most 3 durable principles this evidence supports.

For each, output exactly:
### <short-kebab-id>
**Statement**: one or two sentences, imperative, addressed to a future agent.
**Applies when**: the conditions where this helps — task type, harness, path globs.
**Evidence**: one anchor per supporting claim, as
`session://<harness>/<session-id>#turn-N`, using only turn numbers that appear
in the summaries below.
**Suggested rung**: agents-md | skill | hook | automation — and one clause on why.

Rules:
- A principle with no supporting evidence is not a principle; drop it.
- Restate nothing the summaries do not support.
- If the signal is shared but teaches nothing durable, reply exactly NO PRINCIPLE."""


# Signals that cluster by *tooling* rather than by cause: every session runs git,
# and "traceback" names a thousand different bugs. A principle derived from them
# would be mush, so they are excluded rather than ranked low.
_GENERIC_SIGNALS = {
    "file:~", "file:~/.config", "file:~/.config/nix",
    "cmd:ls", "cmd:cat", "cmd:cd", "cmd:echo", "cmd:git", "cmd:rg", "cmd:grep",
    "cmd:sed", "cmd:awk", "cmd:find", "cmd:fd", "cmd:head", "cmd:tail", "cmd:wc",
    "error:webfetch failed", "error:traceback (most recent call last):",
}


_SIGNAL_RANK = {"error": 0, "file": 1, "cmd": 2}


def normalize_signal(kind: str, dst: str) -> str:
    dst = dst.strip()
    home = str(pathlib.Path.home())
    if dst.startswith(home):
        dst = "~" + dst[len(home):]
    if kind == "command":
        return "cmd:" + (dst.split() or [""])[0][:40]
    if kind == "file":
        return "file:" + dst[:120]
    return "error:" + re.sub(r"\s+", " ", dst.lower())[:120]


def load_summaries() -> list:
    out = []
    for path in sorted(SUMMARIES.rglob("*.md")):
        text = path.read_text()
        # The file opens with "---", so partition on the opening delimiter alone
        # would return an empty meta and swallow the real body.
        rest = text[3:] if text.startswith("---") else text
        meta, _, body = rest.partition("---")
        fields = {}
        for line in meta.splitlines():
            if ":" in line:
                key, _, value = line.partition(":")
                fields[key.strip()] = value.strip()
        if fields.get("declined") == "true":
            continue
        session = fields.get("session")
        if not session:
            continue
        out.append({
            "harness": fields.get("harness", path.parent.name),
            "session": session,
            "turns": fields.get("turns", "0"),
            "body": body.strip(),
        })
    return out


def session_signals(harness: str, session: str) -> set:
    found = list((RAW_DIR / "sessions").glob(f"{harness}/*/*/{session}/edges.jsonl"))
    if not found:
        return set()
    signals = set()
    for line in found[0].read_text().splitlines():
        if not line.strip():
            continue
        edge = json.loads(line)
        signals.add(normalize_signal(edge["kind"], edge["dst"]))
    return signals


def build_clusters(min_sessions: int = 2) -> list:
    summaries = load_summaries()
    by_signal: dict = {}
    for summary in summaries:
        for signal in session_signals(summary["harness"], summary["session"]):
            by_signal.setdefault(signal, []).append(summary)

    clusters = [(signal, members) for signal, members in by_signal.items()
                if len(members) >= min_sessions and signal not in _GENERIC_SIGNALS]
    # Specific failures first: an error signature shared by several sessions is
    # the strongest evidence of a repeated lesson; a file or a command shared by
    # several is usually just "this is the project I was working in".
    clusters.sort(key=lambda c: (_SIGNAL_RANK.get(c[0].split(":", 1)[0], 9),
                                 -len(c[1])))

    # Drop clusters that are subsets of a larger one: the same sessions would be
    # sent to the model twice and produce duplicate principles.
    kept = []
    for signal, members in clusters:
        if any(set(m["session"] for m in members) <= set(m["session"] for m in other)
               for _, other in kept):
            continue
        kept.append((signal, members))
    return kept


def curated_corpus() -> list:
    """The documents a proposal should be checked against before review."""
    roots = [HOME / "AGENTS.md", HOME / "DECISIONS.md"]
    roots += sorted((HOME / ".config" / "nix" / "agent-skills").glob("*/SKILL.md"))
    # Learnings: the same roots as learning_corpus(), so an audit from a repo
    # checkout, the edit tree, or a MEM_DOCS fixture sees the docs it asks about.
    if _DOC_ENV:
        roots += sorted(pathlib.Path(_DOC_ENV).glob("*.md"))
    else:
        learn_dirs = [root / "docs" / "learnings"
                      for root in (git_toplevel(), dotfiles_edit_checkout())
                      if root is not None]
        learn_dirs.append(learnings_root())
        for learn_dir in dict.fromkeys(learn_dirs):
            roots += sorted(learn_dir.glob("*.md"))
    corpus = []
    for path in roots:
        if not path.exists() or path.name == "README.md":
            continue
        try:
            corpus.append((str(path).replace(str(HOME), "~"), path.read_text().lower()))
        except OSError:
            continue
    return corpus


def key_terms(text: str, limit: int = 10) -> list:
    words = re.findall(r"[a-z][a-z0-9_-]{3,}", text.lower())
    seen, terms = set(), []
    for word in sorted(words, key=len, reverse=True):
        if word in _STOPWORDS or word in seen:
            continue
        seen.add(word)
        terms.append(word)
        if len(terms) >= limit:
            break
    return terms


def documentation_hit(statement: str, corpus: list) -> tuple:
    """Best matching curated doc and how many of the statement's key terms it holds."""
    terms = key_terms(statement)
    if not terms:
        return (None, 0, 0)
    best, best_hits = None, 0
    for path, text in corpus:
        hits = sum(1 for term in terms if term in text)
        if hits > best_hits:
            best, best_hits = path, hits
    return (best, best_hits, len(terms))


def audit_proposals(path: pathlib.Path) -> int:
    blocks = re.split(r"(?m)^### ", path.read_text())[1:]
    corpus = curated_corpus()
    statements = []
    print(f"{len(blocks)} proposal(s) checked against {len(corpus)} curated document(s)\n")
    rows = []
    for block in blocks:
        ident = block.splitlines()[0].strip()
        match = re.search(r"\*\*Statement\*\*:\s*(.+)", block)
        statement = match.group(1).strip() if match else ""
        statements.append((ident, statement))
        where, hits, total = documentation_hit(statement, corpus)
        share = hits / total if total else 0
        verdict = "documented" if (hits >= 3 and share >= 0.5) else "new"
        rows.append((verdict, ident, hits, total, where))
    for verdict, ident, hits, total, where in sorted(rows):
        mark = "DOC " if verdict == "documented" else "NEW "
        print(f"  {mark} {ident[:52]:52} {hits}/{total} terms  {where or ''}")

    # The same lesson proposed twice is also a duplicate, even when neither copy
    # is documented yet.
    print()
    duplicate_pairs = 0
    for i in range(len(statements)):
        for j in range(i + 1, len(statements)):
            a, b = set(key_terms(statements[i][1])), set(key_terms(statements[j][1]))
            if not a or not b:
                continue
            shared = len(a & b) / min(len(a), len(b))
            if shared >= 0.5:
                duplicate_pairs += 1
                print(f"  DUP {statements[i][0][:40]:40} ~ {statements[j][0][:40]:40} ({shared:.0%})")
    new = sum(1 for r in rows if r[0] == "new")
    print(f"\nmem: {new} new, {len(rows) - new} already documented, {duplicate_pairs} overlapping pair(s)")
    return 0


_STATUS_LINE = re.compile(r"(?m)^\*\*Status\*\*:[^\n]*\n?")


_STATUS_VALUE = re.compile(r"(?m)^\*\*Status\*\*:\s*(\S+)")


def principle_sections(text: str) -> list:
    """(slug, section) for each proposal in a proposal file."""
    parts = re.split(r"(?m)^### ", text)[1:]
    return [(part.splitlines()[0].strip(), part) for part in parts if part.strip()]


def principle_status(section: str) -> str:
    match = _STATUS_VALUE.search(section)
    return match.group(1).strip() if match else "proposed"


def principles_summary() -> dict:
    """Counts from the newest proposal file, for the brief and `doctor`.

    Proposals were generated once, on 2026-10-26, and nothing could record that
    one had been promoted — so a file of 24 candidates could only be read whole
    or regenerated whole, and neither happened. A status line per proposal is
    what makes "24 proposed, 0 reviewed (40d)" sayable.
    """
    out = {"file": None, "total": 0, "proposed": 0, "promoted": 0,
           "rejected": 0, "days": None}
    files = sorted(PRINCIPLES.glob("proposed-*.md"))
    if not files:
        return out
    newest = files[-1]
    out["file"] = newest.name
    try:
        out["days"] = (dt.date.today()
                       - dt.date.fromisoformat(newest.stem.split("-", 1)[1])).days
    except (OSError, ValueError, IndexError):
        pass
    try:
        text = newest.read_text(errors="replace")
    except OSError:
        return out
    for _slug, section in principle_sections(text):
        out["total"] += 1
        status = principle_status(section)
        if status.startswith("promoted"):
            out["promoted"] += 1
        elif status.startswith("rejected"):
            out["rejected"] += 1
        else:
            out["proposed"] += 1
    return out


def carry_status(block: str, previous: dict) -> str:
    """Re-insert a decided status after regenerating the same slug."""
    def repl(match):
        slug = match.group(1).strip()
        status = previous.get(slug)
        if not status:
            return match.group(0)
        return f"### {slug}\n**Status**: {status}\n"

    return re.sub(r"(?m)^### (.+?)[ \t]*$", repl, block)


def mark_principle(path: pathlib.Path, slug: str, status: str) -> bool:
    """Set one proposal's status line, leaving the rest of the file alone."""
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        die(f"cannot read {path}: {exc}", 2)
    parts = re.split(r"(?m)^(### )", text)
    changed = False
    out = [parts[0]]
    for i in range(1, len(parts), 2):
        delim, body = parts[i], parts[i + 1]
        head, _, rest = body.partition("\n")
        if head.strip() == slug:
            rest = _STATUS_LINE.sub("", rest)
            out.append(f"{delim}{head}\n**Status**: {status}\n{rest}")
            changed = True
        else:
            out.append(delim + body)
    if not changed:
        return False
    write_atomic(path, "".join(out))
    return True


def cmd_principles(args) -> int:
    if getattr(args, "mark", None):
        target = (pathlib.Path(args.file) if getattr(args, "file", None)
                  else (sorted(PRINCIPLES.glob("proposed-*.md")) or [None])[-1])
        if target is None:
            die("no proposal file to mark; run `mem principles --generate` first", 1)
        if not target.exists():
            die(f"no such proposal file: {target}", 2)
        status = args.status
        if not status:
            die("--mark needs --status, e.g. promoted:agent-skills/memory/SKILL.md", 2)
        if not mark_principle(target, args.mark, status):
            die(f"no proposal named {args.mark} in {target.name}", 1)
        print(f"mem: {args.mark} -> {status} ({target.name})")
        summary = principles_summary()
        print(f"mem: {summary['proposed']} still proposed, {summary['promoted']} promoted, "
              f"{summary['rejected']} rejected")
        return 0

    if args.audit:
        if args.audit == "latest":
            found = sorted(PRINCIPLES.glob("proposed-*.md"))
            if not found:
                die("no proposal file to audit; run `mem principles --generate` first", 1)
            return audit_proposals(found[-1])
        return audit_proposals(pathlib.Path(args.audit))

    # Reading is the default. Regenerating costs a model call (~$0.02) and
    # replaces the newest file, so a bare `mem principles` used to spend money
    # and reset a half-reviewed worklist just because someone asked to see it.
    # `--cluster-only` and `--dry-run` explicitly ask to run the clustering
    # without a model call, so they are not reads.
    if not getattr(args, "generate", False) and not getattr(args, "cluster_only", False) \
            and not getattr(args, "dry_run", False):
        found = sorted(PRINCIPLES.glob("proposed-*.md"))
        if not found:
            print("mem: no proposal file — run `mem principles --generate`")
            return 0
        summary = principles_summary()
        print(f"mem: {found[-1].name} — {summary['proposed']} proposed, "
              f"{summary['promoted']} promoted, {summary['rejected']} rejected")
        if summary["proposed"]:
            print("mem: `mem principles --mark <slug> --status promoted:<path>|rejected:<why>`")
        return 0

    # Regenerating rewrites today's file, and the model re-clusters the whole
    # archive — so the new slugs never match the old ones and no decision can be
    # carried forward. That silently turned a reviewed file into a fresh
    # 36-item worklist once. Checked before any work, so a refusal costs nothing.
    target = PRINCIPLES / f"proposed-{today()}.md"
    if target.exists() and not getattr(args, "force", False):
        decided = sum(1 for _, section in principle_sections(target.read_text(errors="replace"))
                      if principle_status(section) != "proposed")
        if decided:
            die(f"{target.name} already has {decided} recorded decision(s); "
                "pass --force to overwrite them", 1)

    clusters = build_clusters(args.min_sessions)
    if not clusters:
        print("mem: no clusters — run `mem summarize` first")
        return 0
    clusters = clusters[: args.max_clusters]

    print(f"mem: {len(clusters)} cluster(s) from {len(load_summaries())} summaries")
    for signal, members in clusters:
        print(f"  {len(members):3} sessions  {signal[:100]}")

    if args.cluster_only or args.dry_run:
        return 0

    key = deepinfra_key()
    spent = 0.0
    proposals = []
    for signal, members in clusters:
        if spent >= args.budget:
            print(f"mem: budget ${args.budget:.2f} reached")
            break
        evidence = []
        for m in members[:8]:
            body = m["body"][:3000]
            evidence.append(f"--- session://{m['harness']}/{m['session']} ({m['turns']} turns)\n{body}")
        user = f"Shared signal: {signal}\n\n" + "\n\n".join(evidence)
        text, tin, tout = chat(key, PRINCIPLE_PROMPT, user)
        spent += summary_cost(tin, tout)
        if text.upper().startswith("NO PRINCIPLE"):
            print(f"  declined        {signal[:70]}")
            continue
        proposals.append(f"## Signal: {signal}\n\nSessions: {len(members)}, "
                         f"e.g. `session://{members[0]['harness']}/{members[0]['session']}`\n\n{text}\n")
        print(f"  proposed        {signal[:70]}")

    if not proposals:
        print(f"mem: no principles proposed, ${spent:.4f}")
        return 0

    # A regenerated file must not lose the decisions taken on the old one: the
    # slug is the identity, and a proposal that was promoted last month is not
    # new because today's clustering found it again.
    previous = {}
    for old in sorted(PRINCIPLES.glob("proposed-*.md")):
        try:
            old_text = old.read_text(errors="replace")
        except OSError:
            continue
        for slug, section in principle_sections(old_text):
            status = principle_status(section)
            if status != "proposed":
                previous[slug] = status
    if previous:
        # Say how many actually matched. "carried 24 forward" when the new
        # clustering renamed every slug is a claim the file does not support.
        proposals = [carry_status(block, previous) for block in proposals]
        carried = sum(1 for block in proposals
                      if principle_status(block) != "proposed")
        print(f"mem: {carried} of {len(previous)} decided status(es) carried forward"
              f"{'' if carried else ' (all slugs were new)'}")

    write_atomic(target, (
        "---\n"
        "kind: principle-proposals\n"
        "generated: true\n"
        f"model: {SUMMARY_MODEL}\n"
        f"cost_usd: {spent:.4f}\n"
        f"created: {dt.datetime.now().isoformat(timespec='seconds')}\n"
        "---\n\n"
        "# Proposed principles\n\n"
        "Generated from the archive. Nothing here is in effect: promoting one means\n"
        "editing the skill it names, as a diff, for review. Record the decision so\n"
        "the file can be read as a worklist rather than a wall:\n\n"
        "    mem principles --mark <slug> promoted:<path>   # or rejected:<why>\n\n"
        + "\n".join(proposals)))
    print(f"mem: wrote {target} ({len(proposals)} cluster(s), ${spent:.4f})")
    return 0
