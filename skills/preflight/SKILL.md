---
name: preflight
description: |
  Proxmox pre-change health assessment for HP T630 hosts.
  Use before any non-trivial host or container operation.
  Runs the local preflight script and summarizes blockers, risks, and headroom.
  Triggers: preflight, health check, change prep, risk check, before change.
compatibility: opencode
metadata:
  platform: proxmox
  hardware: hp-t630
---

# Preflight Skill

Run this skill before any non-trivial system change.

## When To Use

- Before upgrades, migrations, storage changes, network/firewall edits, or service-impacting operations.
- Before container maintenance that may affect uptime or data integrity.
- Any time AGENTS.md requires an Assessment step.
- After a crash or unexpected reboot to perform incident forensics.

## Command

`preflight.sh` liegt neben dieser SKILL.md im Unterordner `scripts/`
(`<SKILL_DIR>` = Verzeichnis dieser SKILL.md, z. B.
`<projekt>/.agents/skills/preflight/`):

```bash
<SKILL_DIR>/scripts/preflight.sh
```

Optional log artifact:

```bash
<SKILL_DIR>/scripts/preflight.sh --log
```

## Available Modes

| Mode | Purpose | Command |
|------|---------|---------|
| `--pre-change` | Quick risk assessment before changes (default) | `preflight.sh` |
| `--incident` | Full forensics after crash/reboot | `preflight.sh --incident` |
| `--pre-update` | Thermal & resource check before heavy updates | `preflight.sh --pre-update` |
| `--target <ID>` | Deep inspection of a specific CT/VM | `preflight.sh --target 106` |
| `--monitor` | Continuous monitoring during operations | `preflight.sh --monitor` |

## Required Output Summary

After command execution, summarize:

- Proxmox version and host uptime
- Storage usage, memory pressure, and CPU load
- SMART/SSD health signals
- Target service/container health and recent failures
- Backup status and last relevant backup outcomes
- Compatibility risks (packages, kernel/driver notes, T630 headroom)
- Blockers and go/no-go recommendation

## Escalation Rules

- If backup status is stale or failing, flag as elevated risk before proceeding.
- If resource headroom is low, require mitigation plan first.
- If recent critical errors exist in logs, investigate before making changes.
