"""Recall across harness stores, archive, docs, and the semantic index."""

from __future__ import annotations

import datetime as dt
import itertools
import json
import pathlib
import re
import sqlite3
import sys

from .archive_db import open_archive
from .core import (
    HERMES_DB,
    OMP_SESSIONS,
    OPENCODE_DB,
    PI_SESSIONS,
    RAW_DIR,
    SEMANTIC_MIN_SCORE,
    SESSION_FILE_RE,
    SNIPPET_CHARS,
    _matches,
    _snippet,
    _words,
    die,
    log_query,
)
from .prior import (
    prior_class,
    prior_fixes,
    prior_line,
    prior_seen,
    prior_summaries,
    prior_tokens,
)
from .query import recall_archive, recall_docs, recall_docs_indexed
from .semantic import merge_ranked, semantic_hits


def ingested_sessions() -> dict[str, set[str]]:
    """Session ids the keyword index already covers, per harness.

    The store fallback exists for a session newer than the last ingest. Asking
    it when the archive already answered re-read the whole log: a miss cost
    21,976 JSON lines and 3.4 s of decoding to print "nothing". `scent` holds
    one row per session it windows, so its distinct ids are exactly the covered
    set — the archive answers for those, the stores answer for the rest.
    """
    con = open_archive()
    if con is None:
        return {}
    try:
        covered: dict[str, set[str]] = {}
        for harness, session in con.execute("select harness, session from scent"):
            covered.setdefault(harness, set()).add(session)
        return covered
    except sqlite3.Error:
        return {}
    finally:
        con.close()


def _fit_path(value: str, width: int = 80) -> str:
    """Keep the filename visible when a path is too long for the display."""
    if len(value) <= width:
        return value
    return "…" + value[-(width - 1):]


def _session_from_name(path: pathlib.Path) -> str:
    """The session id in `<timestamp>_<id>.jsonl`, the name both stores use."""
    return path.stem.rsplit("_", 1)[-1]


def recall_jsonl(root: pathlib.Path, words: list[str], since: float, limit: int,
                 source: str, pattern: re.Pattern | None = None,
                 skip: set[str] | None = None,
                 name_id=None) -> list[dict]:
    """Search pi-style session JSONL. OMP is a pi fork and writes the same v3 shape."""
    hits: list[dict] = []
    if not root.is_dir():
        return hits
    for path in sorted(root.rglob("*.jsonl"), key=lambda p: -p.stat().st_mtime):
        if pattern is not None and not pattern.match(path.name):
            continue
        try:
            if path.stat().st_mtime < since:
                continue
        except OSError:
            continue
        # The name carries the session id, so an ingested session is skipped
        # before the open — its body is the expensive part, and the archive has
        # already answered for it.
        if skip and name_id is not None and name_id(path) in skip:
            continue
        try:
            handle = path.open(encoding="utf-8", errors="replace")
        except OSError:
            continue
        with handle:
            # The head line names the session, so an ingested one is skipped
            # without parsing its body. That is where the fallback's cost was:
            # the body is the expensive part, and it was read for sessions the
            # archive had already answered for.
            head = handle.readline()
            session_id: str | None = None
            try:
                first = json.loads(head) if head else None
            except ValueError:
                first = None
            if isinstance(first, dict) and first.get("type") == "session" and first.get("id"):
                session_id = str(first["id"])
                if skip and session_id in skip:
                    continue
                lines = handle
            else:
                # Fixtures and very old logs may omit the head line; fall back
                # to the message id, then the file, and re-read the line.
                lines = itertools.chain([head], handle) if head else handle
            for raw in lines:
                try:
                    obj = json.loads(raw)
                except ValueError:
                    continue
                if obj.get("type") == "session" and obj.get("id"):
                    session_id = str(obj["id"])
                    continue
                if obj.get("type") != "message":
                    continue
                msg = obj.get("message") or {}
                content = msg.get("content")
                if isinstance(content, str):
                    text = content
                elif isinstance(content, list):
                    text = " ".join(
                        b.get("text", "") for b in content if isinstance(b, dict) and isinstance(b.get("text"), str)
                    )
                else:
                    continue
                if not text or not _matches(text, words):
                    continue
                hits.append(
                    {
                        "source": source,
                        "when": obj.get("timestamp", ""),
                        "session": session_id or obj.get("id") or path.stem,
                        "role": msg.get("role", ""),
                        "text": _snippet(text, words),
                    }
                )
                break  # one hit per session is enough
        if len(hits) >= limit:
            break
    return hits


def recall_pi(words: list[str], since: float, limit: int,
              skip: set[str] | None = None) -> list[dict]:
    return recall_jsonl(PI_SESSIONS, words, since, limit, "pi",
                        skip=skip, name_id=_session_from_name)


def recall_omp(words: list[str], since: float, limit: int,
               skip: set[str] | None = None) -> list[dict]:
    return recall_jsonl(OMP_SESSIONS, words, since, limit, "omp", SESSION_FILE_RE,
                        skip=skip, name_id=_session_from_name)


def recall_opencode(words: list[str], since: float, limit: int) -> list[dict]:
    if not OPENCODE_DB.exists():
        return []
    hits: list[dict] = []
    ms = int(since * 1000)
    try:
        con = sqlite3.connect(f"file:{OPENCODE_DB}?mode=ro", uri=True, timeout=5)
    except sqlite3.Error:
        return []
    try:
        cur = con.execute(
            """
            SELECT s.id, s.title, p.time_created, p.data
            FROM part p JOIN session s ON s.id = p.session_id
            WHERE p.time_created >= ? AND p.data LIKE ?
            ORDER BY p.time_created DESC LIMIT ?
            """,
            (ms, f"%{words[0]}%", limit * 20),
        )
        for sid, title, ts, data in cur:
            text = data
            try:
                parsed = json.loads(data)
                text = parsed.get("text") or parsed.get("content") or data
                if isinstance(text, list):
                    text = " ".join(str(x) for x in text)
            except ValueError:
                pass
            if not _matches(str(text), words):
                continue
            hits.append(
                {
                    "source": "opencode",
                    "when": dt.datetime.fromtimestamp(ts / 1000).strftime("%Y-%m-%d %H:%M"),
                    "session": title or sid,
                    "role": "",
                    "text": _snippet(str(text), words),
                }
            )
            if len(hits) >= limit:
                break
    except sqlite3.Error:
        return hits
    finally:
        con.close()
    return hits


def recall_hermes(words: list[str], since: float, limit: int) -> list[dict]:
    if not HERMES_DB.exists():
        return []
    hits: list[dict] = []
    try:
        con = sqlite3.connect(f"file:{HERMES_DB}?mode=ro", uri=True, timeout=5)
    except sqlite3.Error:
        return []
    try:
        cur = con.execute(
            """
            SELECT m.session_id, COALESCE(s.title, ''), m.timestamp, m.role, m.content
            FROM messages m LEFT JOIN sessions s ON s.id = m.session_id
            WHERE m.timestamp >= ? AND m.content LIKE ?
            ORDER BY m.timestamp DESC LIMIT ?
            """,
            (since, f"%{words[0]}%", limit * 20),
        )
        for sid, title, ts, role, content in cur:
            if not content or not _matches(str(content), words):
                continue
            hits.append(
                {
                    "source": "hermes",
                    "when": dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M"),
                    "session": title or sid,
                    "role": role or "",
                    "text": _snippet(str(content), words),
                }
            )
            if len(hits) >= limit:
                break
    except sqlite3.Error:
        return hits
    finally:
        con.close()
    return hits


def cmd_recall(args) -> int:
    words = _words(args.query)
    if not words:
        die("recall needs a query", 2)

    stores = {"pi": recall_pi, "omp": recall_omp, "opencode": recall_opencode, "hermes": recall_hermes}
    mode = getattr(args, "mode", "keyword")

    def keyword_hits() -> list[dict]:
        """The keyword paths. Semantic-only mode discards them, so it skips them:
        they cost 2.2 s of a 4.8 s query."""
        found: list[dict] = []
        if args.source in stores:
            since = (dt.datetime.now() - dt.timedelta(days=args.days)).timestamp()
            found.extend(stores[args.source](words, since, args.limit))
        else:
            if args.source in ("archive", "all") and (RAW_DIR / "messages").is_dir():
                found.extend(recall_archive(words, args.days, args.limit))
            if args.source in ("docs", "all"):
                indexed = recall_docs_indexed(words, args.days, args.limit,
                                              args.include_archive)
                found.extend(indexed if indexed is not None else
                             recall_docs(words, args.days, args.limit, args.include_archive))
            # The stores stay the fallback, as the plan says: they are the only
            # source for a session newer than the last ingest, and asking them
            # when the archive already answered would return every hit twice.
            # So ask them only for the sessions the archive does not cover.
            if args.source == "all" and not found:
                since = (dt.datetime.now() - dt.timedelta(days=args.days)).timestamp()
                covered = ingested_sessions()
                found.extend(recall_pi(words, since, args.limit, covered.get("pi")))
                found.extend(recall_omp(words, since, args.limit, covered.get("omp")))
                found.extend(recall_opencode(words, since, args.limit))
                found.extend(recall_hermes(words, since, args.limit))
        return found

    hits: list[dict] = [] if mode == "semantic" else keyword_hits()

    # The vector index covers the archive and the curated docs; `--source` still
    # narrows it, so asking for pi sessions does not answer with a learnings
    # entry that happens to be nearest.
    if mode in ("semantic", "hybrid"):
        semantic = semantic_hits(
            args.query, args.days, args.limit,
            min_score=getattr(args, "min_score", SEMANTIC_MIN_SCORE),
            snippet=getattr(args, "snippet", SNIPPET_CHARS),
        )
        if semantic is None:
            print(
                "mem: semantic search unavailable (no index, or no embedder) — "
                "using keyword only; build one with `mem index`",
                file=sys.stderr,
            )
            # The message promises a fallback; semantic-only mode skipped the
            # keyword paths, so run them now rather than returning nothing.
            if mode == "semantic":
                hits = keyword_hits()
        else:
            if args.source in stores:
                semantic = [h for h in semantic if h["source"] == f"archive/{args.source}"]
            elif args.source == "docs":
                semantic = [h for h in semantic if h["source"].startswith("docs/")]
            elif args.source == "archive":
                semantic = [h for h in semantic if h["source"].startswith("archive/")]
            hits = semantic if mode == "semantic" else merge_ranked(hits, semantic)

    if not hits:
        # `--json` promises records: a caller that parses them must get an empty
        # list, not a sentence about emptiness.
        if getattr(args, "json", False):
            print("[]")
        else:
            print(f"mem: nothing in the last {args.days}d matching {' '.join(words)}")
        log_query("recall", False, n=0)
        return 0    # One long session can otherwise answer every question with itself: the
    # conversation you are in mentions everything you are asking about, and 556
    # turns of it will fill any result limit. Cap how much one session may
    # contribute, and rank by how many query words a hit actually contains
    # before ranking by recency.
    grouped: dict = {}
    for hit in hits:
        grouped.setdefault((hit["source"], hit["session"]), []).append(hit)

    def rank_key(hit: dict) -> tuple:
        # A session's summary leads: it is the episode's index entry, and with a
        # plain score sort the turns it summarises (newer, so the recency
        # tiebreak wins) crowded it out of the two-hit cap — the stage paid for
        # a summary that recall then never showed.
        return (hit.get("role") == "summary", hit.get("score", 0), hit["when"])

    hits = []
    for group in grouped.values():
        group.sort(key=rank_key, reverse=True)
        hits.extend(group[:2])

    # Curated first, transcripts second. Sorting the two together by date would
    # bury every learnings entry under this week's conversation it came out of,
    # which inverts the point: the distilled answer is the answer, the session is
    # its evidence.
    def by_score(h):
        return (h.get("score", 0), h["when"], h.get("anchor") or h.get("doc") or h["session"])
    curated = sorted((h for h in hits if h["source"].startswith("docs/")),
                     key=by_score, reverse=True)
    evidence = sorted((h for h in hits if not h["source"].startswith("docs/")),
                      key=by_score, reverse=True)
    # A summary leads its own session — it is the episode's index entry — but it
    # does not lead every other session's hits. Sorting every summary first did
    # that, and in hybrid mode six keyword summaries took slots 1-6 and pushed
    # the session semantic search had found at rank 1 down to 7: the fusion
    # could not outrank a class it never competed with. Sessions keep their best
    # hit's rank; inside one, the summary comes first.
    by_session: dict[tuple, list[dict]] = {}
    for hit in evidence:
        by_session.setdefault((hit["source"], hit["session"]), []).append(hit)
    evidence = [
        hit
        for group in by_session.values()
        for hit in sorted(group, key=lambda h: h.get("role") == "summary", reverse=True)
    ]

    ordered = curated + evidence
    if args.json:
        # Same order the display would use, so an eval tests the ranking a
        # reader actually sees. Records instead of text: the display truncates
        # ids and snippets, and assertions should not care.
        print(json.dumps(ordered, indent=2))
        log_query("recall", True, n=len(ordered))
        return 0

    # A recall answer is read by a model, so its size is a cost, not a taste:
    # eight hits of a long session can be 30k tokens of transcript. Cap the
    # output at a budget (agentmemory's default is 2000) and say what was
    # dropped rather than silently truncating the list.
    budget = getattr(args, "tokens", 2000)
    spent = 0
    dropped = 0

    def show(group, cap):
        nonlocal spent, dropped
        for h in group[:cap]:
            role = f" ({h['role']})" if h.get("role") else ""
            # A doc's locator is its path: the slug alone is truncated at 38
            # characters, and the reader can open the file from the path. Keep
            # the tail (filename) when a long path has to be shortened.
            locator = _fit_path(h["doc"]) if h.get("doc") else str(h["session"])[:38]
            head = (f"{h['when'][:16]:16}  {h['source']:16}  "
                    f"{locator}{role}")
            # The anchor is what makes a hit checkable: `mem show <anchor>` prints
            # the verbatim turn, so a summary or a snippet is one hop from its
            # evidence instead of a session id to search again.
            if h.get("anchor"):
                head += f"  {h['anchor']}"
            body = f"    {h['text']}"
            cost = (len(head) + len(body)) // 4 + 1
            if budget and spent + cost > budget and spent:
                dropped += 1
                continue
            spent += cost
            print(head)
            print(body)

    if curated:
        print(f"mem: {len(curated)} curated, {len(evidence)} from transcripts")
        show(curated, args.limit)
        if evidence:
            print("  -- transcripts --")
    show(evidence, args.limit * 2)
    if dropped:
        print(f"  … {dropped} hit(s) over the {budget}-token budget (raise with --tokens)")
    log_query("recall", True, n=len(ordered))
    return 0


def cmd_prior(args) -> int:
    """What the archive already knows about this failure — for the hooks.

    Exit 0 and no stdout when it knows nothing: this runs inside a session's
    tool loop, and a hint that is missing must cost nothing at all.
    """
    line = prior_line(" ".join(args.text))
    tokens = prior_tokens(line)
    if not tokens:
        return 0
    klass = prior_class(line)
    fixes = prior_fixes(klass, tokens)
    # A summary only answers when no curated entry does: the fix is the settled
    # answer, the summary is one session's account, and they would otherwise
    # both claim the same slot.
    accounts = [] if fixes else prior_summaries(klass, tokens,
                                                exclude_session=args.session)
    seen = prior_seen(tokens, klass, exclude_session=args.session)
    if accounts:
        cited = {hit["anchor"] for hit in accounts}
        seen = [hit for hit in seen if hit["anchor"] not in cited]
    log_query("prior", bool(fixes or accounts or seen), klass=klass)
    if args.json:
        print(json.dumps({"class": klass, "tokens": tokens, "fixes": fixes,
                          "summaries": accounts, "seen": seen}))
        return 0
    if not fixes and not accounts and not seen:
        print(f'mem: nothing prior for "{klass[:80]}"', file=sys.stderr)
        return 0
    print(f'mem: this failure has a prior record — "{klass[:100]}"')
    for hit in fixes:
        body = hit.get("fix") or hit.get("symptom") or hit.get("text")
        print(f"  fix: {body}")
        print(f"       ({hit.get('rel') or hit['slug']})")
    for hit in accounts:
        print(f"  session: {hit['heading'] or 'what that session recorded'}"
              + (f" — {hit['when']}" if hit["when"] else ""))
        print(f"    {hit['text']}")
        print(f"       ({hit['anchor']})")
    for hit in seen[:2]:
        print(f"  seen {hit['hits']}x, last {hit['when']} — {hit['anchor']}")
    return 0
