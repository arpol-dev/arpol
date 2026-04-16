#!/usr/bin/env bash
# odoo_describe_compact.sh — Compact remote report for "arpol odoo describe --compact"
# Args: $1 = service/container name (default: odoo)

set -uo pipefail

SERVICE_NAME="${1:-odoo}"
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')

B=$'\033[1m'; D=$'\033[2m'; CY=$'\033[0;36m'; GR=$'\033[0;32m'
YL=$'\033[1;33m'; RD=$'\033[0;31m'; RS=$'\033[0m'

field() { printf "  ${D}%-20s${RS} %s\n" "$1" "$2"; }
sub()   { printf "    ${D}%-18s${RS} %s\n" "$1" "$2"; }
warn()  { echo -e "  ${YL}⚠${RS}  $*"; }
err()   { echo -e "  ${RD}✗${RS}  $*"; }
mask()  { echo "$1" | sed -E 's/(PASSWORD|SECRET|TOKEN|PASSWD|API_KEY|ENCRYPTION_KEY|ADMIN_PASSWD)=([^[:space:]]+)/\1=[REDACTED]/gi'; }

DOCKER_CMD="docker"
if ! docker ps >/dev/null 2>&1; then
  if sudo -n docker ps >/dev/null 2>&1; then
    DOCKER_CMD="sudo docker"
  else
    err "Cannot run docker."; exit 1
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
CONTAINER=$($DOCKER_CMD ps --filter "name=^${SERVICE_NAME}$" --format '{{.Names}}' 2>/dev/null | head -1)
[[ -z "$CONTAINER" ]] && \
  CONTAINER=$($DOCKER_CMD ps --filter "name=${SERVICE_NAME}" --format '{{.Names}}' 2>/dev/null | head -1)

if [[ -z "$CONTAINER" ]]; then
  warn "No running container matching '${SERVICE_NAME}' — checking stopped..."
  CONTAINER=$($DOCKER_CMD ps -a --filter "name=${SERVICE_NAME}" --format '{{.Names}}' 2>/dev/null | head -1)
  if [[ -z "$CONTAINER" ]]; then
    err "No container found matching '${SERVICE_NAME}'"
    echo "  Available containers:"
    $DOCKER_CMD ps -a --format '  • {{.Names}} ({{.Image}}) — {{.Status}}' 2>/dev/null
    exit 0
  fi
fi

IMAGE=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.Config.Image}}' 2>/dev/null || echo "N/A")
IMAGE_ID=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.Image}}' 2>/dev/null | cut -c1-19 || echo "N/A")
STATUS=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo "N/A")
STARTED=$($DOCKER_CMD inspect "$CONTAINER" --format '{{.State.StartedAt}}' 2>/dev/null | cut -c1-10 || echo "N/A")

field "Container:" "$CONTAINER"
field "Image:"     "$IMAGE"
field "Image ID:"  "$IMAGE_ID"
field "Status:"    "$STATUS (since $STARTED)"

echo ""

# ── Addon repositories ────────────────────────────────────────────────────────
echo -e "${B}${CY}━━━  Addon repositories  ━━━${RS}"
echo ""

BIND_PATHS=$($DOCKER_CMD inspect "$CONTAINER" \
  --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' \
  2>/dev/null)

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
