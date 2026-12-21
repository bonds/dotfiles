"""The archive SQLite schema, docs indexing, and FTS5 scent table."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import pathlib
import re
import sqlite3

from .archive import message_meta
from .core import (
    ARCHIVE_DB,
    DOC_ROOTS,
    HOME,
    MESSAGE_CHARS,
    MIN_UNIT_CHARS,
    RAW_DIR,
    SNIPPET_CHARS,
    SUMMARIES,
    _DOC_ENV,
    stored_digest,
)


#
# The event log (raw/) is the system of record and it was unindexed: `recall` had
# to rg every message file and then require every query word, so it could not
# rank and could not tell "nothing here" from "something close". This is the L1
# view over that log — one derived SQLite database, rebuildable from raw/ at any
# time:
#
#   sessions  one row per session, with the digest that decides staleness
#   turns     one row per turn, its text the first SCENT_CHARS of the body
#   edges     the file/command/error entities extract_edges already derives
#   scent     FTS5, one row per SCENT_CHARS window of a turn (and per summary),
#             so a hit can come from the tail of a 4 KB build log
#
# Verbatim stays in raw/, one hop away with `mem show session://…`. That split is
# the design: the index holds what a search needs and no more, so it rebuilds
# every night and answers in one statement, and it never becomes the only copy
# of anything. A session summary is indexed as the episode's scent — the thing
# the summarize stage was paying for and nothing was reading.
#
# The windows are the correction to a measured loss: indexing only the head left
# 62% of this corpus (63.9M of 102.9M characters, 29% of turns) unreachable, and
# the part cut off was the tail of tool output — where a failure says what went
# wrong.

SCENT_CHARS = MESSAGE_CHARS


# Bumped whenever SCHEMA changes shape: the archive is derived, so the cheapest
# migration is to throw it away and let the next `mem index` rebuild from raw/.
SCHEMA_VERSION = 3


SCHEMA = """
create table if not exists sessions (
  harness text not null, session text not null, started text, ended text,
  cwd text, turns integer, models text, summary text, summary_digest text,
  built text, primary key (harness, session));
create table if not exists turns (
  harness text not null, session text not null, i integer, ts text, role text,
  digest text, tool text, status text, model text, text text,
  primary key (harness, session, i));
create table if not exists edges (
  harness text, session text, i integer, ts text, kind text, dst text);
create index if not exists edges_dst on edges (dst);
create index if not exists edges_kind on edges (kind);
create virtual table if not exists scent using fts5(
  harness unindexed, session unindexed, kind unindexed, i unindexed, ts unindexed,
  text, chunk unindexed, tokenize='porter unicode61');
create table if not exists hot (
  key text primary key, kind text, query text, n integer, sessions integer,
  payload text, rev integer, built text);
create table if not exists meta (k text primary key, v text);
create table if not exists docs (
  id text primary key, label text, name text, slug text, dated text,
  rel text, digest text, sections integer);
create table if not exists doc_sections (
  doc text, idx integer, heading text, text text, primary key (doc, idx));
create virtual table if not exists docs_fts using fts5(
  heading, text, doc unindexed, idx unindexed, label unindexed,
  tokenize='porter unicode61');
"""


def _archive_version(con: sqlite3.Connection) -> str | None:
    """The schema marker: the version, 'legacy' for a database that never had
    one (hand-built fixtures), or None for a `mem`-built index from before the
    marker — the case that must be refused."""
    try:
        row = con.execute("select v from meta where k = 'schema'").fetchone()
    except sqlite3.OperationalError:
        return "legacy"
    return row[0] if row else None


def _archive_ok(con: sqlite3.Connection) -> bool:
    return _archive_version(con) in (str(SCHEMA_VERSION), "legacy")


def open_archive(create: bool = False) -> sqlite3.Connection | None:
    if not ARCHIVE_DB.exists():
        if not create:
            return None
        ARCHIVE_DB.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(ARCHIVE_DB, timeout=30)
    con.row_factory = sqlite3.Row
    if create:
        # WAL so a recall during the nightly rebuild reads the last committed
        # state instead of blocking behind it.
        con.execute("pragma journal_mode=wal")
        con.executescript(SCHEMA)
        if not _archive_ok(con):
            # The archive is derived from raw/, so the migration is to drop it.
            # Readers treat a wrong version as "no index" and say so, rather
            # than running a query against columns that are not there.
            con.close()
            for suffix in ("", "-wal", "-shm"):
                pathlib.Path(str(ARCHIVE_DB) + suffix).unlink(missing_ok=True)
            con = sqlite3.connect(ARCHIVE_DB, timeout=30)
            con.row_factory = sqlite3.Row
            con.execute("pragma journal_mode=wal")
            con.executescript(SCHEMA)
        con.execute("insert or replace into meta (k, v) values ('schema', ?)",
                    (str(SCHEMA_VERSION),))
        con.commit()
    elif not _archive_ok(con):
        con.close()
        return None
    return con


# How much text one FTS row holds. A longer section is split on paragraph
# boundaries rather than truncated: a cap keeps bm25 comparable across rows, and
# splitting keeps the tail searchable.
DOC_SECTION_CHARS = 2400


def _doc_chunks(body: str, limit: int = DOC_SECTION_CHARS) -> list[str]:
    """Split a long section on blank lines, so no text falls out of the index.

    Truncating at the cap was simpler and lost 12% of this corpus: the long
    plan sections (task lists, transcripts of a decision) are exactly the ones
    whose tail nobody would find again.
    """
    if len(body) <= limit:
        return [body]
    out: list[str] = []
    current = ""
    for block in re.split(r"\n\s*\n", body):
        block = block.strip()
        if not block:
            continue
        while len(block) > limit:  # one block larger than a chunk (a table)
            out.append(block[:limit])
            block = block[limit:]
        if current and len(current) + len(block) + 2 > limit:
            out.append(current)
            current = block
        else:
            current = f"{current}\n\n{block}" if current else block
    if current:
        out.append(current)
    return out


def _turn_chunks(body: str, limit: int = SCENT_CHARS) -> list[str]:
    """Split a turn's body into searchable windows instead of truncating it.

    The index used to hold only the first SCENT_CHARS of a turn: measured over
    this corpus, 16,922 of 59,259 turns (29%) had text past that cut and 62% of
    all characters were unreachable — the tail of a build log, which is where
    the error is. Windows break on a newline near the limit, then a space, so
    words stay whole; a phrase straddling two windows is the one thing this
    cannot match, and `mem show` still prints the body whole.
    """
    if len(body) <= limit:
        return [body]
    out: list[str] = []
    rest = body
    while len(rest) > limit:
        cut = rest.rfind("\n", limit // 2, limit)
        if cut < 0:
            cut = rest.rfind(" ", limit // 2, limit)
        if cut < 0:
            cut = limit
        out.append(rest[:cut])
        rest = rest[cut:].lstrip("\n ")
    if rest:
        out.append(rest)
    return [piece for piece in out if piece.strip()]


def doc_sections(text: str) -> list[tuple[str, str]]:
    """Split a doc into (heading, body) sections at its ATX headings.

    One FTS row per section, not per file, for the same reason the archive
    indexes turns rather than sessions: a hit should name the part that matched
    (`Symptom`, `Fix`) and bm25 should not be diluted by everything else the
    file happens to mention. Fenced code is skipped so a `##` comment inside a
    snippet does not open a section.
    """
    sections: list[tuple[str, str]] = []
    heading, body, fenced = "", [], False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
        match = None if fenced else re.match(r"^#{1,3}\s+(.*\S)\s*$", line)
        if match:
            if heading or body:
                sections.append((heading, "\n".join(body)))
            heading, body = match.group(1).strip(), []
        else:
            body.append(line)
    if heading or body:
        sections.append((heading, "\n".join(body)))
    out: list[tuple[str, str]] = []
    for h, b in sections:
        # The heading repeats on every chunk of a long section: a hit from the
        # tail still has to say which part of the doc it came from.
        out.extend((h, part) for part in _doc_chunks(b.strip()) if part)
    return out


def _doc_roots(include_archive: bool = True) -> list[tuple[str, pathlib.Path]]:
    """The curated roots to index. docs/archive is opt-in for recall, but always
    indexed when present: a doc that is not in the index cannot be filtered to.
    """
    roots = [(label, root) for label, root in DOC_ROOTS if root.exists()]
    if include_archive and not _DOC_ENV:
        archive = HOME / "docs" / "archive"
        if archive.exists():
            roots.append(("archive", archive))
    return roots


def doc_candidates(roots=None) -> dict[str, tuple]:
    """One file per doc id, across every curated root.

    A lesson can exist twice: the edit checkout, and the applied copy `nr`
    builds from it. The copy written last wins — an applied commit is newer than
    the checkout's file, an uncommitted edit is newer than the applied copy —
    and on equal mtimes the shorter path wins, which keeps the applied copy's
    `docs/...` locator for the common case. Both indexes use this so the FTS
    text and the vector are never taken from different copies.
    """
    chosen: dict[str, tuple] = {}
    for label, root in (_doc_roots() if roots is None else roots):
        paths = [root] if root.is_file() else sorted(root.rglob("*.md"))
        for path in paths:
            # An index file is a list of links; a hit there points at a lesson
            # without being one.
            if path.name == "README.md":
                continue
            base = root if root.is_dir() else root.parent
            try:
                inner = path.relative_to(base).as_posix()
                stamp = path.stat().st_mtime
            except OSError:
                continue
            doc_id = f"{label}/{inner}"
            previous = chosen.get(doc_id)
            if previous is None or (stamp, -len(str(path))) > (previous[0], -len(str(previous[1]))):
                chosen[doc_id] = (stamp, path, label)
    return chosen


def index_docs(con: sqlite3.Connection, roots=None, sweep: bool = True) -> dict:
    """The curated markdown as FTS rows, one per section, incremental by file.

    Keyed by `label/name`, not by path: the same lesson exists twice on this
    machine (the edit checkout and the applied copy `nr` builds from it), and
    two rows for one lesson would answer the same question twice. `doc_candidates`
    picks the copy, and `rel` is the locator a hit prints; either copy opens.
    """
    stats = {"docs": 0, "doc_sections": 0, "docs_skipped": 0}
    seen: set[str] = set()
    for doc_id, (_stamp, path, label) in sorted(doc_candidates(roots).items()):
        seen.add(doc_id)
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if len(text.strip()) < MIN_UNIT_CHARS:
            continue
        # The digest covers the sections, not the file: changing the splitter
        # (a chunk cap, a heading rule) changes what is indexed without
        # changing a byte on disk, and a file-level digest would keep the old
        # rows forever.
        sections = doc_sections(text)
        digest = hashlib.sha256(
            "\x00".join(f"{h}\n{b}" for h, b in sections).encode()).hexdigest()[:16]
        try:
            rel = str(path.relative_to(HOME))
        except ValueError:
            rel = str(path)
        stamped = re.match(r"(\d{4}-\d{2}-\d{2})", path.name)
        dated = stamped.group(1) if stamped else dt.date.fromtimestamp(
            path.stat().st_mtime).isoformat()
        row = con.execute("select digest from docs where id = ?", (doc_id,)).fetchone()
        if row and row["digest"] == digest:
            # Same text: refresh the locator and label in case the chosen copy
            # moved (an apply rewrites the built one), and keep the row.
            con.execute("update docs set rel = ?, label = ?, dated = ? where id = ?",
                        (rel, label, dated, doc_id))
            stats["docs_skipped"] += 1
            continue
        con.execute("delete from doc_sections where doc = ?", (doc_id,))
        con.execute("delete from docs_fts where doc = ?", (doc_id,))
        con.executemany(
            "insert into doc_sections (doc, idx, heading, text) values (?,?,?,?)",
            [(doc_id, i, h, b) for i, (h, b) in enumerate(sections)])
        con.executemany(
            "insert into docs_fts (heading, text, doc, idx, label) values (?,?,?,?,?)",
            [(h, b, doc_id, i, label) for i, (h, b) in enumerate(sections)])
        con.execute(
            "insert or replace into docs (id, label, name, slug, dated, rel, digest, "
            "sections) values (?,?,?,?,?,?,?,?)",
            (doc_id, label, path.name, path.stem, dated, rel, digest, len(sections)))
        con.commit()
        stats["docs"] += 1
        stats["doc_sections"] += len(sections)
    if sweep:
        # A doc deleted from disk must stop answering.
        for (doc_id,) in con.execute("select id from docs").fetchall():
            if doc_id not in seen:
                con.execute("delete from docs where id = ?", (doc_id,))
                con.execute("delete from doc_sections where doc = ?", (doc_id,))
                con.execute("delete from docs_fts where doc = ?", (doc_id,))
        con.commit()
    return stats


def _doc_label(path: pathlib.Path) -> str:
    """The label the indexer gives this file's directory, if it knows it.

    `mem learn` writes into the repo's docs/learnings while the indexer walks
    the home-manager copy in ~/docs — same lesson, and it must land on the same
    `label/name` id, or the next full index would add a second row for it. The
    fallback is the label of that copy.
    """
    for label, root in _doc_roots():
        base = root if root.is_dir() else root.parent
        try:
            if path.parent.resolve() == base.resolve():
                return label
        except OSError:
            continue
    return "learnings"


def index_doc_file(path: pathlib.Path) -> None:
    """Index one just-written doc, so a lesson is findable the moment it lands.

    Best effort by design: no archive.db means there is no index to update (the
    next `mem index` builds it), and a failure here must never lose the entry
    that was just written.
    """
    if not ARCHIVE_DB.exists() or not path.exists():
        return
    try:
        con = open_archive(create=True)
        try:
            index_docs(con, roots=[(_doc_label(path), path)], sweep=False)
        finally:
            con.close()
    except (OSError, sqlite3.Error):
        pass


def session_summary(harness: str, session: str) -> tuple[str, str]:
    """(body, source digest) of a session's summary. A decline is an absence."""
    path = SUMMARIES / harness / f"{session}.md"
    if not path.exists():
        return "", ""
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return "", ""
    rest = text[3:] if text.startswith("---") else text
    meta, _, body = rest.partition("---")
    if "declined: true" in meta:
        return "", ""
    return body.strip(), stored_digest(path)


def index_archive(dry_run: bool = False) -> dict:
    """Rebuild archive.db from raw/, skipping sessions that have not changed.

    Incremental by session, not by turn: turns are append-only, so a session
    whose turns.jsonl and summary are byte-identical to the last build needs no
    work, and the nightly pass stays proportional to what was actually used.
    """
    stats = {"sessions": 0, "turns": 0, "skipped": 0, "summaries": 0}
    con = None if dry_run else open_archive(create=True)
    for manifest_file in sorted(RAW_DIR.glob("sessions/*/*/*/*/session.json")):
        folder = manifest_file.parent
        turns_file = folder / "turns.jsonl"
        if not turns_file.exists():
            continue
        harness = manifest_file.parts[-5]
        session = folder.name
        try:
            manifest = json.loads(manifest_file.read_text())
            raw_turns = turns_file.read_bytes()
        except (OSError, ValueError):
            continue
        summary, summary_digest = session_summary(harness, session)
        # Edges are an input too: a re-extraction changes them without touching
        # a turn, and the archive rows must follow.
        try:
            edges_digest = hashlib.sha256((folder / "edges.jsonl").read_bytes()).hexdigest()
        except OSError:
            edges_digest = "none"
        stamp = f"{hashlib.sha256(raw_turns).hexdigest()}:{summary_digest}:{edges_digest}"
        if con is not None:
            row = con.execute("select built from sessions where harness=? and session=?",
                              (harness, session)).fetchone()
            if row and row["built"] == stamp:
                stats["skipped"] += 1
                continue
        if dry_run:
            stats["sessions"] += 1
            continue
        # Keyed by turn number, not appended: two osaurus sessions re-ingested
        # turn 0, and the archive's contract is one row per (session, i). Last
        # occurrence wins, because a later line is the re-ingested truth.
        rows = {}
        for line in raw_turns.decode("utf-8", "replace").splitlines():
            if not line.strip():
                continue
            try:
                turn = json.loads(line)
            except ValueError:
                continue
            digest = turn.get("msg") or ""
            body, tool, status = message_meta(digest)
            rows[turn.get("i")] = (harness, session, turn.get("i"), turn.get("ts") or "",
                                   turn.get("role") or "", digest, tool, status,
                                   turn.get("model") or "", body[:SCENT_CHARS], body)
        rows = list(rows.values())
        edges = []
        try:
            for line in (folder / "edges.jsonl").read_text().splitlines():
                if not line.strip():
                    continue
                edge = json.loads(line)
                edges.append((harness, session, edge.get("turn"), edge.get("ts") or "",
                              edge.get("kind") or "", edge.get("dst") or ""))
        except (OSError, ValueError):
            pass
        con.execute("delete from turns where harness=? and session=?", (harness, session))
        con.execute("delete from edges where harness=? and session=?", (harness, session))
        con.execute("delete from scent where harness=? and session=?", (harness, session))
        con.executemany("insert into turns (harness, session, i, ts, role, digest, "
                        "tool, status, model, text) values (?,?,?,?,?,?,?,?,?,?)",
                        [row[:10] for row in rows])
        con.executemany("insert into edges (harness, session, i, ts, kind, dst) "
                        "values (?,?,?,?,?,?)", edges)
        con.executemany(
            "insert into scent (harness, session, kind, i, ts, text, chunk) "
            "values (?,?,?,?,?,?,?)",
            [(h, s, "turn", i, ts, piece, n)
             for h, s, i, ts, _role, _digest, _tool, _status, _model, _preview, body in rows
             for n, piece in enumerate(_turn_chunks(body))])
        if summary:
            con.execute("insert into scent (harness, session, kind, i, ts, text, chunk) "
                        "values (?,?,?,?,?,?,?)",
                        (harness, session, "summary", -1,
                         (rows[0][3] if rows else str(manifest.get("started") or "")),
                         summary, 0))
            stats["summaries"] += 1
        con.execute(
            "insert or replace into sessions (harness, session, started, ended, cwd, turns, "
            "models, summary, summary_digest, built) values (?,?,?,?,?,?,?,?,?,?)",
            (harness, session, str(manifest.get("started") or ""),
             str(manifest.get("ended") or ""), str(manifest.get("cwd") or ""), len(rows),
             ",".join(manifest.get("models") or []), summary, summary_digest, stamp))
        con.commit()
        stats["sessions"] += 1
        stats["turns"] += len(rows)
        stats["changed"] = stats.get("changed", 0) + 1
    if con is not None:
        stats.update(index_docs(con))
        if stats.get("changed"):
            # Anything derived from the log — `hot` is the first — is keyed to
            # this number, so a new event invalidates it without a scan.
            con.execute("insert into meta (k, v) values ('rev', '1') "
                        "on conflict(k) do update set v = cast(v as integer) + 1")
        con.execute("insert or replace into meta (k, v) values ('built', ?)",
                    (dt.datetime.now().isoformat(timespec="seconds"),))
        con.commit()
        con.close()
    return stats


def _fts_query(words: list[str], op: str = "OR") -> str:
    """OR of the quoted words, because BM25 is the ranker.

    The old archive path required every word (`_matches`), so a query a person
    would actually type returned nothing while a near-miss returned plausible
    neighbours with no way to tell which had happened. Scent is a partial match
    that leads somewhere; exactness belongs in `mem show`.

    `op="AND"` is for the curated docs, where a whole corpus of 74 short files
    is searched and a doc matching one word of five is noise: the caller runs
    AND first and fills in with OR only when that comes up short.
    """
    return f" {op} ".join('"' + w.replace('"', '""') + '"' for w in words)


def scent_hits(words: list[str], days: int, limit: int) -> list[dict] | None:
    """Ranked FTS5 hits over the archive, or None when there is no index.

    Summaries are budgeted separately from turns and emitted first, for the same
    reason the vector index separates docs from turns: 61k short turns outrank
    1k long summaries on any BM25 scale, so a global top-N returned no summary
    at all — the episode index the summarize stage exists to produce. Measured
    on "minecraft server": 10 summaries mention it and none reached the top 60
    rows until the classes were split.
    """
    con = open_archive()
    if con is None:
        return None

    def rank(kind: str, cap: int) -> list:
        try:
            return con.execute(
                "select harness, session, kind, i, ts, "
                "snippet(scent, 5, '…', '…', '…', 18) as snip, bm25(scent) as rank "
                "from scent where scent match ? and kind = ? "
                "order by rank, harness, session, kind, i limit ?",
                (_fts_query(words), kind, cap)).fetchall()
        except sqlite3.OperationalError:
            return []

    try:
        rows = rank("summary", max(limit, 3)) + rank("turn", max(limit * 8, 24))
    finally:
        con.close()
    cutoff = (dt.datetime.now() - dt.timedelta(days=days)).isoformat()[:19]
    hits = []
    seen = set()
    for row in rows:
        # One turn is several scent rows now, so a long body could fill the
        # whole budget with its own windows. The first row for a turn is its
        # best-ranked window, and that is the snippet worth showing.
        key = (row["harness"], row["session"], row["kind"], row["i"])
        if key in seen:
            continue
        seen.add(key)
        when = row["ts"] or ""
        if days and when and when[:19] < cutoff:
            continue
        anchor = f"session://{row['harness']}/{row['session']}"
        episode = row["kind"] == "summary"
        if not episode and row["i"] is not None:
            anchor += f"#turn-{row['i']}"
        hits.append({
            "when": when,
            "source": f"archive/{row['harness']}",
            "session": row["session"],
            "role": "summary" if episode else "",
            "text": " ".join((row["snip"] or "").split())[:SNIPPET_CHARS],
            # bm25() is negative and lower-is-better; flip it so every hit in
            # `recall` sorts the same way (higher score first). Not rounded to
            # 4 places: on a small corpus bm25 differences are ~1e-6, and
            # collapsing them would let the display's recency tiebreak
            # overrule the ranking.
            "score": -row["rank"],
            "anchor": anchor,
        })
    return hits
