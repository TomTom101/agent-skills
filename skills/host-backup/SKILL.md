---
name: host-backup
description: 'Führt ein Backup der relevanten Proxmox Host-Dateien (pmxcfs, network, zfs) auf die externe 4TB Platte (/external-hdd) aus. Trigger: "mach ein host backup", "sichere den proxmox host", "backup host config".'
---

# Proxmox Host Backup Skill

Dieser Skill triggert das Host-Backup-Skript, welches die Proxmox-Konfiguration (`config.db`), Netzwerk-Einstellungen (`/etc/network`), `fstab` und ZFS-Informationen auf den externen ZFS-Pool sichert.

## Ablauf des Backups

Das Skript liegt unter `/home/opencode/agent/.agents/skills/host-backup/scripts/backup_pve_host.sh`. Es muss als **root** ausgeführt werden, da es direkten Lesezugriff auf `/var/lib/pve-cluster/config.db` benötigt.

Da der `opencode` Agent standardmäßig nicht die Rechte hat, dieses Skript via `sudo` ohne Passwort auszuführen, musst du den User informieren und bitten, das Skript entweder:
1. Manuell als `root` auszuführen.
2. In die Root-Crontab einzutragen (als täglicher Cronjob).

## Anweisungen für den Agenten

Wenn der User ein Host-Backup anfordert:
1. Erkläre kurz, dass das Backup-Skript unter `/home/opencode/agent/.agents/skills/host-backup/scripts/backup_pve_host.sh` vorbereitet ist.
2. Zeige dem User den Inhalt des Backup-Ziels (`/external-hdd/pve-config-backups`), um zu validieren, dass es verfügbar ist (z. B. via `ls -la /external-hdd/pve-config-backups`).
3. Bitte den User, das Skript per `sudo bash /home/opencode/agent/.agents/skills/host-backup/scripts/backup_pve_host.sh` auszuführen oder hilf ihm bei der Einrichtung eines Cronjobs.

## Cronjob Einrichtung (Anleitung für den User)

Wenn der User das Backup automatisieren will, gib ihm diese Befehle für die Root-Crontab (`sudo crontab -e`):

```bash
# Proxmox Host Backup jeden Tag um 03:00 Uhr nachts
0 3 * * * /home/opencode/agent/.agents/skills/host-backup/scripts/backup_pve_host.sh >> /var/log/pve-host-backup.log 2>&1
```

## Restore Prozess

Im Falle eines Totalausfalls:
1. Proxmox neu installieren (gleiche Version).
2. Das Backup-Archiv entpacken.
3. Den Service `pve-cluster` stoppen (`systemctl stop pve-cluster`).
4. Die gesicherte `config.db` nach `/var/lib/pve-cluster/config.db` kopieren (Rechte prüfen!).
5. Den Service wieder starten (`systemctl start pve-cluster`).
6. Netzwerk (`/etc/network/interfaces`) manuell prüfen und ggf. wiederherstellen.
