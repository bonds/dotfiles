"""Repeated questions, read-only SQL, and the MCP query implementation."""

from __future__ import annotations

import datetime as dt
import json
import re
import shlex
import sqlite3

from .archive_db import _archive_ok, open_archive
from .core import ARCHIVE_DB, _STOPWORDS, _words, die, log_query
from .prior import QUERY_SCHEMA, check_sql
from .query import recall_archive


#
# The blog's L0: a materialised view of the questions this machine actually
# asks, so a repeat costs one hop instead of a ranked search over 324 MB. The
# query log is `edges` — every `mem recall`/`mem query` a session ran is a
# command edge — so the view is built from data the archive already keeps.
#
# Measured 2026-12-06: 26 memory commands, 19 distinct questions, all repeats
# inside one session. Those are not the cache this view exists for: a second
# ask in the same session still has the first answer in context, while only a
# new session has to search again. So a question becomes hot when it is asked
# in at least two different sessions; repeats inside one session are the test
# and benchmark fixtures that used to fill the list with `xyzzy plugh`.
#
# Invalidation is the archive's own revision counter, bumped by `index_archive`
# whenever a session changes: a hot answer is a function of the log, so a new
# event makes it stale, and the nightly index rebuilds it.

HOT_VERBS = ("recall", "query")


HOT_TOP = 8


HOT_MIN = 2


HOT_MIN_SESSIONS = 2


HOT_MAX_QUERY = 160


HOT_REDIRECT = re.compile(r"^(?:\d*[<>]|&>>?)")


def archive_rev(con: sqlite3.Connection) -> int:
    try:
        row = con.execute("select v from meta where k = 'rev'").fetchone()
        return int(row[0]) if row else 0
    except (sqlite3.Error, TypeError, ValueError):
        return 0


def hot_parse(line: str) -> tuple[str, str] | None:
    """The (verb, question) a shell line asked, or None if it asked nothing.

    Command edges hold whole shell lines (`cd ~; ~/bin/mem recall "x" | head`),
    so the verb is found anywhere in the line and the question runs to the
    first flag, pipe, or redirection. A `$var` is not a question — it is a loop
    the shell had not expanded yet — and neither is a pasted blob. A bare `mem
    query 2>&1` is not a question either: `2>&1` is an fd redirection, and the
    same rule keeps `>/dev/null` and `<<<` out.
    """
    try:
        toks = shlex.split(line)
    except ValueError:
        return None
    for n, tok in enumerate(toks):
        if tok.rsplit("/", 1)[-1] != "mem" or n + 1 >= len(toks):
            continue
        verb = toks[n + 1]
        if verb not in HOT_VERBS:
            return None
        words = []
        for tok in toks[n + 2:]:
            if tok in (";", "|", "&&", "||") or tok.startswith("-") \
                    or HOT_REDIRECT.match(tok):
                break
            words.append(tok)
        text = " ".join(words).strip()
        if not text or len(text) > HOT_MAX_QUERY or "$" in text or "`" in text:
            return None
        return verb, " ".join(text.split())
    return None


def hot_questions(con: sqlite3.Connection) -> tuple[dict, dict, int]:
    """(counts, sessions, commands) over the memory commands in `edges`."""
    counts: dict = {}
    sessions: dict = {}
    commands = 0
    for session, dst in con.execute("select session, dst from edges where kind = 'command'"):
        parsed = hot_parse(dst or "")
        if not parsed:
            continue
        verb, text = parsed
        key = (verb, text.lower() if verb == "recall" else text)
        counts[key] = counts.get(key, 0) + 1
        sessions.setdefault(key, set()).add(session)
        commands += 1
    return counts, sessions, commands


def hot_answer(kind: str, question: str) -> list[dict]:
    """What the archive knows about a question: short anchors, not an answer."""
    if kind == "recall":
        hits = recall_archive(_words(question), 0, 3) or []
        # One anchor per session and three in all: the view is a pointer, and a
        # single eval transcript repeating the question must not fill it.
        seen, out = set(), []
        for hit in hits:
            if hit["session"] in seen:
                continue
            seen.add(hit["session"])
            out.append({"anchor": hit["anchor"],
                        "text": " ".join((hit["text"] or "").replace("…", "").split())[:160]})
            if len(out) == 3:
                break
        return out
    try:
        rows = archive_sql(question, 3)
    except ValueError as exc:
        return [{"anchor": "", "text": f"query failed: {exc}"}]
    return [{"anchor": "", "text": " | ".join(f"{k}={v}" for k, v in row.items())[:160]}
            for row in rows]


def hot_refresh(top: int = HOT_TOP, min_count: int = HOT_MIN,
                min_sessions: int = HOT_MIN_SESSIONS) -> dict:
    """Rebuild `hot` from the command edges. Safe to run on every index."""
    con = open_archive(create=True)
    if con is None:
        return {"hot": 0, "questions": 0, "commands": 0, "rev": 0}
    try:
        if not con.execute("select count(*) from sessions").fetchone()[0]:
            # A freshly dropped archive has nothing to answer with yet.
            return {"hot": 0, "questions": 0, "commands": 0, "rev": 0}
        counts, sessions, commands = hot_questions(con)
        rev = archive_rev(con)
        rows = []
        ordered = sorted(counts.items(),
                         key=lambda kv: (-kv[1], -len(sessions[kv[0]])))
        for (kind, question), n in ordered:
            if n < min_count:
                continue
            if len(sessions[(kind, question)]) < min_sessions:
                continue
            if len(rows) >= top:
                break
            rows.append((f"{kind}\x1f{question}", kind, question, n,
                         len(sessions[(kind, question)]),
                         json.dumps(hot_answer(kind, question)), rev,
                         dt.datetime.now().isoformat(timespec="seconds")))
        con.execute("delete from hot")
        con.executemany("insert or replace into hot "
                        "(key, kind, query, n, sessions, payload, rev, built) "
                        "values (?,?,?,?,?,?,?,?)", rows)
        for key, value in (("hot_commands", commands), ("hot_questions", len(counts))):
            con.execute("insert or replace into meta (k, v) values (?, ?)", (key, str(value)))
        con.commit()
    finally:
        con.close()
    return {"hot": len(rows), "questions": len(counts), "commands": commands, "rev": rev}


def hot_view() -> dict:
    con = open_archive()
    if con is None:
        return {"available": False, "rev": 0, "stale": False, "rows": [],
                "commands": 0, "questions": 0}
    try:
        rev = archive_rev(con)
        meta = dict(con.execute("select k, v from meta"))
        try:
            rows = con.execute("select kind, query, n, sessions, payload, rev, built "
                               "from hot order by n desc, query").fetchall()
        except sqlite3.OperationalError:
            rows = []
    finally:
        con.close()
    out = []
    stale = False
    for row in rows:
        if row["rev"] != rev:
            stale = True
        try:
            answers = json.loads(row["payload"] or "[]")
        except ValueError:
            answers = []
        out.append({"kind": row["kind"], "query": row["query"], "n": row["n"],
                    "sessions": row["sessions"], "built": row["built"],
                    "answers": answers})
    return {"available": True, "rev": rev, "stale": stale, "rows": out,
            "commands": int(meta.get("hot_commands") or 0),
            "questions": int(meta.get("hot_questions") or 0)}


def _claim_tokens(text: str) -> list[str]:
    """Words as a heading or slug means them: `2026-01-01-flock-gap` is four."""
    return re.findall(r"[a-z0-9]+", (text or "").lower())


def curated_claims(questions: list[str]) -> dict[str, dict | None]:
    """Which repeated questions a curated doc already claims, by its headings.

    A body mention is not a claim: `DECISIONS.md` says `flock` once in a
    paragraph about agents, and counting that would hide the question this flag
    exists to surface. A doc claims a question when at least half of the
    question's content words appear in its slug or one of its headings, which is
    where a learning states what it is about. Two words is the bar (one for a
    one-word question): a single shared word is how `backgrounded-server-hangs-cmdsub`
    would claim a question about a Minecraft server, and the doc it names is a
    glance to dismiss, while a missed answer would not be visible at all. Returns
    {} when no docs are indexed at all, so a machine without the curated layer
    flags nothing.
    """
    con = open_archive()
    if con is None:
        return {}
    try:
        rows = con.execute(
            "select d.rel, d.slug, s.heading from doc_sections s "
            "join docs d on d.id = s.doc where d.label != 'archive'").fetchall()
    except sqlite3.Error:
        return {}
    finally:
        con.close()
    claims: dict[str, set[str]] = {}
    for row in rows:
        claims.setdefault(row["rel"], set()).update(
            _claim_tokens(f"{row['slug'] or ''} {row['heading'] or ''}"))
    if not claims:
        return {}
    out: dict[str, dict | None] = {}
    for question in questions:
        words = [w for w in _claim_tokens(question) if w not in _STOPWORDS and len(w) >= 3]
        need = 1 if len(words) <= 1 else 2
        best, hits = None, 0
        for rel, tokens in claims.items():
            n = sum(1 for word in words if word in tokens)
            if n > hits:
                best, hits = rel, n
        out[question] = {"doc": best} if best and hits >= need else None
    return out


def hot_uncurated() -> list[dict]:
    """Repeated questions the curated layer does not answer yet.

    A cache miss on a repeated question is the one case where distilling an
    answer pays for itself, so this is what `mem distill` reports besides the
    inbox. Empty when the view or the docs index is missing: an unknown is not
    a finding.
    """
    rows = hot_view().get("rows") or []
    if not rows:
        return []
    claims = curated_claims([row["query"] for row in rows])
    if not claims:
        return []
    return [row for row in rows if claims.get(row["query"]) is None]


def cmd_hot(args) -> int:
    if args.refresh:
        stats = hot_refresh()
        print(f"mem: hot {stats['hot']} question(s) from {stats['commands']} command(s)",
              flush=True)
    view = hot_view()
    if args.json:
        claims = curated_claims([row["query"] for row in view.get("rows") or []])
        for row in view.get("rows") or []:
            row["curated"] = claims.get(row["query"]) if claims else None
        print(json.dumps(view, indent=2))
        return 0
    if not view["available"]:
        print("mem: no archive index — run `mem index`")
        return 0
    if not view["rows"]:
        print(f"mem: no question asked twice yet ({view['commands']} memory command(s), "
              f"{view['questions']} distinct) — nothing to cache")
        return 0
    claims = curated_claims([row["query"] for row in view["rows"]])
    for row in view["rows"]:
        print(f"{row['n']}x  ({row['sessions']} session(s))  mem {row['kind']} "
              f"\"{row['query']}\"")
        for answer in row["answers"] or [{"anchor": "", "text": "(no archive hits)"}]:
            where = f"  {answer['anchor']}" if answer["anchor"] else ""
            print(f"    {answer['text']}{where}")
        if claims:
            claim = claims.get(row["query"])
            print(f"    curated: {claim['doc']}" if claim else
                  "    curated: none — a repeated question with no distilled answer")
    if view["stale"]:
        print("stale: the archive changed since this view was built — `mem hot --refresh`")
    return 0


def archive_sql(sql: str, limit: int) -> list[dict]:
    """Rows as dicts, from a read-only connection that cannot write at all."""
    sql = check_sql(sql)
    con = sqlite3.connect(f"file:{ARCHIVE_DB}?mode=ro", uri=True, timeout=30)
    con.row_factory = sqlite3.Row
    con.execute("pragma query_only=1")
    try:
        if not _archive_ok(con):
            # A stale shape answers the wrong question quietly; refuse it the
            # same way the ranked path does, and name the fix.
            raise ValueError("the archive index predates this schema — run `mem index`")
        return [dict(row) for row in con.execute(sql).fetchmany(limit)]
    except sqlite3.Error as exc:
        raise ValueError(f"query failed: {exc}") from exc
    finally:
        con.close()


def mcp_query(arguments: dict) -> str:
    sql = str(arguments.get("sql") or "")
    limit = int(arguments.get("limit") or 50)
    rows = archive_sql(sql, limit)
    if not rows:
        return "No rows."
    head = "\t".join(rows[0])
    body = "\n".join("\t".join("" if v is None else str(v) for v in row.values())
                     for row in rows)
    return f"{head}\n{body}\n\n({len(rows)} row(s); verbatim turns: mem show session://…)"[:8000]


def cmd_query(args) -> int:
    if not (args.sql or []):
        print(QUERY_SCHEMA)
        return 0
    try:
        sql = check_sql(" ".join(args.sql))
        rows = archive_sql(sql, args.limit + 1)
    except ValueError as exc:
        die(str(exc), 2)
    more = len(rows) > args.limit
    rows = rows[: args.limit]
    log_query("query", bool(rows), n=len(rows))
    if args.json:
        print(json.dumps(rows, indent=2))
        return 0
    if not rows:
        print("mem: no rows")
        return 0
    print("\t".join(rows[0].keys()))
    budget = getattr(args, "tokens", 2000)
    spent = 0
    for number, row in enumerate(rows):
        line = "\t".join("" if value is None else
                         str(value).replace("\t", " ").replace("\n", " ")
                         for value in row.values())
        cost = len(line) // 4 + 1
        if budget and spent + cost > budget and spent:
            print(f"… {len(rows) - number} row(s) over the {budget}-token budget "
                  f"(raise with --tokens)")
            break
        spent += cost
        print(line)
    if more:
        print(f"… more rows (raise --limit, currently {args.limit})")
    return 0
