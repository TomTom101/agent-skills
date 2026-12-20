#!/bin/bash
# ==============================================================================
# Proxmox Host Configuration Backup Script
# ==============================================================================
# Dieses Skript sichert die wichtigsten Host-Konfigurationen inkl. der 
# zugrundeliegenden SQLite-Datenbank des pmxcfs.
# 
# Ausführung muss als 'root' erfolgen!
# ==============================================================================

set -e # Beende bei Fehlern

BACKUP_DIR="/external-hdd/pve-config-backups"
DATE=$(date +%Y-%m-%d_%H-%M-%S)
ARCHIVE_NAME="pve-host-backup-$DATE.tar.gz"
TEMP_DIR=$(mktemp -d)

echo "Starte Proxmox Host Backup nach $BACKUP_DIR..."

# 1. Sicherstellen, dass das Zielverzeichnis existiert
mkdir -p "$BACKUP_DIR"

# 2. Backup der SQLite pmxcfs Datenbank (wichtigster Schritt für konsistentes Restore)
# ACHTUNG: pmxcfs nutzt WAL (Write-Ahead Logging). Ein simples 'cp' von config.db reicht nicht aus
# und führt zu inkonsistenten/unvollständigen Backups, da Transaktionen im -wal File liegen.
# Die sichere Methode ist der native sqlite3 Backup-Befehl.
echo "Sichere config.db via sqlite3..."
sqlite3 /var/lib/pve-cluster/config.db ".backup '$TEMP_DIR/config.db'"

# 3. Sammeln weiterer wichtiger Plaintext-Konfigurationen zur Lesbarkeit
echo "Sichere /etc Ordner..."
cp -r /etc/network "$TEMP_DIR/network"
cp -r /etc/pve "$TEMP_DIR/pve-plaintext" || true # ignoriert fuse fehler
cp /etc/hosts "$TEMP_DIR/hosts"
cp /etc/hostname "$TEMP_DIR/hostname"
cp /etc/resolv.conf "$TEMP_DIR/resolv.conf"
cp /etc/fstab "$TEMP_DIR/fstab"
cp /etc/vzdump.conf "$TEMP_DIR/vzdump.conf" 2>/dev/null || true

# 3b. Vollstaendige /etc-Sicherung. /etc/pve ist ein pmxcfs-FUSE-Mount und wird
# ausgeschlossen (bereits als pve-plaintext erfasst). Enthaelt u.a.
# /etc/kernel/cmdline, /etc/modprobe.d, /etc/sysctl.d, /etc/systemd,
# /etc/nut, /etc/ssh, /etc/apt, /etc/default, /etc/zfs.
echo "Sichere komplettes /etc..."
tar -C / --exclude='etc/pve' -cf - etc | tar -C "$TEMP_DIR" -xf -

# 4. ZFS Properties sichern (da ZFS im Einsatz ist)
echo "Sichere ZFS Properties..."
zfs get all > "$TEMP_DIR/zfs-properties.txt" || true
zpool status > "$TEMP_DIR/zpool-status.txt" || true

# 5. Archiv erstellen
echo "Erstelle Archiv: $ARCHIVE_NAME..."
tar -czf "$BACKUP_DIR/$ARCHIVE_NAME" -C "$TEMP_DIR" .

# 6. Aufräumen
rm -rf "$TEMP_DIR"

# 7. Retention Policy: Behalte nur die Backups der letzten 30 Tage
echo "Wende Retention Policy an (behalte letzte 30 Tage)..."
find "$BACKUP_DIR" -name "pve-host-backup-*.tar.gz" -type f -mtime +30 -exec rm {} \;

echo "Backup erfolgreich abgeschlossen: $BACKUP_DIR/$ARCHIVE_NAME"
