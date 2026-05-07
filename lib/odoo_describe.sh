#!/usr/bin/env bash
# odoo_describe.sh — Remote information gathering script for "arpol odoo describe"
# This script is executed on the target server via SSH (bash -s).
# Args: $1 = service/container name (empty/absent → auto-detect)

set -uo pipefail

SERVICE_NAME="${1:-}"
SERVICE_EXPLICIT=0
[[ -n "$SERVICE_NAME" ]] && SERVICE_EXPLICIT=1
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

# ── Formatting (hardcoded; output is consumed by the local terminal) ──────────
B='\033[1m'; D='\033[2m'; CY='\033[0;36m'; GR='\033[0;32m'
YL='\033[1;33m'; RD='\033[0;31m'; RS='\033[0m'

section() { echo ""; echo -e "${B}${CY}━━━  $*  ━━━${RS}"; echo ""; }
field()   { printf "  ${D}%-26s${RS} %s\n" "$1" "$2"; }
sub()     { printf "    ${D}%-22s${RS} %s\n" "$1" "$2"; }
ok()      { echo -e "  ${GR}✓${RS}  $*"; }
warn()    { echo -e "  ${YL}⚠${RS}  $*"; }
err()     { echo -e "  ${RD}✗${RS}  $*"; }
indent()  { sed 's/^/    /'; }
mask()    { echo "$1" | sed -E 's/(PASSWORD|SECRET|TOKEN|PASSWD|API_KEY|ENCRYPTION_KEY|ADMIN_PASSWD)=([^[:space:]]+)/\1=[REDACTED]/gi'; }

# Run CMD, capture stdout; on failure show stderr as a warning on fd2 and return "N/A"
_get() {
  local _f _out
  _f=$(mktemp 2>/dev/null) || _f="/tmp/arpol_get_$$"
  if _out=$("$@" 2>"$_f"); then
    rm -f "$_f"; printf '%s' "$_out"
  else
    local _e; _e=$(head -1 "$_f" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //;s/ $//')
    rm -f "$_f"
    [[ -n "$_e" ]] && echo -e "  ${YL}⚠${RS}  ${_e}" >&2
    printf 'N/A'
  fi
}

echo -e "${B}# arpol odoo describe${RS}"
echo    "# Host:      $(hostname -f 2>/dev/null || hostname)"
echo    "# Generated: $TIMESTAMP"

# ── compose (myc-manage) handles sudo/rootless automatically ─────────────────
if ! command -v compose >/dev/null 2>&1; then
  err "compose (myc-manage) not found on remote server"; exit 1
fi
DOCKER_CMD="docker"  # kept for docker inspect calls (mounts, env, labels, etc.)

# ── Service auto-detection (when not explicitly provided) ────────────────────
if [[ -z "$SERVICE_NAME" ]]; then SERVICE_NAME="odoo"; fi
_CONTAINER_TEST=$(docker ps \
  --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
  --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$_CONTAINER_TEST" ]] && _CONTAINER_TEST=$(docker ps --filter "name=${SERVICE_NAME}" \
  --format '{{.Names}}' 2>/dev/null | head -1)

if [[ -z "$_CONTAINER_TEST" && "$SERVICE_EXPLICIT" -eq 0 ]]; then
  # Liste les services dont l'image contient "odoo" (insensible à la casse).
  # docker inspect car {{index .Labels}} de docker ps est cassé en Docker < 24.
  CANDIDATES=$(docker ps -q 2>/dev/null | while read -r cid; do
    img=$(docker inspect "$cid" --format '{{.Config.Image}}' 2>/dev/null)
    if echo "$img" | grep -qi 'odoo'; then
      docker inspect "$cid" --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null
    fi
  done | grep -v '^$' | sort -u)
  COUNT=$(printf '%s\n' "$CANDIDATES" | grep -c '^.\+$' || true)
  if [[ "$COUNT" -eq 1 ]]; then
    SERVICE_NAME="$CANDIDATES"
    echo -e "  ${GR}✓${RS}  Service auto-détecté : ${B}${SERVICE_NAME}${RS}"
  elif [[ "$COUNT" -gt 1 ]]; then
    err "Plusieurs services Odoo détectés — précise --service parmi :"
    while IFS= read -r c; do echo "    • $c"; done <<< "$CANDIDATES"
    exit 1
  fi
fi

echo    "# Service:   $SERVICE_NAME"

# ════════════════════════════════════════════════════════════════════════════════
section "SERVER"
# ════════════════════════════════════════════════════════════════════════════════

if [[ -f /etc/os-release ]]; then
  # shellcheck source=/dev/null
  . /etc/os-release
  field "OS:" "${PRETTY_NAME:-Unknown}"
  field "OS codename:" "${VERSION_CODENAME:-${VERSION_ID:-?}}"
fi
field "Hostname:"     "$(hostname -f 2>/dev/null || hostname)"
field "Kernel:"       "$(uname -r)"
field "Architecture:" "$(uname -m)"

CPU_CORES=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo "?")
CPU_MODEL=$(grep "model name" /proc/cpuinfo 2>/dev/null | head -1 | cut -d: -f2 | xargs || echo "N/A")
field "CPU:"  "${CPU_CORES} cores — ${CPU_MODEL}"

RAM_TOTAL=$(awk '/MemTotal/    {printf "%.1f GB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo "N/A")
RAM_FREE=$(awk '/MemAvailable/ {printf "%.1f GB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo "N/A")
field "RAM:"    "${RAM_TOTAL} total, ${RAM_FREE} available"
field "Uptime:" "$(uptime -p 2>/dev/null || uptime | sed 's/^ *//')"

echo ""
echo "  Disk:"
df -h --output=target,size,used,avail,pcent 2>/dev/null \
  | grep -E "^(Filesystem|/|/var|/opt|/srv|/data|/home)" | head -8 | indent \
  || df -h 2>/dev/null | grep -vE "^(tmpfs|udev|overlay|shm|Filesystem)" | head -8 | indent

# ════════════════════════════════════════════════════════════════════════════════
section "DOCKER ENGINE"
# ════════════════════════════════════════════════════════════════════════════════

DOCKER_VER=$(_get $DOCKER_CMD version --format '{{.Server.Version}}')
DOCKER_STORAGE=$(_get $DOCKER_CMD info --format '{{.Driver}}')
DOCKER_ROOT=$(_get $DOCKER_CMD info --format '{{.DockerRootDir}}')

field "Version:"        "$DOCKER_VER"
field "Storage driver:" "$DOCKER_STORAGE"
field "Root dir:"       "$DOCKER_ROOT"

COMPOSE_VER="N/A"; COMPOSE_TYPE=""
if _cv=$($DOCKER_CMD compose version --short 2>/dev/null); then
  COMPOSE_VER="$_cv"; COMPOSE_TYPE="(plugin)"
elif _cv=$(docker-compose version --short 2>/dev/null); then
  COMPOSE_VER="$_cv"; COMPOSE_TYPE="(standalone)"
fi
field "Docker Compose:" "$COMPOSE_VER $COMPOSE_TYPE"

# ════════════════════════════════════════════════════════════════════════════════
section "ODOO CONTAINER [${SERVICE_NAME}]"
# ════════════════════════════════════════════════════════════════════════════════

CONTAINER=$(docker ps \
  --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
  --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$(docker ps --filter "name=${SERVICE_NAME}" \
    --format '{{.Names}}' 2>/dev/null | head -1)
if [[ -z "$CONTAINER" ]]; then
  warn "No running container for service '${SERVICE_NAME}' — checking stopped..."
  CONTAINER=$(docker ps -a \
    --filter "label=com.docker.compose.service=${SERVICE_NAME}" \
    --format '{{.Names}}' 2>/dev/null | head -1)
  [[ -z "$CONTAINER" ]] && \
    CONTAINER=$(docker ps -a --filter "name=${SERVICE_NAME}" \
      --format '{{.Names}}' 2>/dev/null | head -1)
  if [[ -z "$CONTAINER" ]]; then
    err "No container found (running or stopped) matching '${SERVICE_NAME}'"
    echo ""
    echo "  Running containers:"
    docker ps --format '  • {{.Names}} ({{.Image}}) — {{.Status}}' 2>/dev/null
    exit 0
  fi
  warn "Container is stopped: $CONTAINER"
fi

field "Container:" "$CONTAINER"

IMAGE=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.Config.Image}}')
IMAGE_ID=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.Image}}' | cut -c1-19)
STATUS=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.State.Status}}')
STARTED=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.State.StartedAt}}' | cut -c1-10)
RESTART=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.HostConfig.RestartPolicy.Name}}')

field "Image:"          "$IMAGE"
field "Image ID:"       "$IMAGE_ID"
field "Status:"         "$STATUS (since $STARTED)"
field "Restart policy:" "$RESTART"

# Image details
IMG_CREATED=$(_get $DOCKER_CMD image inspect "$IMAGE" --format '{{.Created}}' | cut -c1-10)
IMG_SIZE=$($DOCKER_CMD image inspect "$IMAGE" --format '{{.Size}}' \
           | awk '{printf "%.0f MB", $1/1048576}' || echo "N/A")
field "Image built:"    "$IMG_CREATED"
field "Image size:"     "$IMG_SIZE"

# Resource limits
MEM_LIMIT=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.HostConfig.Memory}}')
CPU_LIMIT=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.HostConfig.NanoCpus}}')
if [[ "${MEM_LIMIT:-0}" != "0" ]]; then
  field "Memory limit:" "$(echo "$MEM_LIMIT" | awk '{printf "%.0f MB", $1/1048576}')"
else
  field "Memory limit:" "none"
fi
if [[ "${CPU_LIMIT:-0}" != "0" ]]; then
  field "CPU limit:" "$(echo "$CPU_LIMIT" | awk '{printf "%.2f cores", $1/1000000000}')"
else
  field "CPU limit:" "none"
fi

# Ports
echo ""
echo "  Ports:"
PORTS=$($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range $p,$c := .NetworkSettings.Ports}}{{if $c}}    {{$p}} → {{(index $c 0).HostIp}}:{{(index $c 0).HostPort}}{{"\n"}}{{end}}{{end}}')
[[ -n "$PORTS" ]] && echo "$PORTS" || echo "    (none exposed)"

# Networks
echo ""
echo "  Networks:"
$DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range $net,$conf := .NetworkSettings.Networks}}    • {{$net}}  IP: {{$conf.IPAddress}}{{"\n"}}{{end}}' \
  || echo "    N/A"

# Volumes
echo ""
echo "  Mounts:"
$DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range .Mounts}}    • [{{.Type}}]  {{.Source}} → {{.Destination}}  ({{if .RW}}rw{{else}}ro{{end}}){{"\n"}}{{end}}' \
  || echo "    N/A"

# Entrypoint / Cmd
ENTRYPOINT=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{join .Config.Entrypoint " "}}')
CMD=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{join .Config.Cmd " "}}')
echo ""
field "Entrypoint:" "$ENTRYPOINT"
field "Command:"    "$CMD"

# Environment variables
echo ""
echo "  Environment variables:"
$DOCKER_CMD inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' \
  | while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      echo "    $(mask "$line")"
    done

# ════════════════════════════════════════════════════════════════════════════════
section "DOCKER COMPOSE PROJECT"
# ════════════════════════════════════════════════════════════════════════════════

COMPOSE_PROJECT=$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project"}}' || echo "")
COMPOSE_SERVICE=$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.service"}}' || echo "")
COMPOSE_WORK_DIR=$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' || echo "")
COMPOSE_CONFIG=$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' || echo "")

field "Project:"      "${COMPOSE_PROJECT:-N/A (not managed by Compose)}"
field "Service:"      "${COMPOSE_SERVICE:-N/A}"
field "Working dir:"  "${COMPOSE_WORK_DIR:-N/A}"
field "Config files:" "${COMPOSE_CONFIG:-N/A}"

# Try to display compose file
COMPOSE_FILE_FOUND=""
if [[ -n "$COMPOSE_CONFIG" ]] && [[ -f "$COMPOSE_CONFIG" ]]; then
  COMPOSE_FILE_FOUND="$COMPOSE_CONFIG"
elif [[ -n "$COMPOSE_WORK_DIR" ]]; then
  for fname in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
    [[ -f "$COMPOSE_WORK_DIR/$fname" ]] && { COMPOSE_FILE_FOUND="$COMPOSE_WORK_DIR/$fname"; break; }
  done
fi

if [[ -n "$COMPOSE_FILE_FOUND" ]]; then
  echo ""
  echo "  Content of ${COMPOSE_FILE_FOUND}:"
  cat "$COMPOSE_FILE_FOUND" | indent
fi

# All services in the same compose project
if [[ -n "$COMPOSE_PROJECT" ]]; then
  echo ""
  echo "  All containers in project '${COMPOSE_PROJECT}':"
  $DOCKER_CMD ps -a \
    --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" \
    --format '    • {{.Names}}  image: {{.Image}}  status: {{.Status}}'
fi

# ════════════════════════════════════════════════════════════════════════════════
section "ODOO CONFIGURATION (from container)"
# ════════════════════════════════════════════════════════════════════════════════

if [[ "$STATUS" == "running" ]]; then
  # Odoo version
  ODOO_VER=$($DOCKER_CMD exec "$CONTAINER" \
    python3 -c "import odoo; print(odoo.release.version)" 2>/dev/null \
    || $DOCKER_CMD exec "$CONTAINER" odoo --version 2>/dev/null \
    || echo "N/A")
  field "Odoo version:" "$ODOO_VER"

  echo ""
  echo "  /etc/odoo/odoo.conf:"
  $DOCKER_CMD exec "$CONTAINER" cat /etc/odoo/odoo.conf 2>/dev/null \
    | while IFS= read -r line; do echo "    $(mask "$line")"; done \
    || echo "    (not found or not accessible)"
else
  warn "Container is not running — skipping live config inspection"
fi

# ════════════════════════════════════════════════════════════════════════════════
section "ADDON REPOSITORIES"
# ════════════════════════════════════════════════════════════════════════════════

# Collect all bind-mount sources (host paths)
BIND_PATHS=$($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}')

if [[ -z "$BIND_PATHS" ]]; then
  warn "No bind-mount volumes found — addon repos are not accessible from the host."
else
  FOUND_REPOS=0
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    [[ -d "$path" ]] || continue

    # Find git repos up to depth 3
    while IFS= read -r gitdir; do
      repo_dir="$(dirname "$gitdir")"
      FOUND_REPOS=$((FOUND_REPOS + 1))

      remote=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || echo "(no remote)")
      branch=$(git -C "$repo_dir" branch --show-current 2>/dev/null \
               || git -C "$repo_dir" rev-parse --abbrev-ref HEAD 2>/dev/null \
               || echo "N/A")
      commit=$(git -C "$repo_dir" rev-parse --short HEAD 2>/dev/null || echo "N/A")
      tag=$(git -C "$repo_dir" describe --tags --exact-match HEAD 2>/dev/null || echo "")
      dirty=$(git -C "$repo_dir" status --porcelain 2>/dev/null | grep -q . && echo "⚠ local changes" || echo "clean")

      echo ""
      echo -e "  ${B}$(basename "$repo_dir")${RS}  (${repo_dir})"
      sub "Remote:"  "$remote"
      sub "Branch:"  "$branch"
      sub "Commit:"  "$commit${tag:+ — tag: $tag}"
      sub "Status:"  "$dirty"
    done < <(find "$path" -maxdepth 3 -name ".git" -type d 2>/dev/null)
  done <<< "$BIND_PATHS"

  echo ""
  if [[ $FOUND_REPOS -eq 0 ]]; then
    warn "No git repositories found in mounted bind paths."
    echo "  Mounted paths:"
    while IFS= read -r path; do echo "    • $path"; done <<< "$BIND_PATHS"
  else
    ok "${FOUND_REPOS} git repository(ies) found"
  fi
fi

# ════════════════════════════════════════════════════════════════════════════════
section "DATABASE"
# ════════════════════════════════════════════════════════════════════════════════

# Extract DB connection info from container env
_env() {
  $DOCKER_CMD inspect "$CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' \
    | grep -E "^$1=" | head -1 | cut -d= -f2-
}
DB_HOST=$(_env HOST); DB_HOST=${DB_HOST:-$(_env DB_HOST)}; DB_HOST=${DB_HOST:-"db"}
DB_PORT=$(_env PORT); DB_PORT=${DB_PORT:-$(_env DB_PORT)}; DB_PORT=${DB_PORT:-"5432"}
DB_USER=$(_env USER); DB_USER=${DB_USER:-$(_env DB_USER)}; DB_USER=${DB_USER:-"odoo"}
DB_NAME=$(_env DB);   DB_NAME=${DB_NAME:-$(_env DB_NAME)}

field "Host (env):" "${DB_HOST}"
field "Port (env):" "${DB_PORT}"
field "User (env):" "${DB_USER}"
field "DB name:"    "${DB_NAME:-(not set — Odoo manages multi-db)}"

# Find PostgreSQL container
if [[ -n "$COMPOSE_PROJECT" ]]; then
  PG_CONTAINER=$($DOCKER_CMD ps -a \
    --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" \
    --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | grep -iE "postgres|pg:" | head -1 | awk '{print $1}')
else
  PG_CONTAINER=$($DOCKER_CMD ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | grep -iE "postgres|pg:" | head -1 | awk '{print $1}')
fi

if [[ -n "$PG_CONTAINER" ]]; then
  PG_IMAGE=$(_get $DOCKER_CMD inspect "$PG_CONTAINER" --format '{{.Config.Image}}')
  PG_STATUS=$(_get $DOCKER_CMD inspect "$PG_CONTAINER" --format '{{.State.Status}}')
  PG_VER=$($DOCKER_CMD exec "$PG_CONTAINER" psql --version 2>/dev/null | head -1 || echo "N/A")

  echo ""
  field "PG Container:" "$PG_CONTAINER"
  field "PG Image:"     "$PG_IMAGE"
  field "PG Status:"    "$PG_STATUS"
  field "PG Version:"   "$PG_VER"
  echo ""
  echo "  PG volumes:"
  $DOCKER_CMD inspect "$PG_CONTAINER" \
    --format '{{range .Mounts}}    • [{{.Type}}]  {{.Source}} → {{.Destination}}{{"\n"}}{{end}}' \
    || echo "    N/A"
else
  warn "No PostgreSQL container found — DB may be on host or external"
fi

# ════════════════════════════════════════════════════════════════════════════════
section "REVERSE PROXY"
# ════════════════════════════════════════════════════════════════════════════════

# Find proxy container in same compose project or globally
_find_proxy() {
  local filter="${1:-}"
  $DOCKER_CMD ps -a $filter --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | grep -iE "nginx|traefik|caddy|haproxy" | head -1 | awk '{print $1}'
}

PROXY_CONTAINER=""
[[ -n "$COMPOSE_PROJECT" ]] && \
  PROXY_CONTAINER=$(_find_proxy "--filter label=com.docker.compose.project=${COMPOSE_PROJECT}")
[[ -z "$PROXY_CONTAINER" ]] && \
  PROXY_CONTAINER=$(_find_proxy "")

if [[ -n "$PROXY_CONTAINER" ]]; then
  PROXY_IMAGE=$(_get $DOCKER_CMD inspect "$PROXY_CONTAINER" --format '{{.Config.Image}}')
  field "Proxy container:" "$PROXY_CONTAINER"
  field "Proxy image:"     "$PROXY_IMAGE"

  # Traefik: show Odoo container labels
  if echo "$PROXY_IMAGE" | grep -qi traefik; then
    echo ""
    echo "  Traefik labels on Odoo container:"
    $DOCKER_CMD inspect "$CONTAINER" \
      --format '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' \
      | grep "^traefik" | indent || echo "    (none)"

    echo ""
    echo "  Traefik volumes (for ACME/config):"
    $DOCKER_CMD inspect "$PROXY_CONTAINER" \
      --format '{{range .Mounts}}    • [{{.Type}}]  {{.Source}} → {{.Destination}}{{"\n"}}{{end}}' \
      || echo "    N/A"

  # Nginx: show vhost config
  elif echo "$PROXY_IMAGE" | grep -qi nginx; then
    echo ""
    echo "  Nginx virtual host configuration:"
    $DOCKER_CMD exec "$PROXY_CONTAINER" sh -c \
      'cat /etc/nginx/conf.d/*.conf 2>/dev/null || cat /etc/nginx/sites-enabled/* 2>/dev/null || echo "  (no vhost config found)"' \
      2>/dev/null | indent || echo "    N/A"
  fi

# Host nginx fallback
elif command -v nginx &>/dev/null; then
  field "Proxy:" "Host nginx ($(nginx -v 2>&1 | head -1 | sed 's/nginx version: //'))"
  echo ""
  echo "  Server blocks (server_name / proxy_pass):"
  nginx -T 2>/dev/null | grep -E "server_name|listen|proxy_pass|ssl_certificate" | head -20 | indent \
    || echo "    (cannot read nginx config — try with sudo)"
else
  warn "No reverse proxy detected (Docker or host)"
fi

# ════════════════════════════════════════════════════════════════════════════════
section "SSL CERTIFICATES"
# ════════════════════════════════════════════════════════════════════════════════

FOUND_CERTS=0

# Let's Encrypt on host
if [[ -d /etc/letsencrypt/live ]]; then
  echo "  Let's Encrypt (/etc/letsencrypt/live):"
  find /etc/letsencrypt/live -name "fullchain.pem" 2>/dev/null | sort | while read -r cert; do
    domain=$(basename "$(dirname "$cert")")
    expiry=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2 || echo "N/A")
    echo "    • ${domain} — expires: ${expiry}"
    FOUND_CERTS=$((FOUND_CERTS + 1))
  done
  FOUND_CERTS=1  # mark found even if subshell count doesn't propagate
fi

# Traefik ACME certs
if [[ -n "$PROXY_CONTAINER" ]]; then
  ACME_PATHS=$($DOCKER_CMD inspect "$PROXY_CONTAINER" \
    --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null \
    | xargs -I{} find {} -name "acme.json" 2>/dev/null || true)
  if [[ -n "$ACME_PATHS" ]]; then
    echo "  Traefik ACME files:"
    while IFS= read -r f; do echo "    • $f"; done <<< "$ACME_PATHS"
    FOUND_CERTS=$((FOUND_CERTS + 1))
  fi
fi

if [[ $FOUND_CERTS -eq 0 ]]; then
  warn "No SSL certificates found on host — TLS may be terminated upstream or inside a container"
fi

# ════════════════════════════════════════════════════════════════════════════════
section "SUMMARY — REPLICATION CHECKLIST"
# ════════════════════════════════════════════════════════════════════════════════

echo "  To replicate this installation on a new server, you will need:"
echo ""
echo "  [ ] OS: ${PRETTY_NAME:-see SERVER section above}"
echo "  [ ] Docker Engine $DOCKER_VER + Compose $COMPOSE_VER"
echo "  [ ] Odoo image: $IMAGE"
[[ -n "$COMPOSE_FILE_FOUND" ]] && \
  echo "  [ ] Compose file: $COMPOSE_FILE_FOUND"
[[ -n "$PG_IMAGE" ]] && \
  echo "  [ ] PostgreSQL image: ${PG_IMAGE:-see DATABASE section}"
[[ -n "$PROXY_IMAGE" ]] && \
  echo "  [ ] Reverse proxy image: ${PROXY_IMAGE:-see REVERSE PROXY section}"
echo "  [ ] All git addon repositories (see ADDON REPOSITORIES section)"
echo "  [ ] Environment variables / .env file"
echo "  [ ] Named Docker volumes (data + DB) — use pg_dump + volume backup"
echo "  [ ] SSL certificates or new ACME issuance"
echo "  [ ] DNS records"
echo ""
echo -e "${D}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RS}"
echo    "  End of report — Generated: $TIMESTAMP"
echo -e "${D}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RS}"
