# Agent Skills

Selbst erstellte Agent-Skills für dieses Homeserver-/Home-Assistant-Setup,
konsolidiert in einem Repository und installierbar mit dem
[`skills`](https://www.npmjs.com/package/skills)-CLI.

## Installation

```bash
# alle Skills, projektlokal, in alle erkannten Agent-Verzeichnisse
npx skills add TomTom101/agent-skills --all

# nur auflisten
npx skills add TomTom101/agent-skills -l

# gezielt, global (user-level)
npx skills add TomTom101/agent-skills -s preflight -g
```

Der CLI erkennt das Layout `skills/<name>/SKILL.md` automatisch.

## Inhalt (8 Skills)

| Skill (Verzeichnis) | `name` | Herkunft | Zweck |
|---|---|---|---|
| [`analyze-video`](./skills/analyze-video/SKILL.md) | `analyze-video` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | Find and analyze surveillance-camera footage for a described time range to locate specific objects, people, animals, or events. |
| [`host-backup`](./skills/host-backup/SKILL.md) | `host-backup` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | Führt ein Backup der relevanten Proxmox Host-Dateien (pmxcfs, network, zfs) auf die externe 4TB Platte (/external-hdd) aus. |
| [`kleinanzeigen-watch`](./skills/kleinanzeigen-watch/SKILL.md) | `kleinanzeigen-watch` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | Runs the kleinanzeigen.de search jobs defined in a YAML file (default ./kleinanzeigen.yaml, e.g. |
| [`logstore`](./skills/logstore/SKILL.md) | `logstore` | global — `~/.agents/skills` | Review centralized Proxmox guest and Home Assistant logs. |
| [`mem-audit`](./skills/mem-audit/SKILL.md) | `mem-audit` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | RAM allocation vs real usage audit for the Proxmox host, with pressure criteria that do not fall for the usual traps (page cache / tmpfs inflation,… |
| [`preflight`](./skills/preflight/SKILL.md) | `preflight` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | Proxmox pre-change health assessment for HP T630 hosts. |
| [`proxmox`](./skills/proxmox/SKILL.md) | `proxmox` | `agent` — TomTom101/tomtom-home (`.agents/skills`) | Proxmox VE virtualization platform reference for VM/LXC management, clustering, storage, and networking. |
| [`reflect`](./skills/reflect/SKILL.md) | `reflect-learnings` | global — `~/.agents/skills` | Analyze recent conversations to extract reusable learnings, patterns, and prompts. |

## Herkunft

- **`agent` — TomTom101/tomtom-home (`.agents/skills`)** — 6: `analyze-video`, `host-backup`, `kleinanzeigen-watch`, `mem-audit`, `preflight`, `proxmox`
- **global — `~/.agents/skills`** — 2: `logstore`, `reflect`

## Nicht enthalten (fremde Skills)

Bewusst nicht übernommen; Herkunft zur Nachvollziehbarkeit:

| Skill(s) | Herkunft |
|---|---|
| `cavecrew`, `caveman`, `caveman-commit`, `caveman-compress`, `caveman-help`, `caveman-review`, `caveman-stats`, `compress` | https://github.com/juliusbrussee/caveman (belegt über `skills-lock.json` im agent-Repo) |
| `home-assistant-best-practices` | https://github.com/homeassistant-ai/skills (belegt über `skills-lock.json`) |
| `skill-creator` | Anthropic (mitgelieferte `LICENSE.txt`, Copyright) |
| `minecraft-*` (19 Skills) | https://github.com/AIKUSAN/minecraft-agent-skills-bundle |
| `spook` | https://github.com/frenck/spook (`plugins/spook/skills/spook`, MIT, © Franck Nijhof) |

## Hinweis zur Portabilität

Diese Skills sind auf das eigene Setup zugeschnitten. Mehrere enthalten **lokale
Absolutpfade** (z. B. `/home/opencode/agent/.agents/skills/<name>/scripts/…`, die
Proxmox-Node `pve`, den HP T630) und müssen nach dem Installieren ggf. angepasst
werden. Betroffen: `host-backup`, `preflight`, `mem-audit`, `kleinanzeigen-watch`.

## Regel für Änderungen

Die Skills wurden unverändert aus ihren Quellen übernommen. Änderungen bitte in der
jeweiligen Quelle nachziehen und diese Sammlung neu erzeugen.
