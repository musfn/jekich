#!/bin/bash

set -euo pipefail

### Constants

WG_DIR="${WG_DIR:-/etc/wireguard}"
WG_INTERFACE="${WG_INTERFACE:-wg0}"
MAX_NAME_LEN=15

CONFIGS_DIR="${WG_DIR}/configs"
KEYS_DIR="${WG_DIR}/keys"

CLIENTS_TXT="${CONFIGS_DIR}/clients.txt"
SERVER_CONF="${WG_DIR}/${WG_INTERFACE}.conf"

SETUP_VARS="${SETUP_VARS:-/etc/pivpn/wireguard/setupVars.conf}"
HOSTS_FILE="${HOSTS_FILE:-/etc/pivpn/hosts.wireguard}"

EXPORT_DIR=""
EXPORT_PRESENT=0
HOSTS_PRESENT=0

BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/pivpn/rename}"
BACKUP_DIR=""

TRANSACTION_STARTED=0
TRANSACTION_COMMITTED=0

declare -a RENAMED_FROM=()
declare -a RENAMED_TO=()

### Functions

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

die() {
  err "$*"
  exit 1
}

helpFunc() {
  echo "::: Rename a WireGuard client"
  echo ":::"
  echo "::: Usage: pivpn wg <-rn|rename> [<old_name> <new_name>]"
  echo ":::"
  echo "::: Commands:"
  echo ":::  [none]               Interactive mode"
  echo ":::  <old_name> <new_name> Rename client"
  echo ":::  -h,--help            Show this help dialog"
}

checkName() {
  local name="$1"

  [[ -n "${name}" ]] \
    || die "::: Name cannot be empty."

  [[ "${name}" =~ ^[a-zA-Z0-9.@_-]+$ ]] \
    || die "::: Name contains invalid characters."

  [[ ! "${name}" =~ ^[0-9]+$ ]] \
    || die "::: Names cannot be integers."

  [[ "${name:0:1}" != "-" ]] \
    || die "::: Name cannot start with a dash."

  [[ "${name:0:1}" != "." ]] \
    || die "::: Name cannot start with a dot."

  [[ "${#name}" -le "${MAX_NAME_LEN}" ]] \
    || die "::: Name cannot be longer than 15 characters."

  [[ "${name}" != "server" ]] \
    || die "::: Name 'server' is reserved."
}

clientExists() {
  local name="$1"

  awk -v name="${name}" '
    $1 == name { found = 1 }
    END { exit !found }
  ' "${CLIENTS_TXT}"
}

selectClient() {
  local selection
  local index
  local -a clients

  mapfile -t clients < <(
    awk 'NF { print $1 }' "${CLIENTS_TXT}"
  )

  [[ "${#clients[@]}" -gt 0 ]] \
    || die "::: There are no clients to rename."

  echo "::: Client list:"

  for index in "${!clients[@]}"; do
    printf "%d) %s\n" "$((index + 1))" "${clients[index]}"
  done

  read -r -p "::: Enter client index or name: " selection

  [[ -n "${selection}" ]] \
    || die "::: Selection cannot be empty."

  if [[ "${selection}" =~ ^[0-9]+$ ]]; then

    [[ "${#selection}" -le "${#clients[@]}" ]] \
      || die "::: Invalid client index."

    index=$((10#${selection}))

    (( index >= 1 && index <= ${#clients[@]} )) \
      || die "::: Invalid client index."

    OLD_NAME="${clients[index - 1]}"
  else
    OLD_NAME="${selection}"
  fi
}

checkPeerConsistency() {
  local prefix=""
  local registry_pub
  local file_pub
  local server_pub

  if [[ "${CLIENT_STATE}" == "disabled" ]]; then
    prefix="#[disabled] "
  fi

  registry_pub="$(awk -v name="${OLD_NAME}" '
    $1 == name { print $2 }
  ' "${CLIENTS_TXT}")"

  file_pub="$(cat "${KEYS_DIR}/${OLD_NAME}_pub")"

  server_pub="$(awk \
    -v begin="${prefix}### begin ${OLD_NAME} ###" \
    -v end="${prefix}### end ${OLD_NAME} ###" \
    -v prefix="${prefix}" '
      $0 == begin {
        if (opened || closed) invalid = 1
        opened = 1
        next
      }

      $0 == end {
        if (!opened || closed) invalid = 1
        opened = 0
        closed = 1
        next
      }

      opened {
        line = $0

        if (prefix != "") {
          if (index(line, prefix) != 1) {
            invalid = 1
          } else {
            line = substr(line, length(prefix) + 1)
          }
        }

        if (line ~ /^### (begin|end) /) {
          invalid = 1
        }

        if (line ~ /^PublicKey[[:space:]]*=/) {
          sub(/^PublicKey[[:space:]]*=[[:space:]]*/, "", line)
          pub = line
          count++
        }
      }

      END {
        if (invalid || opened || !closed || count != 1)
          exit 1

        print pub
      }
    ' "${SERVER_CONF}")" \
    || die "::: Invalid server peer block."

  [[ -n "${registry_pub}" &&
     "${registry_pub}" == "${file_pub}" &&
     "${registry_pub}" == "${server_pub}" ]] \
    || die "::: Public key mismatch."

  echo "::: Peer consistency verified."
}

loadPiVPNSettings() {
  [[ -f "${SETUP_VARS}" && ! -L "${SETUP_VARS}" ]] \
    || die "::: Missing or invalid PiVPN settings file."

  local install_home=""

  # PiVPN settings may reference unset variables.
  set +u
  source "${SETUP_VARS}"
  set -u

  [[ -n "${install_home}" && "${install_home}" == /* ]] \
    || die "::: Invalid install_home in PiVPN settings."

  EXPORT_DIR="${install_home}/configs"
}

checkOptionalFiles() {
  local old_export
  local new_export
  local hosts_count

  EXPORT_PRESENT=0
  HOSTS_PRESENT=0

  old_export="${EXPORT_DIR}/${OLD_NAME}.conf"
  new_export="${EXPORT_DIR}/${NEW_NAME}.conf"

  # Check destination exported configuration
  if [[ -e "${new_export}" || -L "${new_export}" ]]; then
    die "::: Target exported config already exists."
  fi

  # Check source exported configuration
  if [[ -e "${old_export}" || -L "${old_export}" ]]; then

    [[ -f "${old_export}" && ! -L "${old_export}" ]] \
      || die "::: Invalid exported config."

    cmp -s \
      "${CONFIGS_DIR}/${OLD_NAME}.conf" \
      "${old_export}" \
      || die "::: Exported config differs from source config."

    EXPORT_PRESENT=1

    echo "::: Exported config verified."
  else
    echo "::: Exported config not found (optional)."
  fi

  # Check Pi-hole hosts file
  if [[ -e "${HOSTS_FILE}" || -L "${HOSTS_FILE}" ]]; then

    [[ -f "${HOSTS_FILE}" && ! -L "${HOSTS_FILE}" ]] \
      || die "::: Invalid Pi-hole hosts file."

    if awk -v host="${NEW_NAME}.pivpn" '
      $2 == host { found = 1 }
      END { exit !found }
    ' "${HOSTS_FILE}"; then
      die "::: Target Pi-hole hostname already exists."
    fi

    hosts_count="$(awk -v host="${OLD_NAME}.pivpn" '
      $2 == host { count++ }
      END { print count+0 }
    ' "${HOSTS_FILE}")"

    if (( hosts_count > 0 )); then
      HOSTS_PRESENT=1
      echo "::: Pi-hole records found: ${hosts_count}"
    else
      echo "::: No Pi-hole records for this client."
    fi
  else
    echo "::: Pi-hole hosts file not found (optional)."
  fi
}

preFlightChecks() {
  local ext
  local path
  local registry_count
  local active_begin active_end
  local disabled_begin disabled_end

  echo "::: Performing pre-flight checks..."

  # Check mandatory directories
  [[ -d "${CONFIGS_DIR}" ]] \
    || die "::: Config directory not found."

  [[ -d "${KEYS_DIR}" ]] \
    || die "::: Keys directory not found."

  # Check mandatory files
  for path in \
    "${CLIENTS_TXT}" \
    "${SERVER_CONF}" \
    "${CONFIGS_DIR}/${OLD_NAME}.conf"; do

    [[ -f "${path}" && ! -L "${path}" ]] \
      || die "::: Missing or invalid file: ${path}"
  done

  # Check client registry consistency
  registry_count="$(awk -v name="${OLD_NAME}" '
    $1 == name { count++ }
    END { print count+0 }
  ' "${CLIENTS_TXT}")"

  [[ "${registry_count}" -eq 1 ]] \
    || die "::: Inconsistent client registry."

  # Check destination config
  path="${CONFIGS_DIR}/${NEW_NAME}.conf"

  [[ ! -e "${path}" && ! -L "${path}" ]] \
    || die "::: Target config already exists: ${path}"

  # Check source and destination keys
  for ext in priv pub psk; do

    path="${KEYS_DIR}/${OLD_NAME}_${ext}"

    [[ -f "${path}" && ! -L "${path}" ]] \
      || die "::: Missing or invalid key: ${path}"

    path="${KEYS_DIR}/${NEW_NAME}_${ext}"

    [[ ! -e "${path}" && ! -L "${path}" ]] \
      || die "::: Target key already exists: ${path}"

  done

  # Check active peer markers
  active_begin="$(grep -Fxc \
    "### begin ${OLD_NAME} ###" \
    "${SERVER_CONF}" || true)"

  active_end="$(grep -Fxc \
    "### end ${OLD_NAME} ###" \
    "${SERVER_CONF}" || true)"

  # Check disabled peer markers
  disabled_begin="$(grep -Fxc \
    "#[disabled] ### begin ${OLD_NAME} ###" \
    "${SERVER_CONF}" || true)"

  disabled_end="$(grep -Fxc \
    "#[disabled] ### end ${OLD_NAME} ###" \
    "${SERVER_CONF}" || true)"

  # Determine client state
  if [[ "${active_begin}" -eq 1 &&
        "${active_end}" -eq 1 &&
        "${disabled_begin}" -eq 0 &&
        "${disabled_end}" -eq 0 ]]; then

    CLIENT_STATE="active"

  elif [[ "${disabled_begin}" -eq 1 &&
          "${disabled_end}" -eq 1 &&
          "${active_begin}" -eq 0 &&
          "${active_end}" -eq 0 ]]; then

    CLIENT_STATE="disabled"

  else
    die "::: Inconsistent server peer markers."
  fi

  # Check destination peer markers
  if grep -Fxq \
    -e "### begin ${NEW_NAME} ###" \
    -e "### end ${NEW_NAME} ###" \
    -e "#[disabled] ### begin ${NEW_NAME} ###" \
    -e "#[disabled] ### end ${NEW_NAME} ###" \
    "${SERVER_CONF}"; then

    die "::: Target peer markers already exist."
  fi

  echo "::: Client state: ${CLIENT_STATE}"

  checkPeerConsistency
  loadPiVPNSettings
  checkOptionalFiles

  echo "::: Pre-flight checks completed successfully."
}

createBackup() {
  local ext

  echo "::: Creating backup..."

  umask 077

  mkdir -p -- "${BACKUP_ROOT}"
  chmod 700 -- "${BACKUP_ROOT}"

  BACKUP_DIR="$(mktemp -d \
    "${BACKUP_ROOT}/${OLD_NAME}-to-${NEW_NAME}-XXXXXXXX")"

  mkdir -p \
    "${BACKUP_DIR}/configs" \
    "${BACKUP_DIR}/keys" \
    "${BACKUP_DIR}/server" \
    "${BACKUP_DIR}/export" \
    "${BACKUP_DIR}/pivpn"

  # Client registry
  cp -a -- "${CLIENTS_TXT}" \
    "${BACKUP_DIR}/configs/clients.txt"

  # Client configuration
  cp -a -- "${CONFIGS_DIR}/${OLD_NAME}.conf" \
    "${BACKUP_DIR}/configs/"

  # Client keys
  for ext in priv pub psk; do
    cp -a -- "${KEYS_DIR}/${OLD_NAME}_${ext}" \
      "${BACKUP_DIR}/keys/"
  done

  # Server configuration
  cp -a -- "${SERVER_CONF}" \
    "${BACKUP_DIR}/server/"

  # Exported configuration
  if [[ "${EXPORT_PRESENT}" -eq 1 ]]; then
    cp -a -- "${EXPORT_DIR}/${OLD_NAME}.conf" \
      "${BACKUP_DIR}/export/"
  fi

  # Pi-hole hosts file
  if [[ "${HOSTS_PRESENT}" -eq 1 ]]; then
    cp -a -- "${HOSTS_FILE}" \
      "${BACKUP_DIR}/pivpn/hosts.wireguard"
  fi

  # Backup metadata
  {
    printf 'old_name=%s\n' "${OLD_NAME}"
    printf 'new_name=%s\n' "${NEW_NAME}"
    printf 'client_state=%s\n' "${CLIENT_STATE}"
    printf 'export_present=%s\n' "${EXPORT_PRESENT}"
    printf 'hosts_present=%s\n' "${HOSTS_PRESENT}"
    printf 'created_at=%s\n' "$(date -Is)"
  } > "${BACKUP_DIR}/metadata.txt"

  echo "::: Backup created successfully."
  echo "::: Backup location: ${BACKUP_DIR}"
}

renameFile() {
  local source="$1"
  local target="$2"

  [[ -f "${source}" && ! -L "${source}" ]] \
    || die "::: Invalid source file: ${source}"

  [[ ! -e "${target}" && ! -L "${target}" ]] \
    || die "::: Target already exists: ${target}"

  # Register rename intent before modifying files
  RENAMED_FROM+=("${source}")
  RENAMED_TO+=("${target}")

  mv -T --no-clobber -- "${source}" "${target}"

  [[ ! -e "${source}" && ! -L "${source}" &&
     -f "${target}" && ! -L "${target}" ]] \
    || die "::: Failed to rename: ${source}"
}

renameClientFiles() {
  local ext

  echo "::: Renaming client files..."

  renameFile \
    "${CONFIGS_DIR}/${OLD_NAME}.conf" \
    "${CONFIGS_DIR}/${NEW_NAME}.conf"

  for ext in priv pub psk; do

    renameFile \
      "${KEYS_DIR}/${OLD_NAME}_${ext}" \
      "${KEYS_DIR}/${NEW_NAME}_${ext}"

  done

  if [[ "${EXPORT_PRESENT}" -eq 1 ]]; then

    renameFile \
      "${EXPORT_DIR}/${OLD_NAME}.conf" \
      "${EXPORT_DIR}/${NEW_NAME}.conf"

  fi

  echo "::: Client files renamed successfully."
}

updateClientRegistry() {
  local temp_file

  echo "::: Updating client registry..."

  temp_file="$(mktemp "${CLIENTS_TXT}.XXXXXX")"

  cp -a -- "${CLIENTS_TXT}" "${temp_file}"

  awk \
    -v old="${OLD_NAME}" \
    -v new="${NEW_NAME}" '
      $1 == old {
        sub(/^[^[:space:]]+/, new)
        count++
      }

      { print }

      END {
        if (count != 1)
          exit 1
      }
    ' "${CLIENTS_TXT}" > "${temp_file}" \
    || {
      rm -f -- "${temp_file}"
      die "::: Failed to update client registry."
    }

  mv -T -- "${temp_file}" "${CLIENTS_TXT}"

  echo "::: Client registry updated."
}

updateServerConfig() {
  local temp_file
  local prefix=""

  echo "::: Updating server configuration..."

  if [[ "${CLIENT_STATE}" == "disabled" ]]; then
    prefix="#[disabled] "
  fi

  temp_file="$(mktemp "${SERVER_CONF}.XXXXXX")"

  cp -a -- "${SERVER_CONF}" "${temp_file}"

  awk \
    -v old="${OLD_NAME}" \
    -v new="${NEW_NAME}" \
    -v prefix="${prefix}" '
      $0 == prefix "### begin " old " ###" {
        $0 = prefix "### begin " new " ###"
        begin_count++
      }

      $0 == prefix "### end " old " ###" {
        $0 = prefix "### end " new " ###"
        end_count++
      }

      { print }

      END {
        if (begin_count != 1 || end_count != 1)
          exit 1
      }
    ' "${SERVER_CONF}" > "${temp_file}" \
    || {
      rm -f -- "${temp_file}"
      die "::: Failed to update server configuration."
    }

  mv -T -- "${temp_file}" "${SERVER_CONF}"

  echo "::: Server configuration updated."
}

updateHostsFile() {
  local temp_file

  if [[ "${HOSTS_PRESENT}" -ne 1 ]]; then
    return 0
  fi

  echo "::: Updating Pi-hole hosts file..."

  temp_file="$(mktemp "${HOSTS_FILE}.XXXXXX")"

  cp -a -- "${HOSTS_FILE}" "${temp_file}"

  awk \
    -v old="${OLD_NAME}.pivpn" \
    -v new="${NEW_NAME}.pivpn" '
      $2 == old {
        $2 = new
        count++
      }

      { print }

      END {
        if (count < 1)
          exit 1
      }
    ' "${HOSTS_FILE}" > "${temp_file}" \
    || {
      rm -f -- "${temp_file}"
      die "::: Failed to update Pi-hole hosts file."
    }

  mv -T -- "${temp_file}" "${HOSTS_FILE}"

  echo "::: Pi-hole hosts file updated."
}

rollback() {
  local index
  local failed=0

  echo "::: Rolling back changes..." >&2

# Restore renamed files in reverse order
  for ((index=${#RENAMED_FROM[@]}-1; index>=0; index--)); do

    local source="${RENAMED_FROM[index]}"
    local target="${RENAMED_TO[index]}"

    # Rename was registered but not performed
    if [[ -f "${source}" && ! -L "${source}" &&
          ! -e "${target}" && ! -L "${target}" ]]; then

      continue

    fi

    # Rename was performed successfully
    if [[ ! -e "${source}" && ! -L "${source}" &&
          -f "${target}" && ! -L "${target}" ]]; then

      if ! mv -T --no-clobber -- "${target}" "${source}"; then

        err "::: Failed to restore: ${source}"
        failed=1

      elif [[ ! -f "${source}" || -L "${source}" ||
              -e "${target}" || -L "${target}" ]]; then

        err "::: Restore verification failed: ${source}"
        failed=1

      fi

      continue

    fi

    # Unexpected filesystem state
    err "::: Rollback conflict: ${source} -> ${target}"
    failed=1

  done

  # Restore client registry
  cp -a -- \
    "${BACKUP_DIR}/configs/clients.txt" \
    "${CLIENTS_TXT}" || failed=1

  # Restore server configuration
  cp -a -- \
    "${BACKUP_DIR}/server/${WG_INTERFACE}.conf" \
    "${SERVER_CONF}" || failed=1

  # Restore Pi-hole hosts file
  if [[ "${HOSTS_PRESENT}" -eq 1 ]]; then

    cp -a -- \
      "${BACKUP_DIR}/pivpn/hosts.wireguard" \
      "${HOSTS_FILE}" || failed=1

  fi

  if [[ "${failed}" -eq 0 ]]; then

    echo "::: Rollback completed successfully." >&2

  else

    err "::: Rollback completed with errors."
    err "::: Manual recovery may be required."
    err "::: Backup location: ${BACKUP_DIR}"

  fi

  return "${failed}"
}

onExit() {
  local exit_code="$1"

  trap - EXIT
  trap '' INT TERM

  if [[ "${TRANSACTION_STARTED}" -eq 1 &&
        "${TRANSACTION_COMMITTED}" -eq 0 ]]; then

    set +e

    err "::: Transaction interrupted."

    if ! rollback; then
      exit_code=2
    elif [[ "${exit_code}" -eq 0 ]]; then
      exit_code=1
    fi

  fi

  exit "${exit_code}"
}

verifyRenamedFile() {
  local old_path="$1"
  local new_path="$2"
  local backup_path="$3"

  [[ ! -e "${old_path}" && ! -L "${old_path}" ]] \
    || die "::: Old file still exists: ${old_path}"

  [[ -f "${new_path}" && ! -L "${new_path}" ]] \
    || die "::: Renamed file not found: ${new_path}"

  cmp -s -- "${new_path}" "${backup_path}" \
    || die "::: File content mismatch: ${new_path}"

  [[ "$(stat -c '%a:%u:%g' -- "${new_path}")" == \
     "$(stat -c '%a:%u:%g' -- "${backup_path}")" ]] \
    || die "::: File permissions or ownership mismatch: ${new_path}"
}

verifyRename() {
  local ext
  local prefix=""
  local registry_count

  echo "::: Verifying rename operation..."

  # Verify client configuration
  verifyRenamedFile \
    "${CONFIGS_DIR}/${OLD_NAME}.conf" \
    "${CONFIGS_DIR}/${NEW_NAME}.conf" \
    "${BACKUP_DIR}/configs/${OLD_NAME}.conf"

  # Verify client keys
  for ext in priv pub psk; do

    verifyRenamedFile \
      "${KEYS_DIR}/${OLD_NAME}_${ext}" \
      "${KEYS_DIR}/${NEW_NAME}_${ext}" \
      "${BACKUP_DIR}/keys/${OLD_NAME}_${ext}"

  done

  # Verify exported configuration
  if [[ "${EXPORT_PRESENT}" -eq 1 ]]; then

    verifyRenamedFile \
      "${EXPORT_DIR}/${OLD_NAME}.conf" \
      "${EXPORT_DIR}/${NEW_NAME}.conf" \
      "${BACKUP_DIR}/export/${OLD_NAME}.conf"

  fi

  # Verify client registry
  if clientExists "${OLD_NAME}"; then
    die "::: Old client name still exists in registry."
  fi

  registry_count="$(awk -v name="${NEW_NAME}" '
    $1 == name { count++ }
    END { print count+0 }
  ' "${CLIENTS_TXT}")"

  [[ "${registry_count}" -eq 1 ]] \
    || die "::: Invalid new client registry entry."

  # Verify registry against expected content
  awk -v old="${OLD_NAME}" -v new="${NEW_NAME}" '
    $1 == old {
      sub(/^[^[:space:]]+/, new)
    }
    { print }
  ' "${BACKUP_DIR}/configs/clients.txt" \
    | cmp -s - "${CLIENTS_TXT}" \
    || die "::: Unexpected changes in client registry."

  # Verify server configuration
  if [[ "${CLIENT_STATE}" == "disabled" ]]; then
    prefix="#[disabled] "
  fi

  awk \
    -v old="${OLD_NAME}" \
    -v new="${NEW_NAME}" \
    -v prefix="${prefix}" '
      $0 == prefix "### begin " old " ###" {
        $0 = prefix "### begin " new " ###"
      }

      $0 == prefix "### end " old " ###" {
        $0 = prefix "### end " new " ###"
      }

      { print }
    ' "${BACKUP_DIR}/server/${WG_INTERFACE}.conf" \
      | cmp -s - "${SERVER_CONF}" \
      || die "::: Unexpected changes in server configuration."

  # Verify Pi-hole hosts file
  if [[ "${HOSTS_PRESENT}" -eq 1 ]]; then

    awk \
      -v old="${OLD_NAME}.pivpn" \
      -v new="${NEW_NAME}.pivpn" '
        $2 == old { $2 = new }
        { print }
      ' "${BACKUP_DIR}/pivpn/hosts.wireguard" \
        | cmp -s - "${HOSTS_FILE}" \
        || die "::: Unexpected changes in Pi-hole hosts file."

  fi

  echo "::: Client configuration verified."
  echo "::: Client keys verified."
  echo "::: Client registry verified."
  echo "::: Server configuration verified."
  echo "::: Rename verification completed successfully."
}

### Script

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  helpFunc
  exit 0
fi

[[ "${EUID}" -eq 0 ]] \
  || die "::: Please run as root."

[[ -s "${CLIENTS_TXT}" ]] \
  || die "::: Client registry is missing or empty."

case "$#" in
  0)
    selectClient
    read -r -p "::: Enter new client name: " NEW_NAME
    ;;
  2)
    OLD_NAME="$1"
    NEW_NAME="$2"
    ;;
  *)
    helpFunc
    exit 1
    ;;
esac

checkName "${OLD_NAME}"
checkName "${NEW_NAME}"

clientExists "${OLD_NAME}" \
  || die "::: Client '${OLD_NAME}' does not exist."

[[ "${OLD_NAME}" != "${NEW_NAME}" ]] \
  || die "::: Old and new names are identical."

if clientExists "${NEW_NAME}"; then
  die "::: Client '${NEW_NAME}' already exists."
fi

preFlightChecks
read -r -p "::: Rename '${OLD_NAME}' to '${NEW_NAME}'? [y/N]: " CONFIRM

if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
  echo "::: Operation cancelled."
  exit 0
fi

### Backup

### Transaction

trap 'onExit "$?"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Revalidate after user confirmation
preFlightChecks

# Create backup before modifying client files
createBackup

TRANSACTION_STARTED=1

renameClientFiles
updateClientRegistry
updateServerConfig
updateHostsFile

verifyRename

TRANSACTION_COMMITTED=1

# Reload Pi-hole DNS records after successful rename
if [[ "${HOSTS_PRESENT}" -eq 1 &&
      "${HOSTS_FILE}" == "/etc/pivpn/hosts.wireguard" ]]; then

  if pgrep -x pihole-FTL > /dev/null; then
    if killall -SIGHUP pihole-FTL; then
      echo "::: Pi-hole DNS records reloaded."
    else
      err "::: Warning: Failed to reload Pi-hole DNS records."
    fi
  fi

fi

### Result

echo ":::"
echo "::: Client renamed successfully."
echo "::: Old name: ${OLD_NAME}"
echo "::: New name: ${NEW_NAME}"
echo "::: Client state: ${CLIENT_STATE}"
echo "::: Backup location: ${BACKUP_DIR}"
echo "::: WireGuard restart is not required."