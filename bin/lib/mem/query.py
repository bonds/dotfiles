"""Archive and docs search (FTS + fallback) and anchor display."""

from __future__ import annotations

import datetime as dt
import json
import math
import pathlib
import re
import sqlite3

from .archive import archive_index, message_text
from .archive_db import _fts_query, open_archive, scent_hits
from .core import (
    ARCHIVE_DB,
    DOC_ROOTS,
    HOME,
    RAW_DIR,
    _MESSAGES,
    _matches,
    _rg_files,
    _snippet,
    die,
)


def recall_archive(words, days, limit) -> list[dict]:
    """Search the archived messages, then resolve them to sessions and turns.

    Ranked FTS5 first (archive.db); the rg scan below is the fallback for a
    machine that has ingested but not indexed, and it is the old contract —
    every word, in message order, no ranking.
    """
    ranked = scent_hits(words, days, limit)
    if ranked is not None:
        return ranked
    if not _MESSAGES.is_dir():
        return []
    pattern = "|".join(re.escape(w) for w in words)
    digests = [pathlib.Path(line).stem
               for line in _rg_files(pattern, _MESSAGES, ignore_case=True)]
    if not digests:
        return []
    cutoff = (dt.datetime.now() - dt.timedelta(days=days)).isoformat()[:19]
    index = archive_index()
    by_session: dict = {}
    for digest in digests:
        for harness, session, ts, role in index.get(digest, []):
            if ts and ts[:19] < cutoff:
                continue
            text = message_text(digest)
            if not text:
                continue
            # rg is a prefilter, not the matcher: it finds files holding ANY of
            # the words, and this path used to stop there, so a four-word query
            # "matched" a thousand messages. The store paths require every word
            # (`_matches`); the archive has to agree or hybrid search inherits
            # the noise.
            if not _matches(text, words):
                continue
            lower = text.lower()
            by_session.setdefault((harness, session), []).append({
                "when": ts or "",
                "source": f"archive/{harness}",
                "session": session,
                "role": role,
                "text": _snippet(text, words, width=200),
                "digest": digest,
                "score": sum(1 for word in words if word.lower() in lower),
            })
    # Cap while collecting, not after: truncating first let one long session
    # take every slot, because it is both the largest and the most recent.
    hits = []
    for group in by_session.values():
        group.sort(key=lambda h: (h["score"], h["when"]), reverse=True)
        hits.extend(group[:2])
    return hits


def recall_docs(words, days, limit, include_archive=False) -> list:
    """Search the curated markdown: the distilled layer, not the transcripts.

    Separate root rather than extra content in the archive: a learnings entry and
    the session that produced it *should* both match a query — that is the
    provenance chain, not duplication — so the two are labelled and merged.
    """
    roots = [(label, root) for label, root in DOC_ROOTS if root.exists()]
    if include_archive:
        roots.append(("archive", HOME / "docs" / "archive"))
    if not roots:
        return []

    pattern = "|".join(re.escape(w) for w in words)
    cutoff = (dt.date.today() - dt.timedelta(days=days)).isoformat()
    hits = []
    seen: set[tuple[str, str]] = set()
    for label, root in roots:
        for found in _rg_files(pattern, root, ignore_case=True):
            path = pathlib.Path(found)
            # An index file is a list of links; a hit there points at a lesson
            # without being one.
            if path.name == "README.md":
                continue
            # The edit checkout and the applied copy hold the same lesson; the
            # applied one is walked first, so it wins the locator here too.
            if (label, path.name) in seen:
                continue
            seen.add((label, path.name))
            stamped = re.match(r"(\d{4}-\d{2}-\d{2})", path.name)
            when = stamped.group(1) if stamped else dt.date.fromtimestamp(
                path.stat().st_mtime).isoformat()
            if when < cutoff:
                continue
            body = path.read_text()
            text = ""
            for line in body.splitlines():
                if all(word.lower() in line.lower() for word in words):
                    text = _snippet(line, words, width=200)
                    break
            lower = body.lower()
            hits.append({
                "when": when,
                "source": f"docs/{label}",
                "session": path.stem,
                "role": "",
                "text": text or _snippet(body[:4000], words, width=200),
                "score": sum(1 for word in words if word.lower() in lower),
            })
    return hits


def _idf_coverage(con: sqlite3.Connection, words: list[str]) -> dict[str, float]:
    """The share of the query's IDF mass each doc matches, keyed by doc id.

    BM25 carries an IDF term, but its tf/length normalisation can outvote it:
    the screen-recording probe ranked a doc that matched nine words of the
    question's scaffolding above the doc holding the answer, 13.9 to 13.1,
    while their IDF mass said the reverse, 8.0 to 6.5. Weighting a partial
    match by how specific what it covers is keeps the ranker on the answer.

    The multiplier is `1 + share`, not `share`: a bare product reordered every
    close call and read 14/22 top-1 on the recall eval, while the blend reads
    16/22 top-1 and 19/22 top-3 against the unweighted 16 and 18, and moves
    this probe from rank 3 to rank 1.
    """
    n = con.execute("select count(*) from docs").fetchone()[0]
    if not n:
        return {}
    weights: list[tuple[float, set[str]]] = []
    for word in dict.fromkeys(words):
        matched = {row[0] for row in con.execute(
            "select doc from docs_fts where docs_fts match ?", (_fts_query([word]),))}
        df = len(matched)
        # A word in more than half the corpus has no positive IDF; FTS5 clamps
        # that to a token weight, and so does this.
        weights.append((max(math.log((n - df + 0.5) / (df + 0.5)), 1e-6), matched))
    total = sum(weight for weight, _ in weights)
    if not total:
        return {}
    mass: dict[str, float] = {}
    for weight, matched in weights:
        for doc in matched:
            mass[doc] = mass.get(doc, 0.0) + weight
    return {doc: share / total for doc, share in mass.items()}


def recall_docs_indexed(words, days, limit, include_archive=False) -> list[dict] | None:
    """BM25 over the curated docs; None when there is no index to read.

    None, not [], is the "no index" answer: an empty result is a real answer and
    the caller must not replace it with an unranked rg scan.

    AND first, OR to fill: a doc that matches every word is what the asker
    meant, and only when the corpus has nothing that precise does a partial
    match earn a place — the same two-stage shape the archive path uses, in the
    other order, because 74 short docs are cheap to be strict about.
    """
    if not ARCHIVE_DB.exists():
        return None
    con = None
    try:
        con = open_archive()
        cutoff = (dt.date.today() - dt.timedelta(days=days)).isoformat()
        sql = ("select d.id, d.label, d.name, d.slug, d.dated, d.rel, f.heading, "
               "snippet(docs_fts, 1, '«', '»', '…', 24) as frag, "
               "substr(f.text, 1, 240) as head, bm25(docs_fts, 5.0, 1.0) as rank "
               "from docs_fts f join docs d on d.id = f.doc "
               "where docs_fts match ? and d.dated >= ?")
        if not include_archive:
            sql += " and d.label != 'archive'"
        sql += " order by rank, d.id limit ?"
        rows = con.execute(sql, (_fts_query(words, "AND"), cutoff, limit)).fetchall()
        coverage: dict[str, float] = {}
        if len({row["id"] for row in rows}) < limit:
            # Fetch wide, then rank: an IDF-aware score can promote a doc that
            # BM25 put below the cut, and a row never fetched cannot be ranked.
            wide = max(limit * 4, 12)
            rows += con.execute(sql, (_fts_query(words, "OR"), cutoff, wide)).fetchall()
            coverage = _idf_coverage(con, words)
    except sqlite3.Error:
        return None
    finally:
        if con is not None:
            con.close()
    best: dict[str, dict] = {}
    for row in rows:
        # The matched passage, not the file's first line: a lesson is read from
        # the part that answers the question.
        frag = " ".join((row["frag"] or "").split()) or _snippet(row["head"] or "", words, 200)
        if not frag:
            continue
        hit = {
            "when": row["dated"],
            "source": f"docs/{row['label']}",
            "session": row["slug"],
            "role": "",
            "text": f"{row['heading']}: {frag}" if row["heading"] else frag,
            "score": -row["rank"] * (1.0 + coverage.get(row["id"], 1.0)),
            "doc": row["rel"],
        }
        previous = best.get(row["id"])
        if previous is None or hit["score"] > previous["score"]:
            best[row["id"]] = hit
    return sorted(best.values(), key=lambda h: (h["score"], h["when"], h["session"]),
                  reverse=True)[:limit]


# How much of a whole-session anchor `mem show` prints before it counts the
# rest. A turn anchor is always exact; this bound only applies when the anchor
# names the session (which is what a summary hit's anchor is).
SESSION_SHOW_TURNS = 20


def anchor_text(anchor: str, limit: int = SESSION_SHOW_TURNS) -> str:
    """Resolve an anchor to readable text. Raises ValueError rather than exiting,
    so the MCP server can return an error to the model instead of dying.

    `limit` bounds a whole-session anchor: a summary's anchor has no turn number,
    and the sessions summaries describe run to 500+ turns, so printing every one
    is hundreds of KB in a model's context for one hop. The head of the session
    plus a count is the honest answer; `mem show --all` prints the rest.
    """
    raw = anchor[len("session://"):] if anchor.startswith("session://") else anchor
    match = re.match(r"^(?P<harness>[\w-]+)/(?P<session>[^#]+)(?:#turn-(?P<turn>\d+))?$", raw)
    if not match:
        raise ValueError("anchor should look like session://<harness>/<session-id>#turn-N")
    harness, session, turn_no = match.group("harness"), match.group("session"), match.group("turn")

    found = list(RAW_DIR.glob(f"sessions/{harness}/*/*/{session}/turns.jsonl"))
    if not found:
        raise ValueError(f"no archived session {harness}/{session}")
    turns = [json.loads(line) for line in found[0].read_text().splitlines() if line.strip()]
    if turn_no is not None:
        picked = [t for t in turns if str(t.get("i")) == turn_no]
        if not picked:
            raise ValueError(f"turn {turn_no} not in {harness}/{session} (has {len(turns)})")
        turns = picked
    omitted = 0
    if limit and len(turns) > limit:
        omitted = len(turns) - limit
        turns = turns[:limit]

    # A session.json can be missing when an import stopped between writing the
    # turns and its manifest; showing the turns is still useful, so degrade.
    try:
        manifest = json.loads((found[0].parent / "session.json").read_text())
    except (OSError, json.JSONDecodeError):
        manifest = {}
    out = [f"{harness}/{session}  {str(manifest.get('started', ''))[:19]}  "
           f"{manifest.get('models') or manifest.get('model') or ''}"]
    for turn in turns:
        out.append(f"\n[{turn.get('i')}] {turn.get('role')}  {str(turn.get('ts'))[:19]}")
        if turn.get("model"):
            out.append(f"    model={turn['model']} tokens={turn.get('tokens')} "
                       f"cost={turn.get('cost_usd')} {('truncated' if turn.get('truncated') else '')}")
        text = message_text(turn["msg"])
        out.append("\n".join("    " + line for line in text.splitlines()[:60]) or "    (empty)")
    if omitted:
        out.append(f"\n… {omitted} more turn(s) — `mem show {anchor}` with --all, "
                   f"or one turn: {anchor}#turn-<N>")
    return "\n".join(out)


def show_anchor(anchor: str, all_turns: bool = False) -> int:
    try:
        print(anchor_text(anchor, limit=0 if all_turns else SESSION_SHOW_TURNS))
    except ValueError as exc:
        die(str(exc), 1)
    return 0
