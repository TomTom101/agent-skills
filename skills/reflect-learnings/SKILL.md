---
name: reflect-learnings
description: >
  Analyze recent conversations to extract reusable learnings, patterns,
  and prompts. Proposes updates to skills/snippets so improvements persist.
version: 1.0.0
author: you
triggers:
  - "/reflect"
  - "/retro"
  - "what did we learn"
allowed-tools:
  - Read
  - Write
  - Edit
  - Grep
  - Glob
  - Bash
---

# Reflect – Capture Learnings from Conversations

## When to run
- At the end of a complex task or debugging session
- After discovering a new workflow, prompt pattern, or coding pattern
- When the user explicitly types `/reflect` or asks "what did we learn?"

## Objectives
1. Scan recent conversation/context for:
   - Corrections the user made to the model
   - Approvals/confirmations that something worked well
   - Repeated patterns that led to success
2. Convert those into reusable:
   - "Rules of thumb"
   - Prompts/snippets
   - Checklist items
3. Propose updates instead of applying them blindly.

## Workflow
1. Collect context
   - Read the current conversation buffer (last N turns).
2. Detect signals
   - Extract:
     - `Corrections` (user said: "no", "wrong", "instead do")
     - `Success patterns` (user said: "yes", "this works", "keep this")
     - `New techniques` (first-time tools, libraries, or workflows)
3. Synthesize learnings
   - For each learning, produce:
     - `Title`
     - `Description`
     - `Example from convo`
     - `Proposed prompt/snippet`
     - `Where to store` (e.g. SKILL.md, snippets file, README)
     - `Confidence` (low/med/high)
4. Propose changes
   - Render a markdown preview of:
     - Suggested new snippets
     - Suggested modifications to existing skills
   - Ask for explicit approval before writing any files.
5. Apply changes (on approval)
   - Use `Write`/`Edit` to:
     - Update files in @docs
     - Update relevant SKILL.md files
     - Create new snippet files if needed.
