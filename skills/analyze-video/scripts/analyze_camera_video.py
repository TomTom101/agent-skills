#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#     "httpx>=0.27",
# ]
# ///
"""
Analyze a surveillance-camera MP4 with a Gemini model via OpenRouter.

The MP4 lives on an internal URL that OpenRouter/Google cannot reach, so this
script downloads the file locally and embeds it base64-encoded in the request.
Focus of the analysis: which OBJECTS appear in the footage.

Usage:
    export OPENROUTER_API_KEY=sk-or-...
    ./analyze_camera_video.py "http://192.168.178.49/record/2026Y07M13D12H/59M00S60.mp4"

    # or read multiple URLs from stdin / a file, JSON output:
    ./analyze_camera_video.py --json URL1 URL2 ...

Notes:
    * Base64 inflates payload size by ~33%. Fine for short camera clips
      (seconds); large clips may hit request-size / token limits.
    * Uses the OpenRouter REST API directly (no SDK) so the video content-part
      is fully transparent and under our control.
"""
from __future__ import annotations

import argparse
import base64
import json
import mimetypes
import os
import sys

import httpx

OPENROUTER_URL = "https://openrouter.ai/api/v1/chat/completions"
# Default model. On real footage, gemini-3.5-flash was observed HALLUCINATING an
# object (a cat that was not present), while gemini-3.1-flash-lite reported only
# what was actually there — at ~11x lower cost. For object search, a model that
# doesn't invent things is more valuable than one that adds detail, so lite is
# the default. Override with --model for a second opinion / richer description.
MODEL = "google/gemini-3.1-flash-lite"

# Timeouts: downloads and multimodal inference can take a while.
DOWNLOAD_TIMEOUT = httpx.Timeout(120.0)
INFERENCE_TIMEOUT = httpx.Timeout(300.0)

DEFAULT_PROMPT = (
    "You are analyzing footage from a fixed surveillance camera. "
    "Your PRIMARY task is to identify every distinct OBJECT that appears "
    "in the video. Prioritize objects over scene description.\n\n"
    "Only report objects you can CLEARLY see in the footage. Do not guess, "
    "infer, or add objects that would merely be plausible for the setting — "
    "if you are not sure something is there, do not list it. It is better to "
    "report nothing than to invent an object that is not present.\n\n"
    "Report, in this order:\n"
    "1. Objects: list each distinct object (people, vehicles, animals, "
    "packages, bags, tools, etc.). For each, give a short label, an "
    "approximate count, and when in the clip it is visible.\n"
    "2. Movement: note any object that enters, leaves, or moves through "
    "the frame.\n"
    "3. Notable events: anything security-relevant (a person approaching, "
    "a vehicle stopping, an object being left behind or removed).\n\n"
    "Be concise and factual. If nothing of interest occurs, say so plainly."
)


def download_video(url: str) -> tuple[bytes, str]:
    """Download the MP4 from the internal URL. Returns (bytes, mime_type)."""
    with httpx.Client(timeout=DOWNLOAD_TIMEOUT, follow_redirects=True) as client:
        resp = client.get(url)
        resp.raise_for_status()
        data = resp.content

    mime = resp.headers.get("content-type", "").split(";")[0].strip()
    if not mime or not mime.startswith("video/"):
        guessed, _ = mimetypes.guess_type(url)
        mime = guessed or "video/mp4"
    return data, mime


def build_data_url(data: bytes, mime: str) -> str:
    b64 = base64.b64encode(data).decode("ascii")
    return f"data:{mime};base64,{b64}"


def analyze(url: str, api_key: str, prompt: str, model: str = MODEL) -> dict:
    """Analyze one clip. Returns a dict with the analysis text plus token/cost
    accounting from OpenRouter's `usage` block."""
    data, mime = download_video(url)
    size_mb = len(data) / (1024 * 1024)
    print(
        f"[info] downloaded {url} ({size_mb:.2f} MB, {mime})",
        file=sys.stderr,
    )

    data_url = build_data_url(data, mime)

    payload = {
        "model": model,
        # Ask OpenRouter to return exact accounting (token counts AND USD cost)
        # in the response's `usage` block, so we can report real per-run cost
        # without a second /generation lookup.
        "usage": {"include": True},
        "messages": [
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": prompt},
                    {
                        "type": "file",
                        "file": {
                            "filename": os.path.basename(url) or "clip.mp4",
                            "file_data": data_url,
                        },
                    },
                ],
            }
        ],
    }

    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }

    with httpx.Client(timeout=INFERENCE_TIMEOUT) as client:
        resp = client.post(OPENROUTER_URL, headers=headers, json=payload)
        if resp.status_code >= 400:
            raise RuntimeError(
                f"OpenRouter error {resp.status_code}: {resp.text}"
            )
        body = resp.json()

    try:
        content = body["choices"][0]["message"]["content"]
    except (KeyError, IndexError) as exc:
        raise RuntimeError(
            f"Unexpected response shape: {json.dumps(body)[:2000]}"
        ) from exc

    usage = body.get("usage") or {}
    return {
        "analysis": content,
        "cost_usd": usage.get("cost"),
        "prompt_tokens": usage.get("prompt_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "total_tokens": usage.get("total_tokens"),
        "video_bytes": len(data),
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Analyze camera MP4s with a Gemini model via OpenRouter."
    )
    parser.add_argument("urls", nargs="+", help="Internal MP4 URL(s).")
    parser.add_argument(
        "--model",
        default=MODEL,
        help=f"OpenRouter model id (default {MODEL}). Use "
             f"google/gemini-3.5-flash for a richer second opinion.",
    )
    parser.add_argument(
        "--prompt",
        default=DEFAULT_PROMPT,
        help="Override the analysis prompt.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit results as a JSON array to stdout.",
    )
    args = parser.parse_args()

    api_key = os.environ.get("OPENROUTER_API_KEY")
    if not api_key:
        print("error: OPENROUTER_API_KEY is not set", file=sys.stderr)
        return 2

    results = []
    exit_code = 0
    total_cost = 0.0
    cost_known = True
    for url in args.urls:
        try:
            res = analyze(url, api_key, args.prompt, args.model)
        except Exception as exc:  # noqa: BLE001 - report and continue
            print(f"[error] {url}: {exc}", file=sys.stderr)
            results.append({"url": url, "error": str(exc)})
            exit_code = 1
            continue

        res["url"] = url
        results.append(res)

        cost = res.get("cost_usd")
        if cost is None:
            cost_known = False
        else:
            total_cost += cost

        if not args.json:
            print(f"\n===== {url} =====")
            print(res["analysis"])
            cost_str = f"${cost:.5f}" if cost is not None else "unknown"
            print(
                f"[cost] {cost_str}  "
                f"({res.get('prompt_tokens')} prompt + "
                f"{res.get('completion_tokens')} completion tokens)",
                file=sys.stderr,
            )

    if args.json:
        print(json.dumps(results, indent=2, ensure_ascii=False))
    elif len(args.urls) > 1:
        total_str = f"${total_cost:.5f}" if cost_known else f"${total_cost:.5f}+ (some costs unknown)"
        print(f"\n[total cost] {len(results)} clip(s): {total_str}", file=sys.stderr)

    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
