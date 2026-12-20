---
name: analyze-video
description: >
  Find and analyze surveillance-camera footage for a described time range to
  locate specific objects, people, animals, or events. Use this skill whenever
  the user asks what appeared on the camera during a period — e.g. "search for
  cats between last night and this morning", "was anyone at the door yesterday
  afternoon?", "check the camera for packages this morning", "when did the car
  leave?", or any request to review, scan, or search recorded video by time.
  Trigger this even if the user does not say the word "video" — phrases about
  the camera, the recordings, "what happened", or "did you see X" over a time
  window all belong here. Handles relative times ("gestern Abend", "heute
  morgen", "last night") by resolving them against the current date/time.
compatibility: opencode
metadata:
  platform: proxmox
  recorder: http://192.168.178.49
---

# Analyze Video

Search the surveillance camera's recordings over a time range for a specific
subject (a cat, a person, a parcel, a vehicle, movement in general) and report
back **when** it was seen with a one-line description per hit.

The recorder holds far too much footage to watch minute by minute, so the whole
point of this skill is to be **smart about which clips you actually download and
send to the model**. You bisect the timeline instead of brute-forcing it.

## The recorder

The camera records on **motion**, so clips do NOT exist for every minute, and
their filenames are **not** a fixed pattern — each clip encodes its real start
second and length:

```
http://192.168.178.49/record/<YYYY>Y<MM>M<DD>D<HH>H/<MM>M<SS>S<LEN>.mp4
```

Examples on 2026-07-13:
- `.../record/2026Y07M13D18H/53M06S54.mp4` — started **18:53:06**, 54 s long.
- `.../record/2026Y07M13D18H/43M56S04.mp4` — started **18:43:56**, only 4 s.
- `.../record/2026Y07M13D18H/44M00S60.mp4` — started **18:44:00**, 60 s.

Because filenames are event-specific, **you cannot guess or construct them** —
you must ask the recorder. It exposes two JSON listing endpoints (the
authoritative source of truth):

- `GET /cgi-bin/eventsdir.sh` — lists the hour-directories that actually contain
  recordings (newest first). Hours with no motion don't appear at all.
- `GET /cgi-bin/eventsfile.sh?dirname=<hour>` — lists the real clip filenames in
  that hour, e.g. `?dirname=2026Y07M13D18H`.

`enumerate_segments.py` wraps both endpoints for you and returns clips filtered
to your time range plus a motion-cluster analysis. Always go through it; never
hand-build URLs.

Because recording is motion-triggered, the timeline is a series of recorded
**clusters** separated by gaps of silence. Each cluster is one motion event
worth looking at. If a window shows one long unbroken cluster instead of
discrete events, that is unexpected for a motion camera and worth flagging.

### Time zones — important

The recorder's clock runs on **UTC**, so its directory and file names are in
UTC (e.g. `2026Y07M13D17H/54M00S60.mp4` is 17:54 **UTC**). The user thinks in
**local time** (Europe/Berlin, currently UTC+2 in summer). `enumerate_segments.py`
handles this for you: you pass local wall-clock times on `--start`/`--end`, it
converts to UTC for the API, and it prints clip times back in local time. So
you work entirely in the user's local time and never do the ±2h math yourself —
just make sure the times you feed the enumerator are the local ones the user
meant. (The clip URLs still contain the raw UTC names; that's expected.)

## Workflow

### 1. Resolve the time range

Turn the user's words into a concrete start/end in **local time**. Get the
current time first so relative expressions resolve correctly.

```bash
date '+%Y-%m-%d %H:%M %A %Z'
```

Interpret naturally, and when a phrase is fuzzy, pick sensible boundaries and
**state the range you chose** so the user can correct you:

| User says | Reasonable range |
|-----------|------------------|
| "gestern Abend bis heute morgen" | yesterday 18:00 → today 09:00 |
| "last night" | yesterday 20:00 → today 06:00 |
| "this morning" | today 06:00 → today 12:00 |
| "yesterday afternoon" | yesterday 12:00 → yesterday 18:00 |

If the range is genuinely ambiguous or huge (multiple days), ask the user to
confirm before spending time and API budget.

### 2. Discover which clips exist

```bash
uv run --no-project \
  .agents/skills/analyze-video/scripts/enumerate_segments.py \
  --start "2026-07-12 18:00" --end "2026-07-13 09:00" --json
```

This calls the recorder's listing API and returns the real clips in range plus
`gap_analysis`. Read the pattern:

- **`pattern: "gapped"`** — the normal case. Each entry in `clusters` is a
  motion event and carries its clip `urls`. These clusters are your search
  units; a short cluster is a single event, so its first clip is representative.
- **`pattern: "continuous"`** — one long unbroken run of clips with no gaps.
  That contradicts motion-only recording. **Report this to the user** ("the
  camera recorded continuously across this window rather than only on motion —
  worth checking its configuration"), then bisect across the whole run (step 3).
- **`pattern: "none"`** — no clips in that window (the hour-directories don't
  even exist). Tell the user plainly; there is nothing to analyze.

### 3. Search by bisection, not brute force

Downloading and sending every clip is slow and expensive. Instead, exploit the
fact that in surveillance footage the scene is mostly static and **changes are
what matter**. Narrow in on where the subject appears:

1. **Anchor the ends.** Analyze the **first** clip and the **last** clip of the
   range (or of a cluster). Ask each: is the subject present?
2. **Compare.** If the subject is absent at the start and present at the end
   (or vice versa), the transition happened *somewhere in between*.
3. **Halve.** Analyze the clip in the **middle** of that interval. Whichever
   half now straddles the change, recurse into it. Each step roughly halves the
   remaining minutes, so even a long night collapses to a handful of clips.
4. **Stop** when you have pinned the appearance/disappearance to a specific
   minute or a small run of adjacent minutes.

When the recording is **gapped** (motion clusters), you usually don't even need
deep bisection: check the first minute of each cluster. If the subject is there,
that cluster is a hit; only bisect *within* a long cluster if you need the exact
moment.

Think of the goal as *diffing the timeline*: you are hunting for the frames
where something is different, not cataloguing every clip.

### 4. Analyze a clip

`analyze_camera_video.py` downloads the internal MP4 (OpenRouter cannot reach
`192.168.178.x`), embeds it, and runs it through `google/gemini-3.1-flash-lite`
by default. Steer it toward the subject with `--prompt` and use `--json` when
you need to parse the answer programmatically during bisection:

```bash
uv run --no-project \
  .agents/skills/analyze-video/scripts/analyze_camera_video.py --json \
  --prompt "Is there a CAT in this clip? Answer yes/no first, then, if yes, note the timestamp within the clip and what it does. Only report a cat if you can clearly see one; do not guess." \
  "http://192.168.178.49/record/2026Y07M13D17H/54M00S60.mp4"
```

Keep the prompt tightly focused on the subject the user asked about — a narrow
question gives cleaner yes/no signals for the bisection and cheaper responses.
You can pass several URLs at once when you want to batch a cluster.

**Model choice.** The script defaults to `google/gemini-3.1-flash-lite`, and
you should keep it for object search. On real footage, the pricier
`gemini-3.5-flash` *hallucinated a cat that was not actually in the frame*,
while lite reported only what was really there — at ~11× lower cost. For a
search task, a false positive (an invented object) is worse than a plainer
description: it produces phantom "hits" the user then has to disprove. lite is
more conservative and has not been wrong in testing. Reach for
`--model google/gemini-3.5-flash` only when you want a richer second opinion on
a clip you already believe is a hit — and treat any extra objects it adds with
skepticism unless you can confirm them.

### 5. Report

Give the user a **hit list**: each line a timestamp and one sentence on what was
seen. Order chronologically. Be honest about coverage.

```
Suche nach Katzen, 12.07. 18:00 – 13.07. 09:00 (Kamera-Aufnahmen: 3 Cluster)

Treffer:
- 13.07. 06:14  Schwarz-weiße Katze läuft von links durchs Bild Richtung Tür.
- 13.07. 06:51  Vermutlich dieselbe Katze sitzt kurz vor dem Fenster.

Keine Katze in den Aufnahmen um 22:30 (nur eine Person, die das Licht ausmacht).
```

If nothing matched, say so and briefly note what *was* in the footage, so the
user knows the search actually ran. If you had to choose range boundaries,
restate them so the user can widen the search if needed.

## Cost awareness

`analyze_camera_video.py` reports the real USD cost of every call (from
OpenRouter's `usage` block) — per clip in human mode, plus a total across all
clips, and as `cost_usd` in `--json` mode. Use these actual numbers rather than
guessing.

As a rule of thumb with the default `flash-lite` model, analyzing **one
60-second clip costs roughly $0.0015–0.002** (~5.5k prompt tokens, dominated by
~5.4k video tokens for the minute of footage, plus a short completion). So
scanning a full hour clip by clip is on the order of **$0.10**. Using
`gemini-3.5-flash` instead is about **10× more** (~$0.017/clip), so reserve it
for confirming individual hits rather than bulk scanning.

Bisection is what keeps this cheap — prefer it over scanning. If a range would
still require analyzing many dozens of clips (e.g. a continuous multi-hour
window with no gaps to exploit), multiply the clip count by the per-clip cost
above, tell the user the rough estimate, and confirm before proceeding.

## Prerequisites

- `uv` on PATH (`~/.local/bin/uv`). Both scripts are PEP-723 and self-install
  their one dependency (`httpx`).
- `OPENROUTER_API_KEY` is already present in the agent's shell environment.
  Do not export it manually, search for it, or read it from any file. The
  `analyze_camera_video.py` wrapper picks it up automatically. Never print the
  key value in output.
