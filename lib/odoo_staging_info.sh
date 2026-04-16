#!/usr/bin/env bash
# odoo_staging_info.sh — Remote info gathering for "arpol odoo staging"
# Executed on the target server via SSH (bash -s).
# Outputs KEY=VALUE pairs — no colors, no decoration.
# Args: $1 = service/container name

set -uo pipefail

SERVICE_NAME="${1:-odoo}"

# ── Docker command ─────────────────────────────────────────────────────────────
DOCKER_CMD="docker"
DOCKER_NEEDS_SUDO=0
if ! docker ps >/dev/null 2>&1; then
  if sudo -n docker ps >/dev/null 2>&1; then
    DOCKER_CMD="sudo docker"
    DOCKER_NEEDS_SUDO=1
  else
    echo "ERROR=Cannot run docker on remote — add user to docker group or configure passwordless sudo"
    exit 1
  fi
fi
echo "DOCKER_NEEDS_SUDO=$DOCKER_NEEDS_SUDO"

# ── Find container ─────────────────────────────────────────────────────────────
CONTAINER=$($DOCKER_CMD ps --filter "name=^${SERVICE_NAME}$" --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$($DOCKER_CMD ps --filter "name=${SERVICE_NAME}" --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$($DOCKER_CMD ps -a --filter "name=${SERVICE_NAME}" --format '{{.Names}}' 2>/dev/null | head -1)

if [[ -z "$CONTAINER" ]]; then
  echo "ERROR=No container found matching '${SERVICE_NAME}'"
  exit 1
fi

echo "CONTAINER=$CONTAINER"

# ── Image ─────────────────────────────────────────────────────────────────────
IMAGE=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.Config.Image}}' 2>/dev/null || echo "")
IMAGE_ID=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.Image}}' 2>/dev/null || echo "")
STATUS=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo "stopped")
echo "IMAGE=$IMAGE"
echo "IMAGE_ID=$IMAGE_ID"
echo "CONTAINER_STATUS=$STATUS"

# ── Compose project ────────────────────────────────────────────────────────────
COMPOSE_PROJECT=$($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || echo "")
echo "COMPOSE_PROJECT=$COMPOSE_PROJECT"

# ── DB connection info (from env) ──────────────────────────────────────────────
_env() {
  $DOCKER_CMD inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | grep -E "^$1=" | head -1 | cut -d= -f2-
}
DB_HOST=$(_env HOST);     DB_HOST=${DB_HOST:-$(_env DB_HOST)};     DB_HOST=${DB_HOST:-"db"}
DB_PORT=$(_env PORT);     DB_PORT=${DB_PORT:-$(_env DB_PORT)};     DB_PORT=${DB_PORT:-"5432"}
DB_USER=$(_env USER);     DB_USER=${DB_USER:-$(_env DB_USER)};     DB_USER=${DB_USER:-"odoo"}
DB_PASS=$(_env PASSWORD); DB_PASS=${DB_PASS:-$(_env DB_PASSWORD)}
DB_NAME=$(_env DB);       DB_NAME=${DB_NAME:-$(_env DB_NAME)}

# Try odoo.conf for DB name (often "False" in multi-db setups)
if [[ -z "$DB_NAME" || "$DB_NAME" == "False" ]] && [[ "$STATUS" == "running" ]]; then
  DB_NAME=$($DOCKER_CMD exec "$CONTAINER" \
    grep "^db_name" /etc/odoo/odoo.conf 2>/dev/null \
    | head -1 | cut -d= -f2 | tr -d ' ' || true)
  [[ "$DB_NAME" == "False" ]] && DB_NAME=""
fi

echo "DB_HOST=$DB_HOST"
echo "DB_PORT=$DB_PORT"
echo "DB_USER=$DB_USER"
echo "DB_NAME=$DB_NAME"
# Base64-encode password to safely transport special characters
printf 'DB_PASS_B64=%s\n' "$(printf '%s' "${DB_PASS:-}" | base64 -w0 2>/dev/null || printf '%s' "${DB_PASS:-}" | base64)"

# ── PostgreSQL container ───────────────────────────────────────────────────────
PG_CONTAINER=""
if [[ -n "$COMPOSE_PROJECT" ]]; then
  PG_CONTAINER=$($DOCKER_CMD ps -a \
    --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" \
    --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | grep -iE "postgres|pg:" | head -1 | awk '{print $1}')
fi
[[ -z "$PG_CONTAINER" ]] && \
  PG_CONTAINER=$($DOCKER_CMD ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | grep -iE "postgres|pg:" | head -1 | awk '{print $1}')

PG_IMAGE=$($DOCKER_CMD inspect "$PG_CONTAINER" --format '{{.Config.Image}}' 2>/dev/null || echo "postgres:15")
echo "PG_CONTAINER=$PG_CONTAINER"
echo "PG_IMAGE=$PG_IMAGE"

# ── Addon repositories (bind mounts with git repos) ───────────────────────────
REPO_IDX=0

while IFS='|' read -r src dest; do
  [[ -z "$src" || -z "$dest" ]] && continue
  [[ -d "$src" ]] || continue

  while IFS= read -r gitdir; do
    repo_dir="$(dirname "$gitdir")"
    remote=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || true)
    [[ -z "$remote" ]] && continue

    branch=$(git -C "$repo_dir" branch --show-current 2>/dev/null \
             || git -C "$repo_dir" rev-parse --abbrev-ref HEAD 2>/dev/null \
             || echo "")
    repo_name=$(basename "$repo_dir")

    # Calculate the mount destination for this specific repo
    if [[ "$src" == "$repo_dir" ]]; then
      repo_dest="$dest"
    else
      rel="${repo_dir#${src}/}"
      repo_dest="${dest%/}/${rel}"
    fi

    commit=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null || echo "")
    echo "REPO_${REPO_IDX}_REMOTE=$remote"
    echo "REPO_${REPO_IDX}_BRANCH=$branch"
    echo "REPO_${REPO_IDX}_COMMIT=$commit"
    echo "REPO_${REPO_IDX}_NAME=$repo_name"
    echo "REPO_${REPO_IDX}_DEST=$repo_dest"
    REPO_IDX=$((REPO_IDX + 1))
  done < <(find "$src" -maxdepth 3 -name ".git" -type d 2>/dev/null)

done < <($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}{{end}}' \
  2>/dev/null)

echo "REPO_COUNT=$REPO_IDX"

# ── Addons path from odoo.conf (to reconstruct it in staging) ─────────────────
if [[ "$STATUS" == "running" ]]; then
  ADDONS_PATH=$($DOCKER_CMD exec "$CONTAINER" \
    grep "^addons_path" /etc/odoo/odoo.conf 2>/dev/null \
    | head -1 | cut -d= -f2 | tr -d ' ' || true)
  echo "ADDONS_PATH=${ADDONS_PATH:-}"
fi
