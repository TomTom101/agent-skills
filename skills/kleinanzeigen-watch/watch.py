#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Generic kleinanzeigen.de watcher driven by a YAML file of searches.

Subcommands (scraping is done by the agent, markdown is piped via stdin):
  list                       -> JSON list of searches with their result-page URL
  filter --search ID         -> filter a result page; prints matches / pending detail checks
  detail --search ID --url U -> check one ad detail page against description rules
State (seen ad IDs per search) lives next to the YAML file.
"""

import argparse
import json
import re
import sys
from pathlib import Path

import yaml

import extractors

BASE = "https://www.kleinanzeigen.de"
LISTING_RE = re.compile(
    r"^\s*#{2,3} \[(?P<title>[^\]]+)\]\((?P<url>/s-anzeige/[^)]+)\)", re.MULTILINE
)
AD_ID_RE = re.compile(r"/(\d+)-\d+-\d+")
PRICE_RE = re.compile(r"(\d[\d\.]*)\s*€")


# ---------- config / state ----------


def load_config(path: Path) -> dict:
    cfg = yaml.safe_load(path.read_text())
    ids = [s["id"] for s in cfg["searches"]]
    if len(ids) != len(set(ids)):
        sys.exit("duplicate search ids in config")
    return cfg


def get_search(cfg: dict, sid: str) -> dict:
    for s in cfg["searches"]:
        if s["id"] == sid:
            return s
    sys.exit(f"unknown search id: {sid}")


def state_path(cfg_path: Path) -> Path:
    return cfg_path.with_name(cfg_path.stem + ".state.json")


def load_state(cfg_path: Path) -> dict[str, list[str]]:
    p = state_path(cfg_path)
    return json.loads(p.read_text()) if p.exists() else {}


def mark_seen(cfg_path: Path, sid: str, ad_ids: list[str]) -> None:
    state = load_state(cfg_path)
    state[sid] = sorted(set(state.get(sid, [])) | set(ad_ids))
    state_path(cfg_path).write_text(json.dumps(state, indent=2))


# ---------- url ----------


def search_url(s: dict) -> str:
    if "url" in s:
        return s["url"]
    price = s.get("price", {})
    pmin, pmax = price.get("min", ""), price.get("max", "")
    price_seg = f"preis:{pmin}:{pmax}/" if (pmin != "" or pmax != "") else ""
    q = re.sub(r"\s+", "-", s["query"].strip().lower())
    cat = s.get("category")
    if cat:
        return f"{BASE}/s-{cat['slug']}/{price_seg}{q}/k0c{cat['id']}"
    return f"{BASE}/s-{price_seg}{q}/k0"


# ---------- matching ----------


def rules_ok(text: str, rules: dict | None) -> bool:
    """All `include` regexes must match, no `exclude` regex may match."""
    if not rules:
        return True
    inc = rules.get("include", [])
    exc = rules.get("exclude", [])
    return all(re.search(r, text, re.I) for r in inc) and not any(
        re.search(r, text, re.I) for r in exc
    )


def parse_price(block: str) -> int | None:
    for line in block.splitlines():
        line = line.strip()
        m = PRICE_RE.search(line)
        if m and len(line) < 40:
            try:
                return int(m.group(1).replace(".", ""))
            except ValueError:
                continue
    return None


def quantity(title: str, metric: dict) -> tuple[float, float] | None:
    """Return (total_qty, unit_qty) via named extractor or regex patterns."""
    if "extractor" in metric:
        return getattr(extractors, metric["extractor"])(title)
    for pat in metric.get("patterns", []):
        m = re.search(pat, title, re.I)
        if m:
            g = m.groupdict()
            size = float(g["size"].replace(",", "."))
            count = float(g.get("count") or 1)
            return count * size, size
    return None


def split_blocks(md: str):
    start = md.find("## Ergebnisse")
    end = md.find("Ähnliche Suchanfragen")
    if start != -1:
        md = md[start:end] if end != -1 else md[start:]
    matches = list(LISTING_RE.finditer(md))
    for i, m in enumerate(matches):
        stop = matches[i + 1].start() if i + 1 < len(matches) else len(md)
        yield m.group("title").replace("\\", ""), m.group("url"), md[m.end() : stop]


def extract_description(md: str) -> str:
    m = re.search(r"^##\s+Beschreibung\s*$(.*?)^##\s", md, re.M | re.S)
    return m.group(1).strip() if m else ""


# ---------- commands ----------


def page_url(url: str, page: int) -> str:
    """Kleinanzeigen stellt /seite:N/ direkt vor das Suchwort."""
    if page <= 1:
        return url
    try:
        prefix, query, tail = url.rsplit("/", 2)
    except ValueError:
        return url
    return f"{prefix}/seite:{page}/{query}/{tail}"


def cmd_list(cfg, _cfg_path, _args):
    out = []
    for s in cfg["searches"]:
        url = search_url(s)
        pages = max(1, int(s.get("pages", 1)))
        out.append(
            {
                "id": s["id"],
                "url": url,
                "urls": [url if p == 1 else page_url(url, p) for p in range(1, pages + 1)],
                "pages": pages,
                "needs_detail": bool(s.get("description")),
            }
        )
    return out


def cmd_filter(cfg, cfg_path, args):
    s = get_search(cfg, args.search)
    seen = set(load_state(cfg_path).get(s["id"], []))
    price_rule = s.get("price", {})
    metric = s.get("metric")
    needs_detail = bool(s.get("description"))
    hits, scanned = [], 0

    for title, url, block in split_blocks(sys.stdin.read()):
        scanned += 1
        if re.search(r"^\s*Gesuch", block, re.M):  # skip "wanted" ads
            continue
        if not rules_ok(title, s.get("title")):
            continue
        price = parse_price(block)
        if price is None:
            continue
        if price < price_rule.get("min", 0) or price > price_rule.get(
            "max", float("inf")
        ):
            continue
        item = {"title": title.strip(), "price_eur": price, "url": BASE + url}
        if metric:
            q = quantity(title, metric)
            if q is None:
                continue
            total, unit = q
            if unit < metric.get("min_unit", 0) or total <= 0:
                continue
            value = price / total
            if value > metric["max"]:
                continue
            item.update(
                {"qty_total": total, "qty_unit": unit, metric["name"]: round(value, 3)}
            )
        m = AD_ID_RE.search(url)
        item["ad_id"] = m.group(1) if m else url
        if item["ad_id"] in seen:
            continue
        hits.append(item)

    if needs_detail:
        # seen is marked in `detail`, once the description was checked
        return {
            "search": s["id"],
            "scanned": scanned,
            "matches": [],
            "pending_detail": hits,
        }
    mark_seen(cfg_path, s["id"], [h["ad_id"] for h in hits])
    return {
        "search": s["id"],
        "scanned": scanned,
        "matches": hits,
        "pending_detail": [],
    }


def cmd_detail(cfg, cfg_path, args):
    s = get_search(cfg, args.search)
    desc = extract_description(sys.stdin.read())
    m = AD_ID_RE.search(args.url)
    ad_id = m.group(1) if m else args.url
    mark_seen(cfg_path, s["id"], [ad_id])
    return {
        "ad_id": ad_id,
        "match": bool(desc) and rules_ok(desc, s["description"]),
        "description_found": bool(desc),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--config",
        default="kleinanzeigen.yaml",
        help="YAML file with searches (default: ./kleinanzeigen.yaml)",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    f = sub.add_parser("filter")
    f.add_argument("--search", required=True)
    d = sub.add_parser("detail")
    d.add_argument("--search", required=True)
    d.add_argument("--url", required=True)
    args = ap.parse_args()

    cfg_path = Path(args.config).resolve()
    cfg = load_config(cfg_path)
    out = {"list": cmd_list, "filter": cmd_filter, "detail": cmd_detail}[args.cmd](
        cfg, cfg_path, args
    )
    json.dump(out, sys.stdout, ensure_ascii=False, indent=2)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
