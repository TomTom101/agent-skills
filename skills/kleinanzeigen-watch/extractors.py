"""Named quantity extractors for metrics that regex patterns cannot express.

Each function takes the ad title and returns (total_qty, unit_qty) or None.
Referenced from YAML via `metric.extractor: <function name>`.
"""

import re

KIT_RE = re.compile(r"(\d+)\s*[x×]\s*(\d+)\s*gb", re.IGNORECASE)
KIT_PAREN_RE = re.compile(r"(\d+)\s*gb\s*\(\s*(\d+)\s*[x×]\s*(\d+)\s*\)", re.IGNORECASE)
SINGLE_GB_RE = re.compile(
    r"(?<!\d)(\d+)\s*gb(?!\s*(?:ssd|hdd|nvme|m\.?2|emmc))", re.IGNORECASE
)


def ram_gb(title: str) -> tuple[int, int] | None:
    """RAM kits: '2x16GB', '32GB (2x16)', or single size. Returns (total GB, GB per module)."""
    m = KIT_PAREN_RE.search(title)
    if m:
        count, module = int(m.group(2)), int(m.group(3))
        return count * module, module
    m = KIT_RE.search(title)
    if m:
        count, module = int(m.group(1)), int(m.group(2))
        return count * module, module
    candidates = [int(x) for x in SINGLE_GB_RE.findall(title) if 1 <= int(x) <= 256]
    if not candidates:
        return None
    total = max(candidates)
    return total, total
