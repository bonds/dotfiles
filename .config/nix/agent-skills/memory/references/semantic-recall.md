# Semantic recall

`--mode keyword|semantic|hybrid` (default keyword). `semantic` embeds the query
and scans vectors; `hybrid` fuses both rankings (reciprocal rank fusion), which
is what to use when you have the vocabulary wrong — "the thing that holds a file
across processes" finds the `flock` session that never says "lock". Keyword
search over the **stores** (a harness's live session files) still requires every
word; over the **archive** it is FTS5 and a partial match ranks.

`--min-score` (default 0.55) is the cosine floor, and nothing more than 0.06
below the best hit of its class survives it either, capped at 0.64 — bge-m3
compresses similarity into 0.5-0.7, so a good query tops out near 0.65 and its
junk tail sits at 0.55-0.58, while a near-verbatim match can score 0.8 and must
not drag the floor past the 0.65 band. `--min-score 0` keeps everything.

**Per class, not globally.** A transcript turn that quotes the query verbatim
scores ~0.68; judging docs against that best hit deleted the 0.60 doc that was
the actual answer, which is how one of the eval cases went from rank 1 to a miss
with no code change. Docs and turns are floored, then budgeted, separately.

**Docs and transcripts are budgeted separately.** They share a score scale but
not a distribution: a 3 KB learnings entry is a long, diffuse vector, so its best
match sits several points below a short turn's. Taking one global top-N meant
zero curated documents came back for 22 of 22 realistic questions — the
distilled answer was in the index and never in the result — so `semantic_hits`
now keeps `docs[:limit]` and `turns[:limit*4]` apart and emits docs first.

That number exists now: `bin/tests/recall-test.sh` asks 8 known-item questions
the way a person would (not the way the title reads) and grades each one at
rank 1–3 over the real corpus. Measured after the docs FTS: **8/8 at rank 1**
(the keyword path before it: 6/8 — `pipe masks exit code` at rank 5,
`showuntrackedfiles hides untracked` at rank 3). It runs unscoped
(`--source all`), so it also proves the curated answer still outranks the
transcript that produced it. Run `mem index` first: an unindexed doc is
indistinguishable from a retrieval bug, and that is how a previous run of the
same kind of suite read 13/22 when 11 documents were on disk and not in the
index. Then run it after touching the splitter, the ranker or `mem index` — and
add a case whenever a lesson turns out to be one a future session will ask
about. A failing case is the measurement, not a prompt to reword the question.

`mem index` builds both views: `archive.db` (see [The archive index](archive-index.md); local, no key needed) and the
vector index — one row per archived turn plus one per curated doc, in
`~/.local/share/agents/index/semantic.db` — outside the archive's git repo,
because it is derived data and can always be rebuilt. Incremental (unchanged
text is skipped) and run by `mem nightly` after ingest (`--no-index` opts out).
It covers `--days` 90 by default (recall's own default is 30), skips messages
shorter than 60 characters because they embed close to every query, and keeps
vectors as int8: 22k units is 44 MB, a cold build is ~3 minutes at 4 jobs.
`mem doctor` warns when `archive.db` is missing, behind the archive, or behind
the docs on disk, because a recall that ranks from a stale index answers
yesterday's question today — and an unindexed lesson simply does not appear.

Embeddings: Deep Infra `BAAI/bge-m3` at $0.01/M tokens with the key pi already
uses, ~$0.07 for a cold build. Overrides —
`MEM_EMBED_CMD` (a command taking a JSON array of texts on stdin, for a local
model or the tests), `MEM_EMBED_MODEL`, `MEM_EMBED_URL`, `MEM_EMBED_KEY`,
`MEM_EMBED_KEY_FILE`, `MEM_INDEX_DIR`. With no embedder at all, `recall` falls
back to keyword and says so; the index is never required.
