---
name: mem-audit
description: |
  RAM allocation vs real usage audit for the Proxmox host, with pressure
  criteria that do not fall for the usual traps (page cache / tmpfs inflation,
  swap volume as a false positive).
  Shows, per guest, configured memory against Proxmox semantics (current -
  file), raw cgroup current, anon, shmem, swap stock vs swap.max, refault
  churn, events max, OOM kills and peak, plus host commit/limit and ZFS ARC.
  Use to find idle guests that can be sized down, to verify a reallocation,
  to check host headroom before a change, or to judge whether an OOM/swap
  finding is real pressure.
  Triggers: mem audit, memory check, RAM audit, allocated vs usage, headroom,
  overcommit check, resource check, swap pressure, refault, OOM check.
compatibility: opencode
metadata:
  platform: proxmox
  hardware: hp-t630
---

# Mem-Audit Skill

Repeatable RAM allocation vs usage audit for the Proxmox host, built so that
the two classic misreadings cannot happen:

1. **Page cache / tmpfs inflation.** Proxmox reports `memory.current -
   memory.stat.file`, and on cgroup v2 `file` contains tmpfs/shmem as well.
   The PVE number therefore hides a guest's shared memory (e.g. postgres
   `shared_buffers` in `/dev/shm`). The script prints both views.
2. **Swap volume mistaken for pressure.** Cold anon pages parked in swap cost
   nothing. Pressure is *activity*, not stock — see `--delta`.

## When To Use

- Before raising/lowering guest memory allocations.
- To find idle guests that can be sized down to reduce host overcommit.
- To verify a rebalancing change took effect and freed headroom.
- During incident forensics after an OOM/hang (like the Minecraft crash).
- When a guest "looks" memory-hungry in the GUI (high `memory.current` or lots
  of swap) and you need to know whether that is real pressure.

## Command

```bash
# <SKILL_DIR> = Verzeichnis dieser SKILL.md
#   (<projekt>/.agents/skills/mem-audit/)
<SKILL_DIR>/scripts/mem-audit.sh
```

**Do not run it with `sudo`** — `sudo` needs a tty here. The script calls
`timeout 20 sudo -n pct/qm` itself.

Options:

| Flag | Purpose |
|------|---------|
| (none) | Running guests table + host commit summary |
| `--all` | Include stopped guests in the table |
| `--target <ID>` | Inspect a single guest only |
| `--delta <sec>` | Second sample after N s → per-minute rates (CTs only) |
| `--json` | Machine-readable output |
| `--version` | Print version |

## Reading The Output

Host line:

- `Committed_AS` vs `CommitLimit`: committed > limit means the host is
  over-committed (see `vm.overcommit_*` and the ZFS ARC). Check the ARC line
  too: `zfs_arc_max=4G` on the T630, and an ARC at its cap is normal.

Per guest:

- **Alloc** = for running CTs the live `memory.max` (bytes → MiB), for VMs the
  `MEM(MB)` from `qm list`, for stopped CTs the config value (only with `--all`).
- **PVE** = `memory.current - memory.stat.file` → what the Proxmox GUI shows.
  Understates guests with tmpfs/shmem usage; `Shm` exposes that.
- **Cur** = raw `memory.current` → this is what `memory.max` caps. A high value
  with reclaim idle (pgscan 0) is reclaimable cache, not pressure.
- **Anon** = private workload memory; **Shm** = tmpfs/shared memory
  (not droppable, only swappable). `Anon + Shm + kernel` is the floor below
  which an allocation must not go.
- **Swap/Max** = `swap.current` / `swap.max` (= the config's `swap:` field).
  Stock only. Reaching the cap with rising churn is a different story.
- **Refl% / Reflt** = `workingset_refault_anon / (refault_anon +
  workingset_activate_anon)` plus the raw event count, container lifetime.
  >50 % means evicted anon pages are reactivated → working set exceeds the
  limit. **Always judge the ratio with the count**: ~70 % over 255 events
  (i.e. tens per hour) is noise; 70 % over 90k events is thrash.
- **OOM** = `memory.events oom_kill` since container start. Any value > 0 is
  evidence that the limit actually bit (cross-check `dmesg -T | grep oom-kill`).
- **Peak** = `memory.peak` since container start (resets on restart) — NOT a
  calendar maximum. True month/year maxima need an external monitor.
- **VM rows** = `Cur` is the QEMU process RSS (balloon + free-page-reporting
  active), not guest-internal usage; no cgroup counters exist for VMs.

`--delta` is the pressure test. Read it as:

| Observation | Meaning |
|---|---|
| `pgscan`/`pgsteal`/`max` all 0 per min | kernel is not reclaiming → no pressure, regardless of Swap stock |
| Swap rising with refaults and pgscan | real pressure (working set too big) |
| Swap falling, refaults > 0, pgscan 0 | warm-up / drainage after a limit cut — self-resolving |
| `oom_kill` incrementing | the limit is actively killing processes |

## Environment Quirks (learned 2026-11-15)

- `pct list` / `qm list` need 5–9 s each on this hardware (weak CPU, busy
  `pvestatd`); the script runs them in parallel and wraps them in `timeout`.
- `pct config <id>` hangs intermittently in a 100 % CPU perl busy-loop
  (`/usr/bin/perl -T /usr/sbin/pct config …`). Never loop over it unguarded.
  The script avoids it for running guests (uses the cgroup instead) and wraps
  the stopped-guest path in `timeout 8`.
- `mawk` prints values > 2^31 in scientific notation and clamps `%d` at
  2147483647 → always `printf "%.0f"` for byte counters. Cost us a silent
  "0 MiB" for a VM RSS and a "2048 MiB" artefact on CT 105.
- A bare `pgrep -f "kvm -id N"` also matches the shell that ran the audit;
  anchor the pattern.

## Required Summary

- Host RAM total/available/swap, CommitLimit vs Committed_AS, overcommit, ARC.
- Per-guest: `Anon + Shm` as the honest floor, `Alloc` headroom, swap stock.
- A pressure verdict per suspicious guest from `--delta` (never from swap MiB
  alone) plus any `oom_kill`/`events max` evidence.
- Go / no-go for the allocation change, naming the guests.
- State that peak is since-start and that calendar maxima need monitoring.

## Safe Rebalancing Rules

- Never size a guest below `Anon + Shm + kernel`; `file` (page cache) is always
  free to give away.
- Lower an allocation only where `Anon + Shm` sits well below `Alloc` for days.
- Memory changes on a running CT apply **live** (the cgroup is updated); a
  restart is not required, but it does reset `memory.peak` and the
  `memory.events` counters — note that before using "peak since start" as an
  argument.
- Snapshot a container before changing memory.
- Never reduce critical infra (Pi-hole **111**, Nginx Proxy Manager 103, DNS,
  reverse proxy) without a connectivity-maintenance plan.
- Transient spikes from `apt`/package installs are the usual OOM trigger on
  tight containers (see `docs/LOG.md` §42.0, CT 105 at 384 MB). Raise the
  allocation temporarily around such runs instead of permanently oversizing.
- Keep headroom for the ZFS ARC; consider `zfs_arc_max` when sizing.
