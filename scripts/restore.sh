#!/usr/bin/env bash
# =============================================================================
# restore.sh — Safe SQLite WAL Rollback & Restore Procedure for n8n
# =============================================================================
# Restores an archive produced by `scripts/backup.sh`:
#   1. Validates archive integrity (SHA-256 + SQLite PRAGMA integrity_check).
#   2. Stops n8n-mcp, n8n-runners, and n8n to ensure zero open SQLite writers.
#   3. Takes an automatic pre-restore safety snapshot of the current database.
#   4. Removes stale `-wal` and `-shm` sidecar files (critical to prevent
#      corruption when replacing a WAL-mode SQLite database).
#   5. Restores `database.sqlite` and `binaryData/` with node:node (1000:1000)
#      ownership and strict permissions, then restarts the stack and waits for
#      `/healthz` verification.
# =============================================================================

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

COMPOSE_FILE="${REPO_ROOT}/docker-compose.yml"
ARCHIVE_PATH=""
DRY_RUN="false"
ASSUME_YES="false"
HEALTH_TIMEOUT_SECONDS="${HEALTH_TIMEOUT_SECONDS:-90}"

usage() {
  cat <<'EOF'
Usage: scripts/restore.sh --archive PATH [OPTIONS]

Restore an n8n backup archive created by scripts/backup.sh.

Required:
  --archive PATH        Path to n8n-backup-*.tar.gz archive

Options:
  --compose-file PATH   Path to docker-compose.yml (default: ./docker-compose.yml)
  --dry-run             Validate archive & checksum only; make no runtime changes
  --yes                 Skip interactive confirmation prompt
  -h, --help            Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --archive)
      [ "$#" -ge 2 ] || { echo "ERROR: --archive requires a value" >&2; exit 1; }
      ARCHIVE_PATH="$2"
      shift 2
      ;;
    --compose-file)
      [ "$#" -ge 2 ] || { echo "ERROR: --compose-file requires a value" >&2; exit 1; }
      COMPOSE_FILE="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --yes)
      ASSUME_YES="true"
      shift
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

if [ -z "${ARCHIVE_PATH}" ]; then
  echo "ERROR: --archive PATH is required." >&2
  usage >&2
  exit 1
fi

if [ ! -f "${ARCHIVE_PATH}" ]; then
  echo "ERROR: Archive not found: ${ARCHIVE_PATH}" >&2
  exit 1
fi

if [ ! -f "${COMPOSE_FILE}" ]; then
  echo "ERROR: Compose file not found: ${COMPOSE_FILE}" >&2
  exit 1
fi

verify_sha256() {
  local checksum_file="$1"
  local checksum_dir
  checksum_dir="$(cd "$(dirname "${checksum_file}")" && pwd)"
  local checksum_base
  checksum_base="$(basename "${checksum_file}")"

  if command -v sha256sum >/dev/null 2>&1; then
    (cd "${checksum_dir}" && sha256sum -c "${checksum_base}")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "${checksum_dir}" && shasum -a 256 -c "${checksum_base}")
  else
    echo "ERROR: Neither sha256sum nor shasum is installed." >&2
    return 1
  fi
}

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

echo "[1/6] Validating backup archive..."
if [ -f "${ARCHIVE_PATH}.sha256" ]; then
  verify_sha256 "${ARCHIVE_PATH}.sha256"
else
  echo "WARNING: No .sha256 file found next to archive; proceeding with structural checks." >&2
fi

tar -xzf "${ARCHIVE_PATH}" -C "${STAGING_DIR}"

if [ ! -f "${STAGING_DIR}/database.sqlite" ]; then
  echo "ERROR: Archive does not contain database.sqlite." >&2
  exit 1
fi

if command -v sqlite3 >/dev/null 2>&1; then
  INTEGRITY="$(sqlite3 "${STAGING_DIR}/database.sqlite" "PRAGMA integrity_check;")"
  if [ "${INTEGRITY}" != "ok" ]; then
    echo "ERROR: Restored SQLite archive failed integrity check: ${INTEGRITY}" >&2
    exit 1
  fi
  echo "  Host sqlite3 integrity check: ok"
fi

if [ "${DRY_RUN}" = "true" ]; then
  echo ""
  echo "Dry-run passed. Archive is valid and ready to restore:"
  echo "  Archive        : ${ARCHIVE_PATH}"
  echo "  Compose file   : ${COMPOSE_FILE}"
  echo "  Contains DB    : yes ($(wc -c < "${STAGING_DIR}/database.sqlite" | tr -d ' ') bytes)"
  if [ -d "${STAGING_DIR}/binaryData" ]; then
    echo "  Contains files : yes (binaryData/)"
  fi
  echo "No containers or volumes were modified."
  exit 0
fi

command -v docker >/dev/null 2>&1 || {
  echo "ERROR: docker CLI is required." >&2
  exit 1
}

if [ "${ASSUME_YES}" != "true" ]; then
  echo ""
  echo "WARNING: This will stop n8n, n8n-runners, and n8n-mcp, replace database.sqlite"
  echo "         and binaryData/ inside the n8n_data volume, and restart the stack."
  printf "Type 'RESTORE' to continue: "
  read -r CONFIRM
  if [ "${CONFIRM}" != "RESTORE" ]; then
    echo "Restore aborted by operator."
    exit 1
  fi
fi

COMPOSE_CMD=(docker compose -f "${COMPOSE_FILE}")
ROLLBACK_TS="$(date -u +%Y%m%d-%H%M%SZ)"

echo "[2/6] Stopping n8n-mcp, n8n-runners, and n8n cleanly..."
"${COMPOSE_CMD[@]}" stop n8n-mcp n8n-runners n8n

echo "[3/6] Verifying SQLite integrity inside n8n image and taking pre-restore safety snapshot..."
"${COMPOSE_CMD[@]}" run --rm --no-deps --user root \
  -v "${STAGING_DIR}:/restore-src:ro" \
  --entrypoint sh n8n -c '
    set -eu
    ROLLBACK_TS="$1"
    CHECK="$(sqlite3 /restore-src/database.sqlite "PRAGMA integrity_check;")"
    if [ "${CHECK}" != "ok" ]; then
      echo "ERROR: Archive DB integrity check failed: ${CHECK}" >&2
      exit 1
    fi
    if [ -f /home/node/.n8n/database.sqlite ]; then
      mkdir -p /home/node/.n8n/pre-restore-snapshots
      SNAPSHOT_FILE="/home/node/.n8n/pre-restore-snapshots/database-${ROLLBACK_TS}.sqlite"
      sqlite3 /home/node/.n8n/database.sqlite ".timeout 10000" ".backup '\''${SNAPSHOT_FILE}'\''"
      echo "  Saved pre-restore snapshot inside volume: ${SNAPSHOT_FILE}"
    fi
  ' _ "${ROLLBACK_TS}"

echo "[4/6] Clearing stale WAL/SHM files and restoring database.sqlite + binaryData..."
"${COMPOSE_CMD[@]}" run --rm --no-deps --user root \
  -v "${STAGING_DIR}:/restore-src:ro" \
  --entrypoint sh n8n -c '
    set -eu
    # CRITICAL: Never leave stale WAL/SHM sidecar files next to a restored DB
    rm -f /home/node/.n8n/database.sqlite-wal /home/node/.n8n/database.sqlite-shm
    cp /restore-src/database.sqlite /home/node/.n8n/database.sqlite
    chmod 0600 /home/node/.n8n/database.sqlite
    if [ -d /restore-src/binaryData ]; then
      rm -rf /home/node/.n8n/binaryData
      mkdir -p /home/node/.n8n/binaryData
      cp -a /restore-src/binaryData/. /home/node/.n8n/binaryData/
    fi
    chown -R node:node /home/node/.n8n/database.sqlite /home/node/.n8n/binaryData /home/node/.n8n/pre-restore-snapshots 2>/dev/null || \
      chown -R 1000:1000 /home/node/.n8n/database.sqlite /home/node/.n8n/binaryData
    FINAL_CHECK="$(sqlite3 /home/node/.n8n/database.sqlite "PRAGMA integrity_check;")"
    if [ "${FINAL_CHECK}" != "ok" ]; then
      echo "ERROR: Post-copy integrity check failed: ${FINAL_CHECK}" >&2
      exit 1
    fi
  '

echo "[5/6] Starting n8n and waiting for /healthz..."
"${COMPOSE_CMD[@]}" up -d n8n

N8N_CID="$("${COMPOSE_CMD[@]}" ps -q n8n)"
ELAPSED=0
STATUS="starting"
while [ "${ELAPSED}" -lt "${HEALTH_TIMEOUT_SECONDS}" ]; do
  STATUS="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${N8N_CID}" 2>/dev/null || echo "starting")"
  if [ "${STATUS}" = "healthy" ]; then
    echo "  n8n is healthy."
    break
  fi
  sleep 3
  ELAPSED=$((ELAPSED + 3))
done

if [ "${STATUS}" != "healthy" ]; then
  echo "ERROR: n8n did not report healthy within ${HEALTH_TIMEOUT_SECONDS}s (last status: ${STATUS:-unknown})." >&2
  echo "       Inspect logs with: docker compose logs --tail=100 n8n" >&2
  exit 1
fi

echo "[6/6] Starting n8n-runners and n8n-mcp..."
"${COMPOSE_CMD[@]}" up -d n8n-runners n8n-mcp

cat <<EOF

Restore completed successfully.
Important verification steps:
  1. Confirm N8N_ENCRYPTION_KEY in .env matches the key active when the backup
     was taken (otherwise encrypted credentials in the UI will fail to decrypt).
  2. Check service health: docker compose ps
  3. Inspect pre-restore safety snapshot inside the n8n_data volume under:
     /home/node/.n8n/pre-restore-snapshots/database-${ROLLBACK_TS}.sqlite
EOF
