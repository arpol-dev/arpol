#!/usr/bin/env bash
# odoo_describe_compact.sh — Compact remote report for "arpol odoo describe --compact"
# Args: $1 = service/container name (empty/absent → auto-detect)

set -uo pipefail

SERVICE_NAME="${1:-}"
SERVICE_EXPLICIT=0
[[ -n "$SERVICE_NAME" ]] && SERVICE_EXPLICIT=1
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

B=$'\033[1m'; D=$'\033[2m'; CY=$'\033[0;36m'; GR=$'\033[0;32m'
YL=$'\033[1;33m'; RD=$'\033[0;31m'; RS=$'\033[0m'

field() { printf "  ${D}%-20s${RS} %s\n" "$1" "$2"; }
sub()   { printf "    ${D}%-18s${RS} %s\n" "$1" "$2"; }
warn()  { echo -e "  ${YL}⚠${RS}  $*"; }
err()   { echo -e "  ${RD}✗${RS}  $*"; }
mask()  { echo "$1" | sed -E 's/(PASSWORD|SECRET|TOKEN|PASSWD|API_KEY|ENCRYPTION_KEY|ADMIN_PASSWD)=([^[:space:]]+)/\1=[REDACTED]/gi'; }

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

echo -e "${B}${CY}━━━  arpol odoo describe --compact  ━━━${RS}"
echo    "# $(hostname -f 2>/dev/null || hostname)  |  $TIMESTAMP  |  service: $SERVICE_NAME"
echo ""

# ── Server ────────────────────────────────────────────────────────────────────
if [[ -f /etc/os-release ]]; then
  . /etc/os-release
  field "OS:"       "${PRETTY_NAME:-Unknown}"
fi
field   "Hostname:" "$(hostname -f 2>/dev/null || hostname)"
RAM_TOTAL=$(awk '/MemTotal/    {printf "%.1f GB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo "N/A")
RAM_FREE=$(awk  '/MemAvailable/{printf "%.1f GB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo "N/A")
field   "RAM:"      "${RAM_TOTAL} total, ${RAM_FREE} available"

echo ""

# ── Odoo container ────────────────────────────────────────────────────────────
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
    err "No container found matching '${SERVICE_NAME}'"
    echo "  Running containers:"
    docker ps --format '  • {{.Names}} ({{.Image}}) — {{.Status}}' 2>/dev/null
    exit 0
  fi
fi

IMAGE=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.Config.Image}}')
IMAGE_ID=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.Image}}' | cut -c1-19)
STATUS=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.State.Status}}')
STARTED=$(_get $DOCKER_CMD inspect "$CONTAINER" --format '{{.State.StartedAt}}' | cut -c1-10)

field "Container:" "$CONTAINER"
field "Image:"     "$IMAGE"
field "Image ID:"  "$IMAGE_ID"
field "Status:"    "$STATUS (since $STARTED)"

echo ""

# ── Addon repositories ────────────────────────────────────────────────────────
echo -e "${B}${CY}━━━  Addon repositories  ━━━${RS}"
echo ""

BIND_PATHS=$($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}')

if [[ -z "$BIND_PATHS" ]]; then
  warn "No bind-mount volumes found."
else
  FOUND=0
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    [[ -d "$path" ]] || continue
    while IFS= read -r gitdir; do
      repo_dir="$(dirname "$gitdir")"
      FOUND=$((FOUND + 1))
      remote=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || echo "(no remote)")
      branch=$(git -C "$repo_dir" branch --show-current 2>/dev/null \
               || git -C "$repo_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "N/A")
      commit=$(git -C "$repo_dir" rev-parse --short HEAD 2>/dev/null || echo "N/A")
      tag=$(git -C "$repo_dir" describe --tags --exact-match HEAD 2>/dev/null || echo "")
      dirty=$(git -C "$repo_dir" status --porcelain 2>/dev/null | grep -q . && echo "⚠ local changes" || echo "clean")

      echo -e "  ${B}$(basename "$repo_dir")${RS}"
      sub "Remote:" "$remote"
      sub "Branch:" "$branch"
      sub "Commit:" "$commit${tag:+ — tag: $tag}"
      sub "Status:" "$dirty"
      echo ""
    done < <(find "$path" -maxdepth 3 -name ".git" -type d 2>/dev/null)
  done <<< "$BIND_PATHS"

  if [[ $FOUND -eq 0 ]]; then
    warn "No git repositories found in mounted bind paths."
    while IFS= read -r path; do echo "  • $path"; done <<< "$BIND_PATHS"
  else
    echo -e "  ${GR}✓${RS}  ${FOUND} repository(ies)"
  fi
fi

echo ""
echo -e "${D}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RS}"
