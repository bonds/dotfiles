# DDG and Bing serve curl a 202 challenge page, so research from an agent goes through sitemaps and HN's Algolia API

**Date:** 2026-11-28

## Symptom

Asked to "search the web", `curl 'https://html.duckduckgo.com/html/?q=…'` returns HTTP 202 with an anti-bot stub (0 parsed results), and `bing.com/search` returns 200 but ignores the query — the b_algo items are generic "Google" results, not the search terms. Neither failure looks like an error: both are 2xx with plausible HTML.

## Cause

Both endpoints bot-detect a bare curl User-Agent (and even a spoofed Chrome UA) and serve a challenge/decoy page instead of results. The sandbox has outbound network but no web-search tool, so there is no API-keyed path either.

## Fix / takeaway

Go direct instead of through a search engine: (1) `curl https://<site>/sitemap.xml` to enumerate docs URLs, then fetch and strip each page (`re.sub(r'<(script|style|svg)[^>]*>.*?</\1>',' ',html)` then tags→newlines); (2) for community reaction use HN's API — `https://hn.algolia.com/api/v1/search?query=X&tags=story&numericFilters=points>20` for the big threads and `search_by_date` for recency, `https://hn.algolia.com/api/v1/items/<id>` for the comments as JSON. Reddit's `.json` endpoints and Mojeek were also unusable. Always check that parsed-result count > 0 before concluding "nothing found".
