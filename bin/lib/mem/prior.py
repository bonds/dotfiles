"""Failure-class matching for the session-start memory hint."""

from __future__ import annotations

import datetime as dt
import re
import sqlite3

from .archive import first_error_line
from .archive_db import _fts_query, doc_sections, open_archive
from .core import ARCHIVE_DB, _ANSI


#
# The failure trigger. `recall` is a closed-loop search that only runs when the
# model decides to ask; at the moment a command fails the model is reading an
# error, not deciding to search. This answers the question the failure already
# asked: has this happened before, and what fixed it?
#
# Two sources, in order of value:
#   docs/learnings  the curated entry whose Symptom matches the error class
#   edges           the prior sessions that hit the same class, by anchor
#
# It runs on every distinct failure of every session, so it is local-only,
# bounded, and prints nothing to stdout when it knows nothing.

PRIOR_TOKENS = 6


PRIOR_LIMIT = 2


# Words that must still sit together in the doc for the doc to be about this
# failure. Two is `parent directories`; three is a phrase.
PRIOR_PHRASE = 3


# A token this long that names at most PRIOR_DF docs is an identifier (a flag, a
# binary, a symbol): unambiguous on its own, with no phrase needed.
PRIOR_IDENT = 14


PRIOR_DF = 6


PRIOR_FIX_CHARS = 240


# Words that appear in every failure and distinguish none. Kept small on
# purpose: "file" and "directory" are what make `No such file or directory`
# specific.
_PRIOR_STOP = {
    "the", "and", "for", "not", "with", "from", "this", "that", "was", "were",
    "are", "but", "you", "your", "can", "cannot", "could", "would", "should",
    "error", "failed", "failure", "exit", "code", "status", "command", "tool",
    "output", "see", "try", "used", "using", "line", "such", "while", "when",
}


_FIX_HEADING = re.compile(r"(?i)^(fix|workaround|solution|resolution|answer)\b")


# A session summary's sections: the failure account lives in the first three,
# `What was tried` describes the attempts and may carry the failing command, and
# `What worked` describes a technique — a match there is not this failure.
_PRIOR_SUMMARY_HEADING = re.compile(
    r"(?i)^(what failed|gotchas?|dead ends?|what was tried)\b")


_PRIOR_SUMMARY_FAILED = re.compile(r"(?i)^(what failed|gotchas?|dead ends?)\b")


_SYMPTOM_HEADING = re.compile(r"(?i)^symptom\b")


def prior_line(text: str) -> str:
    """The line that reports the failure, not the dump that contains it."""
    cleaned = _ANSI.sub("", str(text or ""))
    return first_error_line(cleaned) or next(
        (line.strip() for line in cleaned.splitlines() if line.strip()), "")


def prior_class(line: str) -> str:
    """The stable part of a failure: paths, ids, addresses and numbers vary per
    occurrence, the reason does not."""
    out = re.sub(r"(?:/[\w.@+-]+){2,}", "<path>", line)
    out = re.sub(r"\b[0-9a-f]{8}-[0-9a-f-]{20,}\b", "<id>", out, flags=re.I)
    out = re.sub(r"\b[0-9a-f]{40,}\b", "<hash>", out, flags=re.I)
    out = re.sub(r"\b0x[0-9a-f]+\b", "<addr>", out, flags=re.I)
    out = re.sub(r":\d+(?::\d+)?\b", ":<n>", out)
    out = re.sub(r"\b\d+\b", "<n>", out)
    return re.sub(r"\s+", " ", out).strip()[:160]


def prior_tokens(line: str) -> list[str]:
    """The words FTS should AND: longest first, because they are the least
    ambiguous and a failure line is mostly boilerplate."""
    words = re.findall(r"[a-z][a-z0-9_.+-]{2,}", line.lower())
    keep = [w for w in words if w not in _PRIOR_STOP]
    return sorted(dict.fromkeys(keep), key=len, reverse=True)[:PRIOR_TOKENS]


def _prior_overlap(tokens: list[str], text: str) -> int:
    """How many tokens the text plausibly carries. Prefix-matched, because FTS
    stems (`failing`/`failed`) and a plain substring test does not."""
    low = text.lower()
    return sum(1 for token in tokens if token[:5] in low)


def _raw_words(text: str) -> list[str]:
    return re.findall(r"[a-z0-9]{2,}", text.lower())


def _prior_run(a: list[str], b: list[str]) -> list[str]:
    """The longest contiguous run of shared words — the phrase that survived.

    This is the precision test for a docs hit. BM25 over a class line of
    boilerplate (`fatal: not a git repository …`) happily matches a section that
    merely contains those words apart: the TouchID lesson has `repository` and
    `parent directories` and is not about git at all. A failure is only "the
    same failure" if three words still sit together in the same order.
    """
    if not a or not b:
        return []
    best: list[str] = []
    prev = [0] * (len(b) + 1)
    for i, x in enumerate(a, 1):
        cur = [0] * (len(b) + 1)
        for j, y in enumerate(b, 1):
            if x == y:
                cur[j] = prev[j - 1] + 1
                if cur[j] > len(best):
                    best = a[i - cur[j]:i]
        prev = cur
    return best


# Words that describe *any* failure: a run made only of these says nothing
# about which failure it was (`command not found` is in every tool's story),
# so a doc needs one word of its own to be the doc for this one.
_PRIOR_BOILER = set("""command not found permission denied no such file files directory directories
error errors failed failure fatal invalid unknown option options flag flags argument arguments
operation permitted exit code status cannot could would should does did is was were the a an to
of in on at by for and or with from your this that it be has have been being while when
path hash addr id unable locate missing available
zsh bash fish dash ksh tcsh""".split())


def _prior_ident(token: str) -> bool:
    """A flag, a path, a symbol, a long compound — not a word of English prose.

    The distinction matters: `--showuntrackedfiles` names its lesson on its own,
    while `unrecognized` is a word three unrelated lessons happen to use.
    """
    return len(token) >= PRIOR_IDENT or bool(re.search(r"[-_./0-9]", token))


def _prior_df(con: sqlite3.Connection, token: str) -> int:
    """How many curated docs carry this token — the corpus's own rarity test."""
    try:
        row = con.execute(
            "select count(distinct doc) from docs_fts where docs_fts match ?",
            ('"' + token.replace('"', '""') + '"',)).fetchone()
    except sqlite3.OperationalError:
        return 0
    return row[0] if row else 0


def prior_fixes(line: str, tokens: list[str], limit: int = PRIOR_LIMIT) -> list[dict]:
    """The curated entry that names this failure, with its Fix section.

    One OR query (bm25 ranks, as everywhere else), then a precision test on the
    doc's own words. Two ways a doc qualifies:

      phrase  three words of the failure line still sit together, one of them
              specific — `launcHtl command not found`
      ident   an identifier (`--showuntrackedfiles`, a path, a long compound)
              that names at most PRIOR_DF docs appears in the doc's account of
              the problem

    Either test looks only at the matched passage and the Symptom/Cause
    sections, never at the whole file: the rage lesson mentions
    `showuntrackedfiles` once, in a Fix about something else entirely, and a
    hit from there would be a confidently wrong fix.
    """
    con = open_archive()
    if con is None:
        return []
    want = _raw_words(line)
    found: list[dict] = []
    try:
        # Identifiers first: a flag or symbol that names at most PRIOR_DF docs
        # needs no phrase — the token is the lesson.
        rare = [t for t in tokens
                if _prior_ident(t) and t not in _PRIOR_BOILER
                and _prior_df(con, t) <= PRIOR_DF]
        try:
            rows = con.execute(
                "select f.doc, f.heading, f.text, d.slug, d.rel, d.dated "
                "from docs_fts f join docs d on d.id = f.doc "
                "where docs_fts match ? order by bm25(docs_fts, 5.0, 1.0) limit 40",
                (_fts_query(tokens, "OR"),)).fetchall()
        except sqlite3.OperationalError:
            return []
        seen: set[str] = set()
        for row in rows:
            if row["slug"] in seen:
                continue
            sections = con.execute(
                "select heading, text from doc_sections where doc = ?",
                (row["doc"],)).fetchall()
            symptom = next((r for r in sections if _SYMPTOM_HEADING.match(r["heading"] or "")), None)
            cause = next((r for r in sections if re.match(r"(?i)^cause\b", r["heading"] or "")), None)
            fix = next((r for r in sections if _FIX_HEADING.match(r["heading"] or "")), None)
            passage = " ".join((row["text"] or "").split())
            account = " ".join(
                part for part in (passage,
                                  " ".join((symptom["text"] or "").split()) if symptom else "",
                                  " ".join((cause["text"] or "").split()) if cause else "")
                if part).lower()
            run = _prior_run(want, _raw_words(passage))
            phrase = (len(run) >= PRIOR_PHRASE
                      and any(len(word) >= 3 and word not in _PRIOR_BOILER
                              for word in run))
            if not phrase and not any(t in account for t in rare):
                continue
            seen.add(row["slug"])
            hit = {
                "slug": row["slug"],
                "rel": row["rel"],
                "dated": row["dated"],
                "heading": row["heading"],
                "text": passage[:PRIOR_FIX_CHARS],
            }
            if fix:
                hit["fix"] = " ".join((fix["text"] or "").split())[:PRIOR_FIX_CHARS]
            if symptom:
                hit["symptom"] = " ".join((symptom["text"] or "").split())[:PRIOR_FIX_CHARS]
            found.append(hit)
            if len(found) >= limit:
                break
    finally:
        con.close()
    return found


def prior_seen(tokens: list[str], klass: str = "", limit: int = 3,
               exclude_session: str = "", days: int = 365) -> list[dict]:
    """Prior sessions whose error edges carry this exact failure class.

    Two tokens pick the candidates — the LIKE is a scan of ~40k rows, 30 ms,
    which is the budget — and then the edge's own line is normalised the same
    way the incoming one was. Without that second test the hint claims "you hit
    this before" for two failures that merely share `test` and `failed`; with
    it, the claim is the class.
    """
    con = open_archive()
    if con is None or len(tokens) < 2:
        return []
    like = [f"%{token}%" for token in tokens[:2]]
    try:
        rows = con.execute(
            "select e.harness, e.session, e.ts, e.dst, s.cwd from edges e "
            "left join sessions s on s.harness = e.harness and s.session = e.session "
            "where e.kind = 'error' and "
            + " and ".join("lower(e.dst) like ?" for _ in like)
            + " order by e.ts desc limit ?",
            (*like, limit * 100)).fetchall()
    except sqlite3.OperationalError:
        return []
    finally:
        con.close()
    cutoff = (dt.date.today() - dt.timedelta(days=days)).isoformat()
    groups: dict[tuple, dict] = {}
    for row in rows:
        if klass and prior_class(str(row["dst"])) != klass:
            continue
        if exclude_session and row["session"] == exclude_session:
            continue
        when = (row["ts"] or "")[:10]
        if when and when < cutoff:
            continue
        key = (row["harness"], row["session"])
        hit = groups.setdefault(key, {"harness": row["harness"], "session": row["session"],
                                      "when": when, "hits": 0, "cwd": row["cwd"]})
        hit["hits"] += 1
        hit["when"] = max(hit["when"], when)
    out = [{"harness": g["harness"], "session": g["session"], "when": g["when"],
            "hits": g["hits"], "cwd": g["cwd"],
            "anchor": f"session://{g['harness']}/{g['session']}"}
           for g in groups.values()]
    out.sort(key=lambda hit: hit["when"], reverse=True)
    return out[:limit]


def prior_summaries(line: str, tokens: list[str], limit: int = 2,
                    exclude_session: str = "", days: int = 365) -> list[dict]:
    """The prior session whose own summary records this failure.

    Only consulted when no curated entry names it: a lesson is a settled fix,
    a summary is one session's account of what it tried, and the hint must not
    promote the weaker thing to the stronger slot.

    Same precision rules as a docs hit, applied to the summary's sections:
    the match must fall in a section that describes the failure (`What failed`,
    `Gotchas`, `Dead ends`, `What was tried`) — a summary that mentions the flag
    under `What worked` is describing a technique, not this break — and must
    either keep three words of the failure line together with one of them
    specific, or carry an identifier (a flag, a symbol) that names the failure
    on its own.
    """
    con = open_archive()
    if con is None or not tokens:
        return []
    want = _raw_words(line)
    rare = [t for t in tokens if _prior_ident(t) and t not in _PRIOR_BOILER]
    cutoff = (dt.date.today() - dt.timedelta(days=days)).isoformat()
    try:
        rows = con.execute(
            "select s.harness, s.session, s.text, se.started from scent s "
            "left join sessions se on se.harness = s.harness and se.session = s.session "
            "where scent match ? and s.kind = 'summary' "
            "order by bm25(scent) limit 40",
            (_fts_query(tokens, "OR"),)).fetchall()
    except sqlite3.OperationalError:
        return []
    finally:
        con.close()
    out: list[dict] = []
    for row in rows:
        if exclude_session and row["session"] == exclude_session:
            continue
        when = (row["started"] or "")[:10]
        if when and when < cutoff:
            continue
        sections = [(h, b) for h, b in doc_sections(row["text"] or "")
                    if _PRIOR_SUMMARY_HEADING.match(h or "")]
        # `What failed` and `Gotchas` are the account; `What was tried` is the
        # fallback when the summary has no failure section of its own.
        sections.sort(key=lambda hb: 0 if _PRIOR_SUMMARY_FAILED.match(hb[0] or "") else 1)
        hit = None
        for heading, body in sections:
            # Paragraph by paragraph, not section-wide: a run that only forms
            # across a paragraph break is two statements that happen to abut,
            # and quoting the first of them would answer a question nobody asked.
            for para in _prior_paras(body):
                run = _prior_run(want, _raw_words(para))
                phrase = (len(run) >= PRIOR_PHRASE
                          and any(len(word) >= 3 and word not in _PRIOR_BOILER
                                  for word in run))
                if phrase or any(t in para.lower() for t in rare):
                    hit = {"heading": heading, "text": para[:PRIOR_FIX_CHARS]}
                    break
            if hit:
                break
        if not hit:
            continue
        out.append({
            "harness": row["harness"], "session": row["session"], "when": when,
            "heading": hit["heading"], "text": hit["text"],
            "anchor": f"session://{row['harness']}/{row['session']}",
        })
        if len(out) >= limit:
            break
    return out


def _prior_paras(body: str) -> list[str]:
    """A summary section's statements, one per paragraph or bullet.

    A model writes `What failed` as a bullet list with no blank lines, so a
    blank-line split would glue four unrelated statements into one paragraph and
    let a phrase form across them.
    """
    paras: list[str] = []
    cur: list[str] = []
    for line in body.splitlines():
        if not line.strip():
            if cur:
                paras.append(" ".join(cur))
                cur = []
            continue
        if cur and re.match(r"^\s*(?:[-*+]|\d+\.)\s+", line):
            paras.append(" ".join(cur))
            cur = []
        cur.append(line.strip())
    if cur:
        paras.append(" ".join(cur))
    return [re.sub(r"^(?:[-*+]|\d+\.)\s+", "", " ".join(p.split()))
            for p in paras if p.strip()]


QUERY_SCHEMA = """\
mem query — read-only SQL over the archive index (`mem index` builds it).

  sessions(harness, session, started, ended, cwd, turns, models, summary)
  turns(harness, session, i, ts, role, digest, tool, status, model, text)
      text = the first 1,400 chars; tool/status are the result's tool and verdict
      (status: ok | error) or, on an assistant row, the tools it called
  edges(harness, session, i, ts, kind, dst)     kind: file | command | error
  scent(harness, session, kind, i, ts, text, chunk)    FTS5, one row per 1,400-char
      window of a turn body (kind='turn', chunk=0..n) and per session summary;
      query with `where scent match '…'`
  docs(id, label, name, slug, dated, rel, digest, sections)
  doc_sections(doc, idx, heading, text)
  docs_fts(heading, text, doc, idx, label)      FTS5; the curated markdown

Answers that `recall` cannot:

  -- the tail of a long tool output, which `turns.text` does not carry
  select session, i, chunk from scent where scent match 'linker command failed'
   order by bm25(scent) limit 10;

  -- every session where a build failed, newest first
  select session, ts, dst from edges where kind='error' and dst like '%xcodebuild%'
   order by ts desc limit 20;

  -- every failed call of one tool, with the session to `show`
  select harness, session, i, ts from turns where tool='bash' and status='error'
   order by ts desc limit 20;

  -- which repos did I actually work in last month
  select cwd, count(*) from sessions where started > date('now','-30 day')
   group by cwd order by 2 desc;

  -- the episode summaries for one harness
  select session, summary from sessions where harness='pi' and summary != '' limit 5;

  -- which lessons mention a tool, newest first
  select d.rel, docs_fts.heading from docs_fts join docs d on d.id = docs_fts.doc
   where docs_fts match 'codesign' order by d.dated desc;

Verbatim turns are one hop away: `mem show session://<harness>/<session>#turn-N`.
"""


def check_sql(sql: str) -> str:
    """The statement, judged with literals and comments removed.

    `where dst like '%delete%'` is a SELECT, and a naive keyword scan would
    refuse it; conversely the scrub is what makes "one statement" decidable.
    Raises ValueError so the MCP server can answer the model with an error
    instead of exiting.
    """
    sql = " ".join(sql.split()).strip().rstrip(";").strip()
    if not sql:
        raise ValueError("query needs a SELECT statement")
    scrub = re.sub(r"'(?:[^']|'')*'|\"[^\"]*\"|`[^`]*`|--[^\n]*|/\*.*?\*/", " ",
                   sql, flags=re.S)
    if ";" in scrub:
        raise ValueError("query takes one statement")
    if not re.match(r"(?is)^\s*(select|with)\b", scrub):
        raise ValueError("query is read-only: SELECT or WITH only")
    if re.search(r"(?is)\b(attach|detach|pragma|insert|update|delete|drop|create|"
                 r"replace|vacuum|reindex|alter)\b", scrub):
        raise ValueError("query is read-only: that keyword is not allowed")
    if not ARCHIVE_DB.exists():
        raise ValueError("no archive index yet — run `mem index` (or `mem catchup`)")
    return sql
