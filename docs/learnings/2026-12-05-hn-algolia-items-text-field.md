# HN's Algolia items API puts comment bodies in `text`, and a null `gsub` kills the whole jq pipeline

**Date:** 2026-12-05

## Symptom

Extracting comments from `https://hn.algolia.com/api/v1/items/<id>` with `..|objects|select(has("comment_text"))` returned zero rows, even though the JSON downloaded fine (40 KB). Same query via the search endpoint (`/api/v1/search?tags=comment`) *does* use `comment_text`, so the field name looked right.

## Cause

Two separate traps. (1) The items (tree) endpoint uses `text` for comment bodies; only the flat search endpoint uses `comment_text`. (2) `select(has("text"))` still lets through objects whose `text` is `null` (stories, deleted comments), and `gsub()` on `null` is a hard jq error — jq exits non-zero and prints nothing, so the pipeline looks like "no matches" rather than "crashed".

## Fix / takeaway

Guard for non-empty text and stringify before any `gsub`:

`jq -r '..|objects|select(.text? and .text != "")|{a:.author,t:(.text|tostring)}|.a+"| "+.t' item.json`

then strip HTML with `sed`. Whenever a jq filter returns empty output, check `$?` before concluding the data is absent — an empty result and a failed filter look identical through a pipe.
