#!/usr/bin/env python3
"""Host-seitiger Fallback fuer kleinanzeigen-Suchseiten (ScraperAPI faellt aus).

Liest die serverseitig gerenderte Trefferliste direkt und erzeugt:
  - auf stdout das Markdown, das `watch.py filter` erwartet
  - mit --json <pfad> eine JSON-Sidecar mit Titel/Beschreibung/Preis/Ort/Versand
    pro Inserat (Beschreibung kommt aus dem ld+json-Block -> kein Detail-Scrape).

Aufruf: ka_fetch.py <such-url> [--pages N] [--json out.json] [--markdown out.md]
"""
from __future__ import annotations

import json
import re
import sys
import urllib.request
from html import unescape

UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) "
      "Chrome/131.0 Safari/537.36")
HEADERS = {"User-Agent": UA, "Accept-Language": "de-DE,de;q=0.9"}

ARTICLE_RE = re.compile(r'<article[^>]*data-adid="(?P<id>\d+)"[^>]*data-href="(?P<href>[^"]+)"')
LDJSON_RE = re.compile(r'<script type="application/ld\+json">(\{.*?\})</script>', re.S)
# Kleinanzeigen kappt die Beschreibung in der Trefferliste bei 250 Zeichen ("...").
# Die Detailseite hat den vollen Text (ld+json bzw. #viewad-description-text).
VIEWAD_RE = re.compile(r'id="viewad-description-text"[^>]*>(.*?)</p>', re.S)
TRUNCATED = re.compile(r"(\.\.\.|\u2026)\s*$")
PRICE_RE = re.compile(r"(?<![\d.])(\d[\d\.]*)\s*€(?:\s*VB)?")
CITY_RE = re.compile(r"\b\d{5}\s+[A-ZÄÖÜ][A-Za-zÄÖÜäöüß\.\- ]{2,40}")


def fetch(url: str) -> str:
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read().decode("utf-8", "replace")


def page_url(url: str, page: int) -> str:
    if page <= 1:
        return url
    prefix, query, tail = url.rsplit("/", 2)
    return f"{prefix}/seite:{page}/{query}/{tail}"


def ads_from(html: str) -> list[dict]:
    out: list[dict] = []
    for m in ARTICLE_RE.finditer(html):
        nxt = html.find("<article", m.end())
        block = html[m.start(): nxt if nxt > 0 else len(html)]
        title = desc = None
        for lm in LDJSON_RE.finditer(block):
            try:
                obj = json.loads(lm.group(1))
            except ValueError:
                continue
            title = title or obj.get("title")
            desc = desc or obj.get("description")
        text = re.sub(r"<[^>]+>", " | ", block)
        text = re.sub(r"\s+", " ", text)
        if not title:  # Gesuch-Inserate haben kein ld+json: Zeile nach dem Datum ist der Titel
            plain = [re.sub(r"\s+", " ", x).strip() for x in
                     re.sub(r"<[^>]+>", "\n", re.sub(r"<(script|style)[^>]*>.*?</\1>", "", block, flags=re.S)).split("\n")]
            plain = [x for x in plain if x]
            for i, line in enumerate(plain):
                if re.match(r"^(Heute|Gestern), \d|^\d{2}\.\d{2}\.\d{4}$", line) and i + 1 < len(plain):
                    title = plain[i + 1]
                    break
        price = PRICE_RE.search(text)
        city = CITY_RE.search(text)
        out.append({
            "id": m.group("id"),
            "url": "https://www.kleinanzeigen.de" + m.group("href"),
            "href": m.group("href"),
            "title": (title or "").strip(),
            "price": f"{price.group(1)} €" if price else "",
            "city": city.group(0).strip() if city else "",
            "shipping": "Versand möglich" if "Versand möglich" in text else "",
            "gesuch": "Gesuch" in text,
            "description": (desc or "").strip(),
        })
    return out


def full_description(url: str) -> dict:
    """Volle Beschreibung eines Inserats von der Detailseite."""
    html = fetch(url)
    desc = None
    for m in LDJSON_RE.finditer(html):
        try:
            obj = json.loads(m.group(1))
        except ValueError:
            continue
        if obj.get("description") and len(obj["description"]) > len(desc or ""):
            desc = obj["description"]
    if not desc:
        vm = VIEWAD_RE.search(html)
        if vm:
            text = re.sub(r"<br\s*/?>", "\n", vm.group(1))
            desc = unescape(re.sub(r"<[^>]+>", "", text))
    return {"url": url, "description": (desc or "").strip()}


def main() -> int:
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    if args[0] == "--detail":
        print(json.dumps(full_description(args[1]), ensure_ascii=False, indent=1))
        return 0
    url = args[0]
    pages = 1
    json_out = md_out = None
    if "--pages" in args:
        pages = int(args[args.index("--pages") + 1])
    if "--json" in args:
        json_out = args[args.index("--json") + 1]
    if "--markdown" in args:
        md_out = args[args.index("--markdown") + 1]

    ads: list[dict] = []
    for page in range(1, pages + 1):
        html = fetch(page_url(url, page))
        found = ads_from(html)
        print(f"# Seite {page}: {len(found)} Inserate", file=sys.stderr)
        ads.extend(found)

    lines = ["## Ergebnisse", ""]
    for a in ads:
        lines.append(f"### [{a['title']}]({a['href']})  ")
        lines.append(a["price"] + ("  " if a["gesuch"] else ""))
        if a["gesuch"]:
            lines.append("GesuchVersand möglich")
    markdown = "\n".join(lines) + "\n"

    if json_out:
        with open(json_out, "w", encoding="utf-8") as fh:
            json.dump(ads, fh, ensure_ascii=False, indent=1)
    if md_out:
        with open(md_out, "w", encoding="utf-8") as fh:
            fh.write(markdown)
    sys.stdout.write(markdown)
    return 0


if __name__ == "__main__":
    sys.exit(main())
