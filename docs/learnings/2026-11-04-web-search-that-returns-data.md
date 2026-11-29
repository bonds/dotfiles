# Web search and status pages: which endpoints actually return data

**Date:** 2026-11-04

## Symptom

Research from a shell kept returning "successful" responses with no data in them:

- **Reddit** — every HTML and JSON fetch returned `403`, including `old.reddit.com`,
  the `jina.ai` reader, and public `redlib` instances.
- **DuckDuckGo** — `html.duckduckgo.com/html/` returned a `202` challenge page;
  the `lite` variant the same.
- **Brave** — HTML search worked for about ten queries, then served a CAPTCHA.
- **Bing** — `200` for everything, including `&format=rss`, but the same cached
  ten results for every query, and quoted phrases ignored.
- **Mojeek** `403`, **Downdetector** `403`, **Yahoo** `500`.
- **Microsoft 365 status** — `status.cloud.microsoft` is a JS SPA and the
  marketing page answers `Your request has been blocked`.

The trap is the `200`: a status code says the request was served, not that the
query ran. Two of these (Bing RSS, the M365 SPA) return plausible-looking bodies
that contain no answer at all.

## Cause

Search engines and status pages now assume a browser: they gate on a JS
challenge, a cookie, or a user agent, and the gate is often served with `200`.
Reddit blocks datacenter IPs outright. A SPA fetches its data from an
undocumented JSON endpoint that only exists inside the bundle.

## Fix

- **Reddit comments:** `https://www.reddit.com/comments/<id>.rss?limit=200` —
  works unauthenticated, returns comments as RSS entries. Space calls **≥15 s**
  or it answers `429`.
- **Brave, from a shell:** plain `curl` with a desktop user agent, then split on
  `<div class="snippet svelte-` and strip tags (the first `href` is the URL):

  ```bash
  curl -sSL -G https://search.brave.com/search \
    --data-urlencode 'q=<query>' -A '<desktop UA>'
  ```

- **DuckDuckGo HTML:** still works as a `POST` to
  `https://html.duckduckgo.com/html/` **with a `Referer` header** — the `202` is
  the missing-referer branch, not a block.
- **A SPA's JSON endpoint:** find it in the bundle rather than guessing:

  ```bash
  rg -o '"/?api/[a-zA-Z0-9/_-]*"' /dist/app.<hash>.js
  ```

  For Microsoft 365 consumer service health that yields
  `https://status.cloud.microsoft/api/posts/m365Consumer` (also `/azure`, `/mac`,
  `/ppac`) — undocumented, but stable enough to script.
- **Skip search engines entirely — enumerate the site's own docs.** When the
  question is about one product, `curl https://<site>/sitemap.xml` gives every
  docs/blog URL, and each page strips to text in one pass:

  ```bash
  # strip a fetched page to readable lines
  python3 -c 'import re,html,sys; s=open(sys.argv[1],errors="replace").read(); \
  s=re.sub(r"<(script|style|svg)[^>]*>.*?</\1>"," ",s,flags=re.S|re.I); \
  print("\n".join(html.unescape(re.sub(r"<[^>]+>","\n",s)).split()))' page.html
  ```

  A docs site's own pages are the authority anyway; the search engine only ever
  ranked them. Useful detail: `sitemap-index.xml` → per-section sitemaps.
- **Community reaction: Hacker News' Algolia API.** JSON, no key, no challenge,
  and it is the one social index that never returned a decoy here:

  ```bash
  # biggest threads on a topic (also: search_by_date for recency)
  curl -s 'https://hn.algolia.com/api/v1/search?query=<q>&tags=story&numericFilters=points%3E20'
  # a thread's comments
  curl -s 'https://hn.algolia.com/api/v1/items/<objectID>'
  ```

  Sort by `points` for the thread that settled the question, `search_by_date`
  for what people are saying this week — the two disagree, and both matter.
- **When a fetch looks empty, check for the tell:** a challenge or welcome shell
  contains the word "enable JavaScript", a CAPTCHA, or a `<noscript>` block.
  Treat those as failures even at `200` — and assert the parsed-result count is
  above zero before concluding "nothing found".

## Evidence

Sessions 2026-11-04 (Reddit/Brave/DDG/Bing), 2026-11-13 (Microsoft 365 status
API, found by the `rg -o '"/?api/…"'` technique on the SPA bundle) and
2026-11-28 (Antigravity research: sitemap enumeration plus HN's Algolia API,
where DDG answered `202` and Bing answered `200` with decoy results for a
spoofed desktop UA).
