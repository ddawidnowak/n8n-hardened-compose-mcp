#!/usr/bin/env bash
# =============================================================================
# backup.sh — Online WAL-Safe SQLite Backup & Retention Script for n8n
# =============================================================================
# Uses SQLite's online `.backup` API inside the running `n8n` container so
# backups are crash-consistent under WAL mode without stopping n8n.
#
# Security design:
#   - Intentionally excludes `.env` so backup archives never bundle
#     `N8N_ENCRYPTION_KEY` alongside the encrypted credentials database.
#     Store `N8N_ENCRYPTION_KEY` separately in your organization's secret vault.
# =============================================================================

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONTAINER_NAME="${N8N_CONTAINER_NAME:-n8n-core}"
BACKUP_DIR="${BACKUP_DIR:-${REPO_ROOT}/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"

usage() {
  cat <<'EOF'
Usage: scripts/backup.sh [OPTIONS]

Create an online, WAL-safe backup of the n8n SQLite database and filesystem
binary data with SHA-256 verification and automatic retention pruning.

Options:
  --backup-dir DIR     Target backup directory (default: ./backups)
  --container NAME     Running n8n container name (default: n8n-core)
  --retention-days N   Delete archives older than N days (default: 14)
  -h, --help           Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --backup-dir)
      [ "$#" -ge 2 ] || { echo "ERROR: --backup-dir requires a value" >&2; exit 1; }
      BACKUP_DIR="$2"
      shift 2
      ;;
    --container)
      [ "$#" -ge 2 ] || { echo "ERROR: --container requires a value" >&2; exit 1; }
      CONTAINER_NAME="$2"
      shift 2
      ;;
    --retention-days)
      [ "$#" -ge 2 ] || { echo "ERROR: --retention-days requires a value" >&2; exit 1; }
      RETENTION_DAYS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "${RETENTION_DAYS}" in
  ''|*[!0-9]*)
    echo "ERROR: --retention-days must be a non-negative integer (got '${RETENTION_DAYS}')." >&2
    exit 1
    ;;
esac

command -v docker >/dev/null 2>&1 || {
  echo "ERROR: docker CLI is required." >&2
  exit 1
}

if ! docker inspect -f '{{.State.Running}}' "${CONTAINER_NAME}" 2>/dev/null | grep -qx 'true'; then
  echo "ERROR: Container '${CONTAINER_NAME}' is not running." >&2
  echo "       Start the stack first or pass --container <name>." >&2
  exit 1
fi

mkdir -p "${BACKUP_DIR}"

TIMESTAMP="$(date -u +%Y%m%d-%H%M%SZ)"
ARCHIVE_NAME="n8n-backup-${TIMESTAMP}.tar.gz"
ARCHIVE_PATH="${BACKUP_DIR}/${ARCHIVE_NAME}"
CHECKSUM_PATH="${ARCHIVE_PATH}.sha256"
CONTAINER_TMP_DB="/tmp/n8n-backup-${TIMESTAMP}.sqlite"
STAGING_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "${STAGING_DIR}"
  docker exec "${CONTAINER_NAME}" rm -f "${CONTAINER_TMP_DB}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

sha256_file() {
  local target_file="$1"
  local target_dir
  local target_base
  target_dir="$(cd "$(dirname "${target_file}")" && pwd)"
  target_base="$(basename "${target_file}")"

  if command -v sha256sum >/dev/null 2>&1; then
    (cd "${target_dir}" && sha256sum "${target_base}")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "${target_dir}" && shasum -a 256 "${target_base}")
  else
    echo "ERROR: Neither sha256sum nor shasum is installed." >&2
    return 1
  fi
}

echo "[1/5] Running WAL-safe SQLite online .backup inside '${CONTAINER_NAME}'..."
docker exec "${CONTAINER_NAME}" sqlite3 /home/node/.n8n/database.sqlite \
  ".timeout 10000" \
  ".backup '${CONTAINER_TMP_DB}'"

echo "[2/5] Verifying SQLite snapshot integrity (PRAGMA integrity_check)..."
INTEGRITY_RESULT="$(docker exec "${CONTAINER_NAME}" sqlite3 "${CONTAINER_TMP_DB}" "PRAGMA integrity_check;")"
if [ "${INTEGRITY_RESULT}" != "ok" ]; then
  echo "ERROR: SQLite integrity check failed: ${INTEGRITY_RESULT}" >&2
  exit 1
fi

echo "[3/5] Staging database snapshot, binaryData, and non-secret stack metadata..."
docker cp "${CONTAINER_NAME}:${CONTAINER_TMP_DB}" "${STAGING_DIR}/database.sqlite"

if docker exec "${CONTAINER_NAME}" test -d /home/node/.n8n/binaryData; then
  docker cp "${CONTAINER_NAME}:/home/node/.n8n/binaryData" "${STAGING_DIR}/binaryData"
else
  mkdir -p "${STAGING_DIR}/binaryData"
fi

mkdir -p "${STAGING_DIR}/metadata"
for manifest in docker-compose.yml Caddyfile Dockerfile.n8n; do
  if [ -f "${REPO_ROOT}/${manifest}" ]; then
    cp "${REPO_ROOT}/${manifest}" "${STAGING_DIR}/metadata/${manifest}"
  fi
done
cat > "${STAGING_DIR}/metadata/backup-info.txt" <<EOF
created_utc=${TIMESTAMP}
container=${CONTAINER_NAME}
integrity_check=${INTEGRITY_RESULT}
note=N8N_ENCRYPTION_KEY is intentionally excluded; keep it in your secret vault.
EOF

echo "[4/5] Writing compressed archive and SHA-256 checksum..."
tar -C "${STAGING_DIR}" -czf "${ARCHIVE_PATH}" .
sha256_file "${ARCHIVE_PATH}" > "${CHECKSUM_PATH}"

echo "[5/5] Enforcing retention policy (${RETENTION_DAYS} days, always keeping latest archive)..."
if [ "${RETENTION_DAYS}" -gt 0 ]; then
  while IFS= read -r old_archive; do
    [ -n "${old_archive}" ] || continue
    if [ "${old_archive}" = "${ARCHIVE_PATH}" ]; then
      continue
    fi
    rm -f "${old_archive}" "${old_archive}.sha256"
    echo "  Pruned expired backup: $(basename "${old_archive}")"
  done < <(find "${BACKUP_DIR}" -maxdepth 1 -type f -name 'n8n-backup-*.tar.gz' -mtime "+${RETENTION_DAYS}")
fi

echo ""
echo "Backup completed successfully:"
echo "  Archive  : ${ARCHIVE_PATH}"
echo "  Checksum : ${CHECKSUM_PATH}"
