"""The vector index: embeddings, packing, and semantic search."""

from __future__ import annotations

import array
import datetime as dt
import hashlib
import json
import math
import operator
import os
import pathlib
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from .archive import canonical, message_text, session_edges, write_atomic
from .archive_db import doc_candidates, index_archive, open_archive
from .core import (
    EMBED_BACKOFF,
    EMBED_BATCH,
    EMBED_CHARS,
    EMBED_JOBS,
    EMBED_MODEL,
    EMBED_URL,
    INDEX_DAYS,
    INDEX_DB,
    INDEX_DIR,
    MIN_UNIT_CHARS,
    RAW_DIR,
    SEMANTIC_FLOOR_CAP,
    SEMANTIC_MARGIN,
    SEMANTIC_MIN_SCORE,
    SNIPPET_CHARS,
    VECTOR_CODEC,
    _words,
    die,
)
from .hot import hot_refresh


def embed_api_key() -> str | None:
    explicit = os.environ.get("MEM_EMBED_KEY")
    if explicit:
        return explicit
    path = pathlib.Path(os.environ.get("MEM_EMBED_KEY_FILE", "/run/agenix/hermes-deepinfra"))
    try:
        text = path.read_text()
    except OSError:
        return None
    for line in text.splitlines():
        if line.startswith("DEEPINFRA_API_KEY="):
            return line.split("=", 1)[1].strip() or None
    return None


def embed_texts(texts: list[str]) -> list[list[float]] | None:
    """Vectors for `texts`, or None when no embedder is configured or it failed.

    None is a signal, not an error: every caller falls back to keyword search.
    """
    if not texts:
        return []
    command = os.environ.get("MEM_EMBED_CMD")
    if command:
        try:
            proc = subprocess.run(
                command, shell=True, input=json.dumps(texts),
                capture_output=True, text=True, timeout=600,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"mem: embedder failed ({exc})", file=sys.stderr)
            return None
        if proc.returncode != 0:
            print(f"mem: embedder failed: {proc.stderr.strip()[:200]}", file=sys.stderr)
            return None
        try:
            vectors = json.loads(proc.stdout)
        except ValueError:
            print("mem: embedder did not return JSON", file=sys.stderr)
            return None
        if not isinstance(vectors, list) or len(vectors) != len(texts):
            print("mem: embedder returned the wrong number of vectors", file=sys.stderr)
            return None
        return vectors

    key = embed_api_key()
    if not key:
        return None
    vectors = []
    for start in range(0, len(texts), EMBED_BATCH):
        batch = texts[start : start + EMBED_BATCH]
        payload = json.dumps({"model": EMBED_MODEL, "input": batch}).encode()
        request = urllib.request.Request(
            EMBED_URL,
            data=payload,
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                body = json.loads(response.read())
        except (urllib.error.URLError, OSError, ValueError) as exc:
            # A cold build is ~1600 requests; one transient timeout must not
            # throw away the batches already committed.
            last = exc
            for delay in EMBED_BACKOFF:
                time.sleep(delay)
                try:
                    with urllib.request.urlopen(request, timeout=120) as response:
                        body = json.loads(response.read())
                    last = None
                    break
                except (urllib.error.URLError, OSError, ValueError) as retry_exc:
                    last = retry_exc
            if last is not None:
                print(f"mem: embeddings unavailable ({last})", file=sys.stderr)
                return None
        data = sorted(body.get("data") or [], key=lambda item: item.get("index", 0))
        if len(data) != len(batch):
            print("mem: embeddings returned the wrong number of vectors", file=sys.stderr)
            return None
        vectors.extend(item["embedding"] for item in data)
    return vectors


_mul = operator.mul


def pack_vector(vec) -> bytes:
    """Normalised int8, so a dot product is the cosine and the table stays small."""
    norm = math.sqrt(sum(float(v) * float(v) for v in vec)) or 1.0
    return bytes(max(-127, min(127, round(float(v) / norm * 127))) & 0xFF for v in vec)


def unpack_vector(blob: bytes):
    return array.array("b", blob)


def dot(query_vec, vec) -> float:
    """Cosine of two int8 vectors (both were normalised to +-127 before packing).

    `map(mul, …)` rather than a generator expression: this runs 22k times per
    query over 1024 dimensions, and the generator frame costs as much as the
    multiply — measured 0.24 s -> 0.14 s for 4000 rows.
    """
    return sum(map(_mul, query_vec, vec)) / (127.0 * 127.0)


def open_index(create: bool = True) -> sqlite3.Connection | None:
    """The index connection, or None when it does not exist and `create` is False.

    A dry run must not create the database: "nothing written" is the only thing
    that makes `--dry-run` trustworthy.
    """
    if not INDEX_DB.exists() and not create:
        return None
    INDEX_DIR.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(INDEX_DB)
    columns = {row[1] for row in con.execute("pragma table_info(vec)")}
    meta = {}
    if columns:
        try:
            meta = dict(con.execute("select k, v from meta"))
        except sqlite3.OperationalError:
            meta = {}
    if columns and ("text" not in columns or meta.get("codec") != VECTOR_CODEC):
        # The index is derived data, so an older schema or codec is rebuilt
        # rather than migrated: the archive it comes from is the record.
        print("mem: rebuilding the index (schema or codec changed)", file=sys.stderr)
        con.execute("drop table if exists vec")
        con.execute("drop table if exists meta")
        columns = set()
    con.execute(
        "CREATE TABLE IF NOT EXISTS vec (key TEXT PRIMARY KEY, kind TEXT, ref TEXT, "
        "harness TEXT, when_ TEXT, role TEXT, text_hash TEXT, dim INTEGER, "
        "text TEXT, vec BLOB)"
    )
    con.execute("CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT)")
    con.execute("CREATE INDEX IF NOT EXISTS vec_when ON vec(when_)")
    return con


def index_units(days: int = INDEX_DAYS, roots=None):
    """The units worth embedding: one per archived turn, one per curated doc."""
    cutoff = (dt.datetime.now() - dt.timedelta(days=days)).isoformat()[:19]
    for path in sorted(RAW_DIR.glob("sessions/*/*/*/*/turns.jsonl")):
        harness = path.parts[-5]
        session = path.parent.name
        try:
            lines = path.read_text().splitlines()
        except OSError:
            continue
        for line in lines:
            if not line.strip():
                continue
            try:
                turn = json.loads(line)
            except ValueError:
                continue
            when = str(turn.get("ts") or "")
            if when and when[:19] < cutoff:
                continue
            text = message_text(turn.get("msg") or "")[:EMBED_CHARS]
            if len(text.strip()) < MIN_UNIT_CHARS:
                continue
            yield {
                "key": f"turn:{harness}/{session}/{turn.get('i')}",
                "kind": "turn",
                "ref": session,
                "harness": harness,
                "when": when,
                "role": turn.get("role") or "",
                "text": text,
            }
    for doc_id, (stamp, path, label) in sorted(doc_candidates(roots).items()):
        try:
            text = path.read_text()
        except OSError:
            continue
        if len(text.strip()) < MIN_UNIT_CHARS:
            continue
        # The same id the docs FTS uses (`label/path-under-root`): docs/archive
        # holds two `photos-direct-rsync.md`, and a name-only key made them one
        # vector — one of the two was never searchable, in either index.
        yield {
            "key": f"doc:{doc_id}",
            "kind": "doc",
            "ref": path.stem,
            "harness": label,
            "when": dt.datetime.fromtimestamp(stamp).isoformat()[:19],
            "role": "",
            "text": text[:EMBED_CHARS],
        }


def cmd_index(args) -> int:
    # The structural view first: it is local, needs no embedder, and is what
    # `mem query` and the ranked recall path read. A machine with no key still
    # gets the whole L1 layer.
    archive = index_archive(dry_run=getattr(args, "dry_run", False))
    print(f"mem: archive.db {archive['sessions']} session(s), {archive['turns']} turn(s), "
          f"{archive['summaries']} summary(ies), {archive['skipped']} unchanged", flush=True)
    if not getattr(args, "dry_run", False):
        hot = hot_refresh()
        print(f"mem: hot {hot['hot']} question(s) from {hot['commands']} command(s)", flush=True)
        print(f"mem: docs {archive['docs']} doc(s), {archive['doc_sections']} section(s), "
              f"{archive['docs_skipped']} unchanged", flush=True)
    units = list(index_units(getattr(args, "days", INDEX_DAYS)))
    if getattr(args, "docs_only", False):
        units = [u for u in units if u["kind"] == "doc"]
    con = open_index(create=not args.dry_run)
    stored_model = dict(con.execute("select k, v from meta")).get("model") if con else None
    if stored_model and stored_model != EMBED_MODEL and not args.rebuild:
        die(
            f"the index was built with {stored_model}, not {EMBED_MODEL} — vectors from "
            "two models cannot be compared; pass --rebuild to throw the old one away"
        )
    if args.rebuild:
        con.execute("delete from vec")
        con.execute("delete from meta")
        con.commit()
    if con:
        con.execute("insert or replace into meta (k, v) values ('codec', ?)", (VECTOR_CODEC,))
        con.execute("insert or replace into meta (k, v) values ('model', ?)", (EMBED_MODEL,))
        con.commit()
        # The docs sweep above deletes ids that left the disk; the vector table
        # has no foreign key, so its rows must follow, or a semantic hit points
        # at a file that is gone.
        archive_con = open_archive()
        live = {f"doc:{doc}" for (doc,) in archive_con.execute("select id from docs")} \
            if archive_con else set()
        if archive_con:
            archive_con.close()
        stale = [(key,) for (key,) in con.execute(
            "select key from vec where key like 'doc:%'") if key not in live]
        if stale:
            con.executemany("delete from vec where key = ?", stale)
            con.commit()
    todo = []
    for unit in units:
        digest = hashlib.sha256(unit["text"].encode()).hexdigest()[:16]
        row = (
            con.execute("select text_hash from vec where key = ?", (unit["key"],)).fetchone()
            if con
            else None
        )
        if row and row[0] == digest:
            continue
        todo.append((unit, digest))
    if args.limit:
        todo = todo[: args.limit]
    print(f"mem: {len(units)} unit(s) in range, {len(todo)} to embed")
    if args.dry_run:
        for unit, _ in todo[:10]:
            print(f"  {unit['key']}")
        return 0
    if not todo:
        return 0
    embedded = 0
    batches = [todo[i : i + EMBED_BATCH] for i in range(0, len(todo), EMBED_BATCH)]
    jobs = max(1, getattr(args, "jobs", EMBED_JOBS))

    def fetch(batch):
        return batch, embed_texts([unit["text"] for unit, _ in batch])

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        for batch, vectors in pool.map(fetch, batches):
            if vectors is None:
                con.commit()
                die(
                    f"no embedder: set MEM_EMBED_CMD, or MEM_EMBED_KEY (or make "
                    f"{EMBED_MODEL} reachable at {EMBED_URL}) — {embedded} unit(s) indexed so far"
                )
            for (unit, digest), vector in zip(batch, vectors, strict=True):
                con.execute(
                    "insert or replace into vec (key, kind, ref, harness, when_, role, "
                    "text_hash, dim, text, vec) values (?,?,?,?,?,?,?,?,?,?)",
                    (
                        unit["key"], unit["kind"], unit["ref"], unit["harness"],
                        unit["when"], unit["role"], digest, len(vector),
                        unit["text"][:SNIPPET_CHARS],
                        pack_vector(vector),
                    ),
                )
            embedded += len(batch)
            con.commit()
            print(f"  {embedded}/{len(todo)} embedded", flush=True)
    con.execute("insert or replace into meta (k, v) values ('model', ?)", (EMBED_MODEL,))
    con.execute("insert or replace into meta (k, v) values ('codec', ?)", (VECTOR_CODEC,))
    con.execute(
        "insert or replace into meta (k, v) values ('built', ?)",
        (dt.datetime.now().isoformat(timespec="seconds"),),
    )
    con.commit()
    print(f"mem: index at {INDEX_DB} — {con.execute('select count(*) from vec').fetchone()[0]} unit(s)")
    return 0


def cmd_reextract_edges(args) -> int:
    """Rebuild edges.jsonl from the stored messages, then the archive rows.

    Edges are derived from the log, so a changed extractor (a wider failure
    phrase, a better class for a traceback) can rebuild them without re-ingesting
    the sessions — the messages, the turns and the manifests are untouched.
    """
    scanned = rewritten = unchanged = 0
    for manifest_file in sorted(RAW_DIR.glob("sessions/*/*/*/*/session.json")):
        folder = manifest_file.parent
        turns_file = folder / "turns.jsonl"
        if not turns_file.exists():
            continue
        try:
            manifest = json.loads(manifest_file.read_text())
            turns = [json.loads(line) for line in turns_file.read_text().splitlines()
                     if line.strip()]
        except (OSError, ValueError):
            continue
        scanned += 1
        text = "".join(canonical(edge) + "\n" for edge in session_edges(manifest, turns))
        path = folder / "edges.jsonl"
        try:
            before = path.read_text()
        except OSError:
            before = ""
        if before == text:
            unchanged += 1
            continue
        rewritten += 1
        if args.dry_run:
            continue
        if text:
            write_atomic(path, text)
        else:
            path.unlink(missing_ok=True)
    print(f"mem: edges re-extracted — {scanned} session(s), {rewritten} rewritten, "
          f"{unchanged} unchanged", flush=True)
    if args.dry_run:
        return 0
    stats = index_archive()
    print(f"mem: archive.db rebuilt — {stats['sessions']} session(s) processed, "
          f"{stats['turns']} turn(s), {stats['skipped']} unchanged", flush=True)
    return 0


def semantic_hits(query: str, days: int, limit: int, min_score: float = SEMANTIC_MIN_SCORE,
                  snippet: int = SNIPPET_CHARS) -> list[dict] | None:
    """Nearest archived turns and curated docs to `query`, or None if unavailable."""
    if not INDEX_DB.exists():
        return None
    con = open_index()
    if not con.execute("select 1 from vec limit 1").fetchone():
        return None
    # Vectors from two models are not comparable, and a silent empty answer is
    # the worst way to find that out.
    stored_model = dict(con.execute("select k, v from meta")).get("model")
    if stored_model and stored_model != EMBED_MODEL:
        print(
            f"mem: the index was built with {stored_model}, not {EMBED_MODEL} — "
            "rebuild it with `mem index --rebuild`",
            file=sys.stderr,
        )
        return None
    vectors = embed_texts([query])
    if not vectors:
        return None
    query_vec = unpack_vector(pack_vector(vectors[0]))
    cutoff = (dt.datetime.now() - dt.timedelta(days=days)).isoformat()[:19]
    scored = []
    for key, kind, ref, harness, when, role, text, blob in con.execute(
        "select key, kind, ref, harness, when_, role, text, vec from vec"
    ):
        if when and when[:19] < cutoff:
            continue
        vec = unpack_vector(blob)
        if len(vec) != len(query_vec):
            continue
        score = dot(query_vec, vec)
        scored.append((score, kind, ref, harness, when, role, text, key))
    scored.sort(reverse=True)
    # Curated docs and transcripts share a score scale but not a distribution: a
    # 3 KB learnings entry is a long, diffuse vector, so its best match sits
    # several points below a short turn's. Taking one global top-N therefore
    # returned *no* curated document for 22 of 22 realistic queries
    # (evals/recall.sh): the distilled answer was in the index and never in the
    # result, which inverts the whole reason the docs are indexed. Budget the
    # two classes separately, docs first — the order the display already wanted.
    docs = [row for row in scored if row[1] == "doc"]
    turns = [row for row in scored if row[1] != "doc"]
    # Spend the turn budget on sessions, not on one chatty session's
    # near-duplicates: keep the best hit per (session, role) before the floor
    # and the `limit*4` cut. A session whose best turn scored 0.62 was invisible
    # whenever 24 turns from other sessions outranked it — the budget cut it
    # before the floor ever judged it, and the display never showed the session
    # that answered. Rows are already sorted, so the first of each key is best.
    best: dict[tuple, tuple] = {}
    for row in turns:
        best.setdefault((row[3], row[2], row[5]), row)
    turns = list(best.values())
    if min_score > 0:
        # The floors are per class for the same reason as the budget: one turn
        # that quotes the query verbatim scores ~0.68, and judging docs against
        # that best hit deleted the doc at ~0.60 that was the actual answer.
        # `--min-score 0` means "keep everything", which is what to reach for
        # when a near-exact top match pulls the relative floor up past the rest.
        # A bare term is the exception: one word has no direction to give, and
        # its best hit on this index scores 0.42-0.48 — under the 0.55 absolute
        # floor, so `recall flock --mode semantic` answered "nothing" while the
        # lexical index had the doc at rank 1. For one word the relative floor
        # is the whole floor; an explicit --min-score is still obeyed.
        one_word = min_score == SEMANTIC_MIN_SCORE and len(_words(query)) == 1
        absolute = 0.0 if one_word else min_score

        def keep(rows: list) -> list:
            if not rows:
                return rows
            floor = max(absolute, min(rows[0][0] - SEMANTIC_MARGIN, SEMANTIC_FLOOR_CAP))
            return [row for row in rows if row[0] >= floor]

        docs = keep(docs)
        # Every remaining turn is a session's best hit. The margin exists to
        # stop one verbatim-quoting turn from hiding the rest of the class, but
        # a session's own best passage is that session's evidence: a strong
        # neighbour two sessions away must not delete it, or the answer is
        # missing while the index holds it. Reserved hits get the absolute
        # floor alone — and `--min-score 0` still means "keep everything".
        turns = keep(turns) if one_word else [row for row in turns if row[0] >= absolute]
    docs = docs[:limit]
    turns = turns[: max(limit * 4, 12)]
    hits = []
    for score, kind, ref, harness, when, role, text, key in docs + turns:
        if not text:
            continue
        if kind == "doc":
            source = f"docs/{harness}"
            session = ref
            anchor = ""
        else:
            source = f"archive/{harness}"
            session = ref
            # The vector key is `turn:<harness>/<session>/<i>`, so the anchor
            # costs no extra column and every hit is one hop from its verbatim
            # turn instead of a session id the reader has to search again.
            turn = key.rsplit("/", 1)[-1] if key.startswith("turn:") else ""
            anchor = f"session://{harness}/{ref}" + (f"#turn-{turn}" if turn else "")
        hits.append(
            {
                "when": when or "",
                "source": source,
                "session": session,
                "role": role or "",
                "text": " ".join(text.split())[:snippet],
                "score": round(score, 4),
                "anchor": anchor,
            }
        )
    return hits


def merge_ranked(keyword_hits: list[dict], semantic: list[dict]) -> list[dict]:
    """Reciprocal rank fusion: a hit both searches like outranks either alone."""
    fused: dict[tuple, dict] = {}
    for rank, hit in enumerate(keyword_hits):
        entry = fused.setdefault(_hit_identity(hit), {**hit, "score": 0.0})
        entry["score"] += 1.0 / (60 + rank)
    for rank, hit in enumerate(semantic):
        entry = fused.setdefault(_hit_identity(hit), {**hit, "score": 0.0})
        entry["score"] += 1.0 / (60 + rank)
    return sorted(fused.values(), key=lambda hit: hit["score"], reverse=True)


def _hit_identity(hit: dict) -> tuple:
    """What makes two hits "the same" across the two searches.

    Not the text: the keyword path renders a snippet centred on the query and
    the semantic path renders the head of the passage, so comparing text would
    list one message twice. Session + minute + role is as fine-grained as the
    per-session cap (two hits) allows.
    """
    return (hit["source"], str(hit["session"]), hit.get("when", "")[:16], hit.get("role", ""))
