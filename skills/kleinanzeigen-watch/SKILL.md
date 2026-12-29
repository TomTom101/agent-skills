---
name: kleinanzeigen-watch
description: Runs the kleinanzeigen.de search jobs defined in a YAML file (default ./kleinanzeigen.yaml, e.g. DDR4 RAM by €/GB, Echo Show 5 Gen 1/2), filters offers by title/description regex, price range and optional price-per-quantity metric, decides whole-text criteria (generation, kids/defect/accessory, pickup-only location, domestic shipping) with a cheap subagent on the detail page, deduplicates against prior runs and reports the new matches as a result table. Use when the user asks to run the kleinanzeigen watch, check deals for a configured search, add/change a search job, or when the periodic cron fires.
---

# kleinanzeigen-watch

All search jobs live in a YAML file, format documented in its header comment.
Default: `./kleinanzeigen.yaml`; the live one sits at the project root.
Seen ad IDs are stored per search in `<yaml-stem>.state.json` next to it.

`W="<SKILL_DIR>/watch.py --config <yaml>"` (`<SKILL_DIR>` = Verzeichnis dieser SKILL.md) (uv script, needs `uv`).

## Workflow

1. `$W list` → searches with `id`, `url`, `needs_detail`.
2. Per search, scrape **every** URL in `urls` with the ScraperAPI MCP server's `scrape` tool (`output_format: markdown`, `render: true`) — page 1, then `seite:2` up to `pages` — and pipe all pages concatenated into one `$W filter --search <id>` call. Overlap between pages is harmless: the seen-state deduplicates by ad id.
   Output: `matches` (done, already marked seen) and `pending_detail` (candidates needing a description check).
3. Per `pending_detail` item: scrape its `url` the same way.
   - Feed the markdown to `$W detail --search <id> --url <url>` in every case — that marks the ad seen, so each detail page is scraped exactly once.
   - The **match decision** has two paths:
     - search **without** `criteria`: the `match` field of `$W detail` decides (regex only).
     - search **with** `criteria`: give the detail page to a **cheap subagent** and let its verdict decide. One detail page per subagent (`agent: general`, `model: melious/glm-5.3-flash#low`): pass the detail-page markdown and the search's `criteria` block, nothing else, and ask for strict JSON only:

       ```json
       {"match": true, "generation": "1|2|3|unknown", "reject": ["kids|defekt|zubehoer|gen3"],
        "pickup_only": false, "location_ok": true, "origin_ok": true, "notes": ["one short hint"]}
       ```

       - `match: false` as soon as one `criteria.reject` point applies, an explicit other model is named (H97N6S, "3. Generation", 2023), the item does not ship to/from Germany (`shipping_only_domestic_de`), or the ad is pickup-only outside `criteria.pickup_only_ok`.
       - **Guard:** `match` is also false when `reject` is non-empty or `pickup_only` is true while `location_ok` is false — the model's own `match` field never overrides that (seen in practice: `match: true` next to `pickup_only: true, location_ok: false`).
       - `generation: "unknown"` is a match (`generation_unknown: show`) but must be called out in the report.
       - A UK/foreign power plug is a note, not a rejection, as long as the ad ships from Germany.
   - `match: true` → add the item to the matches.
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

## Wenn ScraperAPI ausfällt (Notfall)

Antwortet `scrape` auf **jede** URL mit 403 — auch auf `https://example.com/` —, liegt es nicht an der Suche, sondern am Dienst (ScraperAPI-Statusseite prüfen; `ai_parser_list` antwortet in dem Fall trotzdem, Key und Account sind also in Ordnung). Dann die Trefferliste host-seitig holen: die serverseitig gerenderte Seite enthält pro Inserat einen `ld+json`-Block mit **Titel und vollständiger Beschreibung**, ein Abruf pro Seite genügt also — auch ohne Detail-Scrapes:

```bash
python3 <SKILL_DIR>/ka_fetch.py "<url aus $W list>" --pages 3 \
  --markdown /tmp/ka-list.md --json /tmp/ka-ads.json
$W filter --search <id> < /tmp/ka-list.md
```

- `<SKILL_DIR>/ka_fetch.py` (stdlib, kein uv nötig) erzeugt genau das Markdown, das `$W filter` erwartet.
- Die JSON-Sidecar (`--json`) liefert je Kandidat `description`, `city` und `shipping` — damit lässt sich Schritt 3 vollständig bedienen: `$W detail` mit der Beschreibung füttern (Seen-Markierung) und dieselbe Beschreibung dem Subagenten geben, ohne die Detailseite separat zu scrapen.
- **Achtung, 250-Zeichen-Grenze:** die Trefferliste kappt längere Beschreibungen (endet auf `...`). Genau dort stehen oft die Ausschlussgründe („nur Abholung in …"). Für Kandidaten mit gekappter Beschreibung den vollen Text nachladen — **nur für Kandidaten**, nicht für alle Treffer:

  ```bash
  python3 <SKILL_DIR>/ka_fetch.py --detail "<url>"   # -> {"url":…,"description":…}
  ```
- Bewusst nur Notfallweg: ScraperAPI bleibt der Hauptweg. Der Direktabruf hängt am Bot-Schutz von Kleinanzeigen (eine Anfrage pro Seite und Lauf; Detailseiten nur für gekappte Kandidaten; bei 403/429 abbrechen und den Ausfall melden).

## Filter semantics

- Ads marked `Gesuch` are skipped.
- `title` / `description`: every `include` regex must match, no `exclude` regex may match (case-insensitive).
- `criteria` (optional, per search): semantic rules the detail page is judged against by the cheap subagent — generation/models, `reject` reasons (Kids, defekt, Zubehör, Gen 3), `shipping_only_domestic_de`, `pickup_only_ok`. Only things a regex can decide belong in `title`/`description`; anything that needs reading the ad goes here.
- `price.min/max` goes into the search URL and is enforced on the parsed price (`VB` counts as the nominal price).
- `pages` (optional, default 1): how many result pages `list` builds URLs for (`/seite:N/`). Page 1 alone is only the newest ~25 ads of a search; deeper pages cost one extra scrape each and only add older ads.
- `metric`: quantity from `extractor` (Python function in `extractors.py`) or `patterns` (regex with `(?P<size>)`, optional `(?P<count>)`; total = count × size). Requires unit ≥ `min_unit` and price / total ≤ `max`.
