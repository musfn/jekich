#!/usr/bin/env bash
# rename-client.sh - Rename a WireGuard client in PiVPN
# Usage: sudo ./rename-client.sh <old_name> <new_name>
#
# Обновляет: clients.txt, <name>.conf, ключи (_priv/_pub/_psk) и
# маркеры пира в серверном wg0.conf. Перед изменениями делает бэкап.

set -euo pipefail

# ==== Configurable paths (для тестов можно переопределить через env) ====
WG_DIR="${WG_DIR:-/etc/wireguard}"
WG_INTERFACE="${WG_INTERFACE:-wg0}"
SKIP_RESTART="${SKIP_RESTART:-0}"

CONFIGS_DIR="${WG_DIR}/configs"
KEYS_DIR="${WG_DIR}/keys"
CLIENTS_TXT="${CONFIGS_DIR}/clients.txt"
SERVER_CONF="${WG_DIR}/${WG_INTERFACE}.conf"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/wg-rename}"
MAX_NAME_LEN=15

# ==== Helpers ====
log() { printf '[rename] %s\n' "$*" >&2; }
err() { printf '[rename][ERROR] %s\n' "$*" >&2; }
die() { err "$*"; exit 1; }

validate_name() {
    local name="$1"
    [[ -n "$name" ]]                          || die "empty name"
    (( ${#name} <= MAX_NAME_LEN ))            || die "name longer than ${MAX_NAME_LEN} chars"
    [[ "$name" =~ ^[a-zA-Z0-9._@-]+$ ]]       || die "invalid chars (allowed: a-z A-Z 0-9 . _ @ -)"
    [[ "$name" =~ ^[a-zA-Z] ]]                || die "name must start with a letter"
    [[ "$name" != "server" ]]                 || die "'server' is reserved"
}

require_root() {
    [[ $EUID -eq 0 ]] || die "run as root (use sudo)"
}

backup_all() {
    local stamp dir
    stamp="$(date +%Y%m%d-%H%M%S)"
    dir="${BACKUP_ROOT}/${stamp}"
    mkdir -p "$dir"
    [[ -f "$CLIENTS_TXT" ]] && cp -a "$CLIENTS_TXT" "$dir/"
    [[ -f "$SERVER_CONF" ]] && cp -a "$SERVER_CONF" "$dir/"
    log "backup created: $dir"
    echo "$dir"
}

# ==== Main ====
main() {
    local old="${1:-}" new="${2:-}"
    [[ -n "$old" && -n "$new" ]] || die "usage: $0 <old_name> <new_name>"

    require_root

    # Pre-flight checks
    [[ "$old" == "$new" ]]                                   && die "old and new names are identical"
    validate_name "$new"
    [[ -f "${CONFIGS_DIR}/${old}.conf" ]]                    || die "client '${old}' not found"
    [[ -f "${CONFIGS_DIR}/${new}.conf" ]]                    && die "target client '${new}' already exists"

    local backup_dir
    backup_dir="$(backup_all)"

    # 1. clients.txt
    if grep -q "^${old} " "$CLIENTS_TXT"; then
        sed -i "s/^${old} /${new} /" "$CLIENTS_TXT"
        log "updated ${CLIENTS_TXT}"
    else
        log "WARN: '${old}' not present in clients.txt (skipping)"
    fi

    # 2. client config
    mv "${CONFIGS_DIR}/${old}.conf" "${CONFIGS_DIR}/${new}.conf"
    log "renamed ${old}.conf -> ${new}.conf"

    # 3. keys
    for ext in priv pub psk; do
        if [[ -f "${KEYS_DIR}/${old}_${ext}" ]]; then
            mv "${KEYS_DIR}/${old}_${ext}" "${KEYS_DIR}/${new}_${ext}"
            log "renamed ${old}_${ext} -> ${new}_${ext}"
        fi
    done

    # 4. server config markers
    if grep -q "^### begin ${old} ###$" "$SERVER_CONF"; then
        sed -i "s/^### begin ${old} ###$/### begin ${new} ###/; \
                s/^### end ${old} ###$/### end ${new} ###/" "$SERVER_CONF"
        log "updated markers in ${SERVER_CONF}"
    else
        log "WARN: no '### begin ${old} ###' markers in ${SERVER_CONF}"
    fi

    # 5. restart
    if [[ "$SKIP_RESTART" == "1" ]]; then
        log "SKIP_RESTART=1, not restarting ${WG_INTERFACE}"
    else
        log "restarting wg-quick@${WG_INTERFACE}"
        systemctl restart "wg-quick@${WG_INTERFACE}"
    fi

    log "✔ renamed '${old}' -> '${new}' (backup: ${backup_dir})"
}

main "$@"
