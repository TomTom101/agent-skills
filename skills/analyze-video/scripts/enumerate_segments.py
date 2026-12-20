#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#     "httpx>=0.27",
#     "tzdata>=2024.1",
# ]
# ///
"""
Enumerate surveillance-camera recording segments for a time range.

The recorder at http://192.168.178.49 records on MOTION, so clips do not exist
for every minute and their filenames are NOT a fixed pattern — each clip encodes
its real start-second and length:

    http://<host>/record/<YYYY>Y<MM>M<DD>D<HH>H/<MM>M<SS>S<LEN>.mp4
                         ^^^^^^^ hour directory ^^^^^^  ^^^ event file ^^^

    e.g. .../record/2026Y07M13D18H/53M06S54.mp4
         = a clip that started at 18:53:06 and is 54 seconds long.
         .../record/2026Y07M13D18H/43M56S04.mp4  = started 18:43:56, only 4s.

Because filenames are event-specific, you CANNOT guess them. The recorder
exposes two JSON listing endpoints (discovered on the device), which are the
authoritative source of truth:

    /cgi-bin/eventsdir.sh
        -> {"records":[{"datetime":"Date: 2026-07-13 Time: 18:00",
                        "dirname":"2026Y07M13D18H"}, ...]}
        Lists the hour-directories that actually contain recordings
        (newest first). Hours with no motion simply don't appear.

    /cgi-bin/eventsfile.sh?dirname=<hour-dirname>
        -> {"error":"false","date":"2026-07-13",
            "records":[{"time":"Time: 18:53","filename":"53M06S54.mp4"}, ...]}
        Lists the actual clip files in that hour (newest first).

This script queries those endpoints, keeps only clips whose start time falls in
the requested range, and reports them oldest-first together with a motion-gap
analysis. It only DISCOVERS clips; analysis is analyze_camera_video.py's job.

Usage:
    ./enumerate_segments.py --start "2026-07-13 18:00" --end "2026-07-13 19:00"
    ./enumerate_segments.py --start ... --end ... --json
    ./enumerate_segments.py --start ... --end ... --summary-only
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import sys
from zoneinfo import ZoneInfo

import httpx

DEFAULT_HOST = "http://192.168.178.49"
TIMEOUT = httpx.Timeout(15.0)

# The recorder's clock runs on UTC (its directory/file names are UTC), while the
# user thinks in local wall-clock time. We convert at the CLI boundary only and
# keep everything internal in UTC. Using a real IANA zone means DST is handled
# correctly without hard-coding a +2h offset that breaks in winter.
UTC = ZoneInfo("UTC")
LOCAL_TZ = ZoneInfo("Europe/Berlin")

# Hour directory name -> datetime, e.g. "2026Y07M13D18H"
DIR_RE = re.compile(r"^(\d{4})Y(\d{2})M(\d{2})D(\d{2})H$")
# Clip filename -> start minute/second + length, e.g. "53M06S54.mp4"
FILE_RE = re.compile(r"^(\d{2})M(\d{2})S(\d{2,3})\.mp4$")


def parse_dirname(dirname: str) -> dt.datetime | None:
    m = DIR_RE.match(dirname)
    if not m:
        return None
    y, mo, d, h = (int(x) for x in m.groups())
    return dt.datetime(y, mo, d, h, tzinfo=UTC)


def parse_filename(hour_dir: dt.datetime, filename: str) -> tuple[dt.datetime, int] | None:
    """Return (clip_start_datetime, length_seconds) or None if unparseable."""
    m = FILE_RE.match(filename)
    if not m:
        return None
    minute, second, length = (int(x) for x in m.groups())
    start = hour_dir.replace(minute=minute, second=second)
    return start, length


def fetch_hour_dirs(client: httpx.Client, host: str) -> list[tuple[dt.datetime, str]]:
    r = client.get(f"{host}/cgi-bin/eventsdir.sh")
    r.raise_for_status()
    out = []
    for rec in r.json().get("records", []):
        d = parse_dirname(rec.get("dirname", ""))
        if d is not None:
            out.append((d, rec["dirname"]))
    return out


def fetch_hour_files(client: httpx.Client, host: str, hour_dir: dt.datetime, dirname: str):
    """Yield (start_datetime, length_seconds, url) for every clip in the hour."""
    r = client.get(f"{host}/cgi-bin/eventsfile.sh", params={"dirname": dirname})
    r.raise_for_status()
    body = r.json()
    if body.get("error") == "true":
        return
    for rec in body.get("records", []):
        fn = rec.get("filename", "")
        parsed = parse_filename(hour_dir, fn)
        if parsed is None:
            continue
        start, length = parsed
        url = f"{host}/record/{dirname}/{fn}"
        yield start, length, url


def analyze_gaps(clips: list[dict], gap_threshold_s: int = 90) -> dict:
    """Group clips into motion clusters. A gap larger than `gap_threshold_s`
    between the end of one clip and the start of the next starts a new cluster.
    Threshold is a bit above 60s so back-to-back minute clips stay in one run."""
    if not clips:
        return {"pattern": "none", "clusters": [], "clip_count": 0}

    clusters: list[dict] = []
    run = [clips[0]]
    for prev, cur in zip(clips, clips[1:]):
        prev_end = prev["start_dt"] + dt.timedelta(seconds=prev["length_s"])
        if (cur["start_dt"] - prev_end).total_seconds() > gap_threshold_s:
            clusters.append(_cluster(run))
            run = [cur]
        else:
            run.append(cur)
    clusters.append(_cluster(run))

    # "continuous" would mean essentially no gaps across the whole window.
    pattern = "continuous" if len(clusters) == 1 and len(clips) > 5 else "gapped"
    return {
        "pattern": pattern,
        "clusters": clusters,
        "clip_count": len(clips),
        "cluster_count": len(clusters),
    }


def _cluster(run: list[dict]) -> dict:
    return {
        "start_local": run[0]["start_local"],
        "end_local": run[-1]["start_local"],
        "start_utc": run[0]["start_utc"],
        "end_utc": run[-1]["start_utc"],
        "clips": len(run),
        "urls": [c["url"] for c in run],
    }


def parse_ts(value: str) -> dt.datetime:
    """Parse a user-supplied LOCAL wall-clock time and return it as UTC.
    The recorder names everything in UTC, so we convert immediately."""
    for fmt in ("%Y-%m-%d %H:%M", "%Y-%m-%dT%H:%M", "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%S"):
        try:
            naive = dt.datetime.strptime(value, fmt)
        except ValueError:
            continue
        return naive.replace(tzinfo=LOCAL_TZ).astimezone(UTC)
    raise argparse.ArgumentTypeError(
        f"unrecognized timestamp {value!r}; use 'YYYY-MM-DD HH:MM' (local time)"
    )


def fmt_local(when_utc: dt.datetime) -> str:
    return when_utc.astimezone(LOCAL_TZ).strftime("%Y-%m-%d %H:%M:%S")


def main() -> int:
    ap = argparse.ArgumentParser(description="Enumerate camera recording clips for a time range via the recorder's listing API.")
    ap.add_argument("--start", required=True, type=parse_ts, help="Range start, local time 'YYYY-MM-DD HH:MM'.")
    ap.add_argument("--end", required=True, type=parse_ts, help="Range end, local time 'YYYY-MM-DD HH:MM'.")
    ap.add_argument("--host", default=DEFAULT_HOST, help=f"Recorder base URL (default {DEFAULT_HOST}).")
    ap.add_argument("--json", action="store_true", help="Emit structured JSON.")
    ap.add_argument("--summary-only", action="store_true", help="Only print the gap/pattern summary, no per-clip lines.")
    args = ap.parse_args()

    if args.end < args.start:
        print("error: --end is before --start", file=sys.stderr)
        return 2

    with httpx.Client(timeout=TIMEOUT, follow_redirects=True) as client:
        try:
            hour_dirs = fetch_hour_dirs(client, args.host)
        except httpx.HTTPError as exc:
            print(f"error: cannot reach recorder listing API: {exc}", file=sys.stderr)
            return 1

        # Only query hours that could overlap the requested range.
        range_start_hour = args.start.replace(minute=0, second=0, microsecond=0)
        clips: list[dict] = []
        for hour_dir, dirname in hour_dirs:
            if hour_dir < range_start_hour or hour_dir > args.end:
                continue
            try:
                for start, length, url in fetch_hour_files(client, args.host, hour_dir, dirname):
                    if args.start <= start <= args.end:
                        clips.append({
                            "start_dt": start,
                            "start_utc": start.isoformat(),
                            "start_local": fmt_local(start),
                            "length_s": length,
                            "url": url,
                        })
            except httpx.HTTPError as exc:
                print(f"[warn] failed to list {dirname}: {exc}", file=sys.stderr)

    clips.sort(key=lambda c: c["start_dt"])
    gaps = analyze_gaps(clips)

    if args.json:
        out = {
            "host": args.host,
            "timezone": {"local": "Europe/Berlin", "recorder": "UTC"},
            "range_local": {
                "start": args.start.astimezone(LOCAL_TZ).isoformat(),
                "end": args.end.astimezone(LOCAL_TZ).isoformat(),
            },
            "range_utc": {"start": args.start.isoformat(), "end": args.end.isoformat()},
            "clip_count": len(clips),
            "gap_analysis": {k: v for k, v in gaps.items() if k != "clusters"} | {"clusters": gaps["clusters"]},
            "clips": [{k: v for k, v in c.items() if k != "start_dt"} for c in clips],
        }
        print(json.dumps(out, indent=2, ensure_ascii=False))
        return 0

    print(
        f"[summary] {len(clips)} clip(s) in range — pattern: {gaps['pattern']} "
        f"({gaps.get('cluster_count', 0)} motion cluster(s))  [times shown in local Europe/Berlin]",
        file=sys.stderr,
    )
    if gaps["pattern"] == "continuous":
        print(
            "[warn] recordings are effectively CONTINUOUS across this window "
            "(one unbroken cluster). For a motion-triggered camera that is "
            "unexpected — worth reporting to the user.",
            file=sys.stderr,
        )
    for i, c in enumerate(gaps["clusters"], 1):
        print(f"[cluster {i}] {c['start_local']} -> {c['end_local']}  ({c['clips']} clip(s))", file=sys.stderr)

    if not args.summary_only:
        for c in clips:
            print(f"{c['start_local']}  ({c['length_s']:>2}s)  {c['url']}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
