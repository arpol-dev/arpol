#!/usr/bin/env bash
# odoo_staging_info.sh — Remote info gathering for "arpol odoo staging"
# Executed on the target server via SSH (bash -s).
# Outputs KEY=VALUE pairs — no colors, no decoration.
# Args: [<service-name>] [--debug]
#   - service vide ou absent → tente 'odoo' puis auto-détection.
#   - --debug active set -x sur le distant (trace écrite sur stderr).

set -uo pipefail

DEBUG=0
SERVICE_NAME=""
SERVICE_EXPLICIT=0
for arg in "$@"; do
  case "$arg" in
    --debug) DEBUG=1 ;;
    "")      ;;
    *)
      if [[ -z "$SERVICE_NAME" ]]; then
        SERVICE_NAME="$arg"
        SERVICE_EXPLICIT=1
      fi
      ;;
  esac
done

if (( DEBUG )); then
  PS4='+ DEBUG[remote]  '
  set -x
fi

if [[ -z "$SERVICE_NAME" ]]; then
  SERVICE_NAME="odoo"
fi

# ── compose (myc-manage) handles sudo/rootless automatically ──────────────────
if ! command -v compose >/dev/null 2>&1; then
  echo "ERROR=compose (myc-manage) not found on remote server"
  exit 1
fi

# ── Find container via Docker compose labels ───────────────────────────────────
CONTAINER=$(docker ps \
  --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
  --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$(docker ps --filter "name=${SERVICE_NAME}" \
    --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$(docker ps -a \
    --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
    --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$(docker ps -a --filter "name=${SERVICE_NAME}" \
    --format '{{.Names}}' 2>/dev/null | head -1)

if [[ -z "$CONTAINER" && "$SERVICE_EXPLICIT" -eq 0 ]]; then
  # Auto-détection : services Docker dont l'image contient "odoo" (case-insensitive)
  # Utilise docker inspect pour lire les labels (le {{index .Labels}} de docker ps
  # ne fonctionne pas sur les versions plus anciennes — Labels y est une string).
  CANDIDATES=$(docker ps -q 2>/dev/null | while read -r cid; do
    img=$(docker inspect "$cid" --format '{{.Config.Image}}' 2>/dev/null)
    if echo "$img" | grep -qi 'odoo'; then
      docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null
    fi
  done | grep -v '^$' | sort -u)
  COUNT=$(printf '%s\n' "$CANDIDATES" | grep -c '^.\+$' || true)

  if [[ "$COUNT" -eq 1 ]]; then
    SERVICE_NAME="$CANDIDATES"
    echo "AUTO_DETECTED_SERVICE=$SERVICE_NAME"
    CONTAINER=$(docker ps \
      --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
      --format '{{.Names}}' 2>/dev/null | head -1)
  elif [[ "$COUNT" -gt 1 ]]; then
    echo "MULTIPLE_CANDIDATES=$(printf '%s' "$CANDIDATES" | tr '\n' ',' | sed 's/,$//')"
    exit 0
  fi
fi

if [[ -z "$CONTAINER" ]]; then
  if [[ "$SERVICE_EXPLICIT" -eq 1 ]]; then
    echo "ERROR=No container found for service '${SERVICE_NAME}'"
  else
    echo "ERROR=No Odoo container found on this server"
  fi
  exit 1
fi

echo "CONTAINER=$CONTAINER"
# Toujours informer le client du service utilisé quand il n'était pas explicite,
# même si le container a été trouvé via le nom par défaut "odoo" (pas via le scan).
if [[ "$SERVICE_EXPLICIT" -eq 0 ]]; then
  echo "AUTO_DETECTED_SERVICE=$SERVICE_NAME"
fi

# ── Image and status ───────────────────────────────────────────────────────────
IMAGE=$(docker inspect "$CONTAINER" --format '{{.Config.Image}}' 2>/dev/null || echo "")
IMAGE_ID=$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null || echo "")
# Hash agrégé des layers (RootFS) : stable à travers `docker save`/`load`,
# contrairement à .Id qui est recalculé localement après load.
LAYERS_HASH=$(docker image inspect "$IMAGE" \
  --format '{{range .RootFS.Layers}}{{.}}{{"\n"}}{{end}}' 2>/dev/null \
  | md5sum | cut -d' ' -f1)
STATUS=$(docker inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo "stopped")
echo "IMAGE=$IMAGE"
echo "IMAGE_ID=$IMAGE_ID"
echo "LAYERS_HASH=$LAYERS_HASH"
echo "CONTAINER_STATUS=$STATUS"

# ── Compose project ────────────────────────────────────────────────────────────
COMPOSE_PROJECT=$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || echo "")
echo "COMPOSE_PROJECT=$COMPOSE_PROJECT"

# ── DB name ────────────────────────────────────────────────────────────────────
_env() {
  docker inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
    | grep -E "^$1=" | head -1 | cut -d= -f2-
}
DB_NAME=$(_env DB);  DB_NAME=${DB_NAME:-$(_env DB_NAME)}

# Lit odoo.conf via docker exec -u 0 cat. Le chemin varie :
# /etc/odoo/odoo.conf (image standard) ou /opt/odoo/auto/odoo.conf (Doodba).
# Le `-u 0` est crucial : sans, certaines images retournent un message d'erreur
# de l'entrypoint au lieu d'exécuter la commande.
ODOO_CONF=""
CONF_PATH=$(docker inspect "$CONTAINER" \
  --format '{{range .Args}}{{println .}}{{end}}' 2>/dev/null \
  | grep -- '--config=' \
  | head -1 | sed -E 's/^--config=//')

for candidate in "$CONF_PATH" /opt/odoo/auto/odoo.conf /etc/odoo/odoo.conf; do
  [[ -z "$candidate" ]] && continue
  raw=$(docker exec -u 0 "$CONTAINER" cat "$candidate" 2>/dev/null || echo "")
  # Vérifie que c'est bien un fichier de config (commence par [options] ou contient des '=' valides)
  if echo "$raw" | head -3 | grep -qE '^\[options\]|^[a-z_]+\s*='; then
    ODOO_CONF="$raw"
    break
  fi
done

if [[ -z "$DB_NAME" || "$DB_NAME" == "False" ]] && [[ -n "$ODOO_CONF" ]]; then
  DB_NAME=$(echo "$ODOO_CONF" | grep "^db_name" | head -1 | cut -d= -f2 | tr -d ' ' || true)
  [[ "$DB_NAME" == "False" ]] && DB_NAME=""
fi

# Fallback: query PostgreSQL via direct docker exec on the PG container
if [[ -z "$DB_NAME" ]]; then
  DB_USER=$(_env USER); DB_USER=${DB_USER:-$(_env DB_USER)}; DB_USER=${DB_USER:-odoo}
  PG_CONTAINER=""
  if [[ -n "$COMPOSE_PROJECT" ]]; then
    PG_CONTAINER=$(docker ps -a \
      --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" \
      --format '{{.Names}} {{.Image}}' 2>/dev/null \
      | grep -iE "postgres|pg:" | head -1 | awk '{print $1}')
  fi
  if [[ -n "$PG_CONTAINER" ]]; then
    # -u postgres pour forcer l'utilisateur postgres dans le conteneur
    raw=$(docker exec -u postgres "$PG_CONTAINER" \
      psql -U "${DB_USER}" -lt 2>/dev/null)
    DB_NAME=$(echo "$raw" \
      | awk -F'|' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1); print $1}' \
      | grep -vE '^(postgres|template[01]?|)$' \
      | grep -E '^[A-Za-z0-9._-]+$' \
      | head -1)
  fi
fi

# Dernier recours : extraire depuis le compose.yml référencé par les labels
if [[ -z "$DB_NAME" ]]; then
  COMPOSE_CFG=$(docker inspect "$CONTAINER" \
    --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null || echo "")
  if [[ -n "$COMPOSE_CFG" && -f "$COMPOSE_CFG" ]]; then
    # Cherche db_name = ... dans le yaml (souvent sous odoo > options ou similaire)
    raw=$(grep -E "^[[:space:]]*db_name[[:space:]]*[:=]" "$COMPOSE_CFG" 2>/dev/null \
      | head -1 | sed -E 's/.*[:=][[:space:]]*//; s/["'"'"']//g; s/[[:space:]]+$//')
    if [[ "$raw" =~ ^[A-Za-z0-9._-]+$ ]]; then
      DB_NAME="$raw"
    fi
  fi
fi

# Avant-dernier : dériver du domain (label compose project ou hostname)
if [[ -z "$DB_NAME" ]]; then
  COMPOSE_CFG=${COMPOSE_CFG:-$(docker inspect "$CONTAINER" \
    --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null)}
  if [[ -n "$COMPOSE_CFG" && -f "$COMPOSE_CFG" ]]; then
    raw=$(grep -E "^[[:space:]]*domain[[:space:]]*[:=]" "$COMPOSE_CFG" 2>/dev/null \
      | head -1 | sed -E 's/.*[:=][[:space:]]*//; s/["'"'"']//g; s/[[:space:]]+$//')
    if [[ "$raw" =~ ^[A-Za-z0-9._-]+$ ]]; then
      DB_NAME="$raw"
    fi
  fi
fi

# Validation finale : doit ressembler à un nom de DB Postgres
if [[ -n "$DB_NAME" && ! "$DB_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
  DB_NAME=""
fi
echo "DB_NAME=$DB_NAME"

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

    if [[ "$src" == "$repo_dir" ]]; then
      repo_dest="$dest"
    else
      rel="${repo_dir#${src}/}"
      repo_dest="${dest%/}/${rel}"
    fi

    commit=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null || echo "")
    upstream=$(git -C "$repo_dir" remote get-url upstream 2>/dev/null || echo "")
    echo "REPO_${REPO_IDX}_REMOTE=$remote"
    echo "REPO_${REPO_IDX}_BRANCH=$branch"
    echo "REPO_${REPO_IDX}_COMMIT=$commit"
    echo "REPO_${REPO_IDX}_NAME=$repo_name"
    echo "REPO_${REPO_IDX}_DEST=$repo_dest"
    echo "REPO_${REPO_IDX}_UPSTREAM=$upstream"
    REPO_IDX=$((REPO_IDX + 1))
  done < <(find "$src" -maxdepth 3 -name ".git" -type d 2>/dev/null)

done < <(docker inspect "$CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}{{end}}' \
  2>/dev/null)

echo "REPO_COUNT=$REPO_IDX"

# ── Addons path : priorité au CLI args du container, sinon odoo.conf ──────────
ADDONS_PATH=""

# Tentative 1 : extraire --addons-path=... depuis les Args du container (Doodba style)
# Chaque élément de .Args est sur sa propre ligne ; --addons-path=... est un seul Arg.
ADDONS_PATH=$(docker inspect "$CONTAINER" \
  --format '{{range .Args}}{{println .}}{{end}}' 2>/dev/null \
  | grep -- '--addons-path=' \
  | head -1 \
  | sed -E 's/^--addons-path=//' \
  | tr -d ' ')

# Tentative 2 : depuis odoo.conf (déjà récupéré plus haut via docker cp)
if [[ -z "$ADDONS_PATH" && -n "$ODOO_CONF" ]]; then
  ADDONS_PATH=$(echo "$ODOO_CONF" \
    | grep "^addons_path" \
    | head -1 | cut -d= -f2 | tr -d ' ' || true)
fi

# Validation : doit être une liste de chemins absolus séparés par des virgules
if [[ -n "$ADDONS_PATH" && ! "$ADDONS_PATH" =~ ^/[A-Za-z0-9._/,-]+$ ]]; then
  ADDONS_PATH=""
fi
echo "ADDONS_PATH=${ADDONS_PATH:-}"
