#!/usr/bin/env bash
# Recall evals for the shared memory store.
#
# Every other eval here grades *routing*: does the context send the model to the
# right skill. This one grades *retrieval*: does `mem recall` find the entry a
# session already wrote, when the question is phrased the way a person would ask
# it rather than the way the title reads.
#
# That number did not exist. The semantic floor (`--min-score 0.55`), the
# "nothing more than 0.06 below the best hit" rule and the 0.64 cap were all
# hand-calibrated from observed bge-m3 behaviour, and the only detector for a
# regression was a human noticing that recall "felt worse".
#
# Usage:
#   recall.sh [cases.tsv]
#   MEM_RECALL_EVAL_MIN=0.5 recall.sh          # lower the top-3 bar
#
# Cost: one embedding request per case (~$0.000002 each). No model calls, so
# this is cheap enough to run whenever the index, the embedder or the thresholds
# change.
#
# Run `mem index --docs-only` first. A doc that is on disk but not in the index
# cannot be retrieved, and the first baseline here read 13/22 against a set with
# 11 unembedded docs; after indexing it was 18/22 top-1 and 22/22 top-3. An
# unindexed entry looks exactly like a ranking bug.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cases="${1:-$here/recall-cases.tsv}"
mem="${MEM:-$HOME/bin/mem}"
days="${MEM_RECALL_EVAL_DAYS:-365}"
limit="${MEM_RECALL_EVAL_LIMIT:-6}"
min_top1="${MEM_RECALL_EVAL_MIN_TOP1:-0.6}"
min_top3="${MEM_RECALL_EVAL_MIN:-0.9}"

if ! command -v "$mem" > /dev/null; then
    printf 'recall.sh: no mem at %s\n' "$mem" >&2
    exit 2
fi
if [[ ! -f $cases ]]; then
    printf 'recall.sh: no cases at %s\n' "$cases" >&2
    exit 2
fi

n=0 top1=0 top3=0 any=0
while IFS=$'\t' read -r query want; do
    [[ -z ${query:-} || ${query:0:1} == '#' ]] && continue
    [[ -z ${want:-} ]] && continue
    n=$((n + 1))
    out=$("$mem" recall "$query" --mode semantic --source docs --days "$days" --limit "$limit" --json 2>/dev/null)
    # `--source docs`: the claim under test is "can recall surface the curated
    # entry", and a session that runs this eval gets ingested — its own output
    # quotes every question below, so unscoped queries would be graded against
    # the transcript of the last time they were graded.
    # A miss prints prose ("mem: nothing …"), not JSON: jq fails and the case is
    # a miss, which is the correct reading.
    # Match the whole record, not just `source`: a curated hit carries
    # `source: docs/learnings` and the entry's slug in `session`, so a source-only
    # test scores 0% even when the answer is the first row.
    rank=$(printf '%s' "$out" | jq -r --arg w "$want" \
        '[to_entries[] | select((.value | tostring) | contains($w)) | .key]
         | if length > 0 then .[0] else -1 end' 2>/dev/null)
    best=$(printf '%s' "$out" | jq -r '[.[].score // 0] | max // 0' 2>/dev/null)
    [[ -z $rank ]] && rank=-1
    [[ -z $best ]] && best=0
    if [[ $rank -ge 0 ]]; then
        any=$((any + 1))
        [[ $rank -eq 0 ]] && top1=$((top1 + 1))
        [[ $rank -lt 3 ]] && top3=$((top3 + 1))
        printf '  ok   rank %-2s %5.3f  %s\n' "$((rank + 1))" "$best" "$query"
    else
        printf '  MISS          %5.3f  %s\n' "$best" "$query"
    fi
done < "$cases"

if [[ $n -eq 0 ]]; then
    printf 'recall.sh: no cases ran\n' >&2
    exit 2
fi

pct() { awk -v a="$1" -v b="$n" 'BEGIN { printf "%.0f", (b ? 100 * a / b : 0) }'; }
printf '\nrecall: %d/%d top-1 (%s%%), %d/%d top-3 (%s%%), %d/%d anywhere in the top %d (%s%%)\n' \
    "$top1" "$n" "$(pct "$top1")" "$top3" "$n" "$(pct "$top3")" \
    "$any" "$n" "$limit" "$(pct "$any")"

awk -v a="$top1" -v b="$n" -v m="$min_top1" 'BEGIN { exit !(b && a / b >= m) }' || {
    printf 'recall: below the top-1 bar (%s)\n' "$min_top1"
    exit 1
}
awk -v a="$top3" -v b="$n" -v m="$min_top3" 'BEGIN { exit !(b && a / b >= m) }' || {
    printf 'recall: below the top-3 bar (%s)\n' "$min_top3"
    exit 1
}
