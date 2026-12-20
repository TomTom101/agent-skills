---
name: kleinanzeigen-watch
description: Runs the kleinanzeigen.de search jobs defined in a YAML file (default ./kleinanzeigen.yaml, e.g. DDR4 RAM by €/GB, Echo Show 5 Gen 1/2), filters offers by title/description regex, price range and optional price-per-quantity metric, deduplicates against prior runs and reports the new matches as a result table. Use when the user asks to run the kleinanzeigen watch, check deals for a configured search, add/change a search job, or when the periodic cron fires.
---

# kleinanzeigen-watch

All search jobs live in a YAML file, format documented in its header comment.
Default: `./kleinanzeigen.yaml`; the live one sits at the repository root
(`/home/opencode/agent/kleinanzeigen.yaml`).
Seen ad IDs are stored per search in `<yaml-stem>.state.json` next to it.

`W="/home/opencode/agent/.agents/skills/kleinanzeigen-watch/watch.py --config <yaml>"` (uv script, needs `uv`).

## Workflow

1. `$W list` → searches with `id`, `url`, `needs_detail`.
2. Per search, scrape `url` with the ScraperAPI MCP server's `scrape` tool (`output_format: markdown`, `render: true`), pipe the markdown to `$W filter --search <id>`.
   Output: `matches` (done, already marked seen) and `pending_detail` (candidates needing a description check).
3. Per `pending_detail` item: scrape its `url` the same way, pipe to `$W detail --search <id> --url <url>`.
   `match: true` → add the item to the matches. Every checked ad is marked seen, so each detail page is scraped once.
4. Display the result table in the reply — no mail, no external notification.
   One section per search with matches, one row per new match:

   ```markdown
   ### <search id> — <n> neue Treffer

   | Titel | € | metric | Kommentare |
   | --- | --- | --- | --- |
   | [<Titel>](<url>) | <price> | <value> <unit> | <what to check, why sure/unsure> |
   ```

   - Titel: markdown anchor, i.e. `[Titel](url)` — never print the bare URL.
   - metric column: only for searches with a `metric` (e.g. €/GB); omit the column otherwise.
   - Kommentare: short, substantive note per row — what to verify before buying, and how solid the match is. Examples: `Gen 1 confirmed (2019/H23K37)` / `Gen 2 by title only, description silent — ask seller for C76N8S` / `price at max boundary` / `no PSU included` / `€/GB computed from 2×16 GB, second stick unverified`. Keep it to one line.
   - Searches without matches: report the count only, no empty table.

5. No matches anywhere: report briefly, no table.

## Filter semantics

- Ads marked `Gesuch` are skipped.
- `title` / `description`: every `include` regex must match, no `exclude` regex may match (case-insensitive).
- `price.min/max` goes into the search URL and is enforced on the parsed price (`VB` counts as the nominal price).
- `metric`: quantity from `extractor` (Python function in `extractors.py`) or `patterns` (regex with `(?P<size>)`, optional `(?P<count>)`; total = count × size). Requires unit ≥ `min_unit` and price / total ≤ `max`.
