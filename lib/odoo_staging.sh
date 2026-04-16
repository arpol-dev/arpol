#!/usr/bin/env bash
# odoo_staging.sh — "arpol odoo staging" local orchestrator
# Sourced from odoo.sh — color variables from utils.sh are available.

_odoo_staging_usage() {
  cat << EOF
${BOLD}arpol odoo staging${RESET} — Start a local neutralized Odoo staging instance

${BOLD}Usage:${RESET}
  arpol odoo staging <ssh-host> [options]

${BOLD}Arguments:${RESET}
  <ssh-host>              SSH host alias (from ~/.ssh/config) or user@hostname

${BOLD}Options:${RESET}
  -s, --service <name>    Docker service/container name on remote (default: odoo)
  -d, --db <name>         Database name to dump (required if not auto-detected)
  -p, --port <port>       Local port for the staging Odoo (default: 18069)
      --odoo-dir <path>   Local directory containing Odoo addon repos (default: ~/Dev/Odoo)
      --addon <path>      Mount an extra local addon directory (repeatable)
      --reload            Force image re-download + fresh database dump
  -h, --help              Show this help

${BOLD}What this command does:${RESET}
  1. Gathers remote installation info (image, DB, addon repos, addons_path)
  2. Transfers the Docker image locally if not already present (or outdated)
  3. Checks ~/Dev/Odoo for each addon repo — clones missing ones (bare),
     ensures the required branch exists as a worktree, and verifies the commit
  4. Generates a staging odoo.conf with the full addons_path (remote + extra)
  5. Dumps the remote database (reused by default)
     Image and dump are both refreshed only with --reload
  6. Starts a local PostgreSQL container and restores the dump
  7. Runs Odoo's neutralize command (disables crons, mail, payment providers…)
  8. Starts the local Odoo container

${BOLD}Extra addons:${RESET}
  Use --addon to mount local directories not present on the remote server.
  Each path is mounted in the container and added to the addons_path.
  The argument is the path to a checked-out worktree (or any addon directory).

${BOLD}Examples:${RESET}
  arpol odoo staging my-server
  arpol odoo staging my-server --db mycompany --port 18069
  arpol odoo staging my-server --reload
  arpol odoo staging my-server --addon ~/Dev/Odoo/my-wip-module/17.0
  arpol odoo staging my-server --addon ~/Dev/Odoo/repo-a/17.0 --addon ~/Dev/Odoo/repo-b/17.0
EOF
}

odoo_staging() {
  local host=""
  local service_name="odoo"
  local db_name_override=""
  local local_port=18069
  local skip_dump=1
  local odoo_dir="$HOME/Dev/Odoo"
  local -a extra_addons=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --service|-s)  service_name="$2"; shift 2 ;;
      --db|-d)       db_name_override="$2"; shift 2 ;;
      --port|-p)     local_port="$2"; shift 2 ;;
      --odoo-dir)    odoo_dir="$2"; shift 2 ;;
      --addon)       extra_addons+=("$(realpath "$2")"); shift 2 ;;
      --reload)      skip_dump=0; shift ;;
      --help|-h)     _odoo_staging_usage; return 0 ;;
      -*)            error "Unknown option: $1"; exit 1 ;;
      *)             host="$1"; shift ;;
    esac
  done

  [[ -z "$host" ]] && { error "SSH host is required."; _odoo_staging_usage; exit 1; }
  require_cmd ssh
  require_cmd docker
  require_cmd git

  # ── Config ──────────────────────────────────────────────────────────────────
  local host_slug
  host_slug=$(echo "$host" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/-\+/-/g; s/^-\|-$//g')
  local project="arpol-staging-${host_slug}"
  local staging_dir="$HOME/.local/share/arpol/staging/${host_slug}"
  local dump_file="${staging_dir}/dump.pgdump"
  local compose_file="${staging_dir}/docker-compose.yml"
  local repo_map="${staging_dir}/repo_map.tmp"
  local staging_db="staging"

  # Step counter
  local STEP=0
  local TOTAL=8

  _step() {
    STEP=$((STEP+1))
    echo ""
    echo -e "${BOLD}${CYAN}[${STEP}/${TOTAL}]${RESET}  ${BOLD}$*${RESET}"
  }
  _log()  { echo -e "  ${DIM}→${RESET}  $*"; }
  _ok()   { echo -e "  ${GREEN}✓${RESET}  $*"; }
  _warn() { echo -e "  ${YELLOW}⚠${RESET}  $*"; }
  _fail() { echo -e "\n  ${RED}✗  ERREUR :${RESET}  $*" >&2; exit 1; }

  # ── Header ───────────────────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}${CYAN}━━━  arpol odoo staging  ━━━${RESET}"
  echo -e "  Host :    ${BOLD}${host}${RESET}"
  echo -e "  Service : ${BOLD}${service_name}${RESET}"
  echo -e "  Project : ${BOLD}${project}${RESET}"
  echo -e "  Port :    ${BOLD}${local_port}${RESET}"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Gathering remote installation info"
  # ════════════════════════════════════════════════════════════════════════════
  _log "Checking SSH connection to '${host}'..."
  check_ssh_connection "$host"
  _ok "Connected"

  _log "Running remote info script..."
  local info
  info=$(ssh -o BatchMode=yes "$host" bash -s -- "$service_name" \
    < "$LIB_DIR/odoo_staging_info.sh") \
    || _fail "Remote info script failed — check SSH access and Docker on '${host}'"

  # Check for errors reported by remote script
  local remote_error
  remote_error=$(echo "$info" | grep "^ERROR=" | cut -d= -f2- || true)
  [[ -n "$remote_error" ]] && _fail "$remote_error"

  # Parser
  _gv() { echo "$info" | grep "^$1=" | head -1 | cut -d= -f2-; }

  local IMAGE IMAGE_ID CONTAINER_STATUS COMPOSE_PROJECT_REMOTE
  local PG_CONTAINER PG_IMAGE DB_HOST DB_PORT DB_USER DB_PASS DB_NAME REPO_COUNT
  local DOCKER_NEEDS_SUDO REMOTE_ADDONS_PATH

  IMAGE=$(_gv IMAGE)
  IMAGE_ID=$(_gv IMAGE_ID)
  CONTAINER_STATUS=$(_gv CONTAINER_STATUS)
  COMPOSE_PROJECT_REMOTE=$(_gv COMPOSE_PROJECT)
  PG_CONTAINER=$(_gv PG_CONTAINER)
  PG_IMAGE=$(_gv PG_IMAGE)
  DB_HOST=$(_gv DB_HOST)
  DB_PORT=$(_gv DB_PORT)
  DB_USER=$(_gv DB_USER)
  DB_NAME=$(_gv DB_NAME)
  DB_PASS=$(echo "$(_gv DB_PASS_B64)" | base64 -d 2>/dev/null || true)
  REPO_COUNT=$(_gv REPO_COUNT); REPO_COUNT=${REPO_COUNT:-0}
  DOCKER_NEEDS_SUDO=$(_gv DOCKER_NEEDS_SUDO); DOCKER_NEEDS_SUDO=${DOCKER_NEEDS_SUDO:-0}
  REMOTE_ADDONS_PATH=$(_gv ADDONS_PATH)

  # Override DB name if user specified one
  [[ -n "$db_name_override" ]] && DB_NAME="$db_name_override"

  [[ -z "$IMAGE" ]]   && _fail "Could not determine the Odoo image from remote."
  [[ -z "$DB_NAME" ]] && _fail "Could not auto-detect the database name. Use --db <name> to specify it."
  [[ -z "$PG_CONTAINER" ]] && _fail "No PostgreSQL container found on remote. Cannot proceed with dump."

  # Remote docker command (with sudo if needed)
  local REMOTE_DOCKER="docker"
  [[ "$DOCKER_NEEDS_SUDO" == "1" ]] && REMOTE_DOCKER="sudo docker"

  _ok "Image :   $IMAGE"
  _ok "DB :      ${DB_NAME} (user: ${DB_USER} / pg: ${PG_CONTAINER})"
  _ok "Addons :  ${REPO_COUNT} git repository(ies) detected"

  mkdir -p "$staging_dir"
  > "$repo_map"  # reset repo map

  # ════════════════════════════════════════════════════════════════════════════
  _step "Checking Docker image"
  # ════════════════════════════════════════════════════════════════════════════
  local local_id
  local_id=$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null || true)

  if [[ -z "$local_id" ]]; then
    # Image absente : téléchargement obligatoire (premier lancement)
    _log "Image '${IMAGE}' absente localement — téléchargement depuis '${host}'..."
    ssh -o BatchMode=yes "$host" \
      "${REMOTE_DOCKER} save ${IMAGE} | gzip -1" \
      | docker load \
      || _fail "Transfert d'image échoué — vérifiez l'espace disque et la connexion SSH"
    _ok "Image '${IMAGE}' chargée"
  elif [[ $skip_dump -eq 0 ]]; then
    # --reload : forcer le re-téléchargement
    _log "Transfert forcé de l'image depuis '${host}' (--reload)..."
    ssh -o BatchMode=yes "$host" \
      "${REMOTE_DOCKER} save ${IMAGE} | gzip -1" \
      | docker load \
      || _fail "Transfert d'image échoué"
    _ok "Image '${IMAGE}' mise à jour"
  else
    # Image présente, comportement par défaut : conserver la locale
    if [[ "$local_id" == "$IMAGE_ID" ]]; then
      _ok "Image '${IMAGE}' à jour (ID identique)"
    else
      _ok "Image '${IMAGE}' présente localement"
      _warn "L'image locale diffère du serveur distant (utilisez --reload pour synchroniser)"
      _warn "  Distant : ${IMAGE_ID:0:19}"
      _warn "  Local   : ${local_id:0:19}"
    fi
  fi

  # ════════════════════════════════════════════════════════════════════════════
  _step "Checking addon repositories in ${odoo_dir}"
  # ════════════════════════════════════════════════════════════════════════════
  mkdir -p "$odoo_dir"

  # Helper: find a local bare repo by its origin remote URL.
  # Bare repos have a .git directory whose HEAD file sits at the root level
  # (i.e., the repo dir IS the git dir — no separate .git subdir).
  _find_local_repo() {
    local target_remote="$1"
    local found=""
    # A bare repo has HEAD directly in its root; detect via git rev-parse
    while IFS= read -r candidate; do
      local ru
      ru=$(git -C "$candidate" remote get-url origin 2>/dev/null) || continue
      if [[ "$ru" == "$target_remote" ]]; then
        found="$candidate"
        break
      fi
    done < <(find "$odoo_dir" -maxdepth 1 -mindepth 1 -type d 2>/dev/null \
              | while IFS= read -r d; do
                  git -C "$d" rev-parse --is-bare-repository 2>/dev/null \
                    | grep -q "true" && echo "$d"
                done)
    echo "$found"
  }

  local i
  for (( i=0; i<REPO_COUNT; i++ )); do
    local r_remote r_branch r_name r_dest
    r_remote=$(_gv "REPO_${i}_REMOTE")
    r_branch=$(_gv "REPO_${i}_BRANCH")
    r_name=$(_gv "REPO_${i}_NAME")
    r_dest=$(_gv "REPO_${i}_DEST")
    [[ -z "$r_remote" ]] && continue

    _log "[$((i+1))/${REPO_COUNT}]  ${BOLD}${r_name}${RESET}  (branch: ${r_branch})"
    _log "         Remote : $r_remote"

    # ── 1. Find or clone the repo (bare) ──────────────────────────────────
    local local_repo
    local_repo=$(_find_local_repo "$r_remote")

    if [[ -z "$local_repo" ]]; then
      local_repo="${odoo_dir}/${r_name}"
      _log "         Not found locally — cloning (bare) into ${local_repo}..."
      git clone --bare --quiet "$r_remote" "$local_repo" \
        || _fail "Failed to clone ${r_remote}"
      _ok "         Cloned (bare)"
    else
      _ok "         Found at ${local_repo}"
      _log "         Fetching..."
      git -C "$local_repo" fetch --all --prune --quiet 2>/dev/null \
        || _warn "         Fetch failed — continuing with local state"
    fi

    # ── 2. Ensure worktree named after the branch ──────────────────────────
    # With a bare repo, worktrees placed inside the repo dir are natural —
    # there is no working tree, so git never flags them as untracked.
    local worktree_path="${local_repo}/${r_branch}"

    local wt_exists=0
    if git -C "$local_repo" worktree list --porcelain 2>/dev/null \
        | grep -qF "worktree ${worktree_path}"; then
      wt_exists=1
    elif [[ -d "$worktree_path" && -f "${worktree_path}/.git" ]]; then
      wt_exists=1
    fi

    if [[ $wt_exists -eq 1 ]]; then
      _ok "         Worktree '${r_branch}' already exists"
    else
      _log "         Creating worktree '${r_branch}' at ${worktree_path}..."
      git -C "$local_repo" worktree add "$worktree_path" "$r_branch" 2>/dev/null \
        || git -C "$local_repo" worktree add "$worktree_path" "origin/${r_branch}" \
        || _fail "Cannot create worktree for '${r_branch}' in ${local_repo} — branch may not exist"
      _ok "         Worktree '${r_branch}' created"
    fi

    # ── 3. Commit verification ─────────────────────────────────────────────
    local r_commit local_commit
    r_commit=$(_gv "REPO_${i}_COMMIT")
    local_commit=$(git -C "$worktree_path" rev-parse HEAD 2>/dev/null || echo "")
    if [[ -n "$r_commit" && -n "$local_commit" ]]; then
      if [[ "$local_commit" == "$r_commit" ]]; then
        _ok "         Commit OK  (${local_commit:0:8})"
      else
        _warn "         Commit mismatch — remote: ${r_commit:0:8}  /  local: ${local_commit:0:8}"
        _warn "         Le staging tourne sur un code différent du serveur distant"
      fi
    fi

    # Record mapping for compose generation: "local_worktree_path|container_dest"
    echo "${worktree_path}|${r_dest}" >> "$repo_map"
  done

  [[ $REPO_COUNT -eq 0 ]] && _warn "No addon repositories found on remote — Odoo will use built-in addons only"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Generating docker-compose.yml for local staging"
  # ════════════════════════════════════════════════════════════════════════════

  # Build addon volume lines from repo_map
  local addon_volumes=""
  if [[ -s "$repo_map" ]]; then
    while IFS='|' read -r wt_path ct_dest; do
      [[ -z "$wt_path" || -z "$ct_dest" ]] && continue
      addon_volumes+="      - ${wt_path}:${ct_dest}:ro"$'\n'
    done < "$repo_map"
  fi

  # ── Construire le tableau addons_path depuis le serveur distant ───────────
  # AP_PATHS  = chemins dans le conteneur (utilisés dans odoo.conf)
  # AP_LABELS = libellés lisibles (affichage uniquement)
  local -a AP_PATHS=()
  local -a AP_LABELS=()

  if [[ -n "$REMOTE_ADDONS_PATH" ]]; then
    local _p
    while IFS= read -r _p; do
      _p="${_p// /}"
      [[ -z "$_p" ]] && continue
      AP_PATHS+=("$_p")
      AP_LABELS+=("$_p")
    done < <(tr ',' '\n' <<< "$REMOTE_ADDONS_PATH")
  fi

  # Enrichir les labels des chemins montés avec le nom du repo local
  if [[ -s "$repo_map" ]]; then
    local _wt _ct
    while IFS='|' read -r _wt _ct; do
      local _name; _name=$(basename "$_wt")
      local _i
      for _i in "${!AP_PATHS[@]}"; do
        [[ "${AP_PATHS[$_i]}" == "$_ct" ]] && AP_LABELS[$_i]="${AP_LABELS[$_i]}  (${_name})"
      done
    done < "$repo_map"
  fi

  # ── Valider les chemins --addon et préparer les volumes ───────────────────
  local extra_addon_volumes=""
  local -a _extra_ct=()    # chemins conteneur des extras
  local -a _extra_local=() # chemins locaux des extras

  for addon_path in "${extra_addons[@]+"${extra_addons[@]}"}"; do
    if [[ ! -d "$addon_path" ]]; then
      _warn "--addon : '${addon_path}' n'existe pas, ignoré"
      continue
    fi
    local _name; _name=$(basename "$addon_path")
    local _ct="/mnt/local-addons/${_name}"
    extra_addon_volumes+="      - ${addon_path}:${_ct}:ro"$'\n'
    _extra_ct+=("$_ct")
    _extra_local+=("$addon_path")
  done

  # ── Interface séquentielle de positionnement ──────────────────────────────
  if [[ ${#_extra_ct[@]} -gt 0 ]]; then

    _show_ap() {
      echo ""
      echo -e "  ${BOLD}addons_path actuel :${RESET}"
      local _n=1
      for _p in "${AP_PATHS[@]}"; do
        printf "    ${DIM}[%d]${RESET}  %s\n" "$_n" "${AP_LABELS[$(( _n - 1 ))]}"
        _n=$(( _n + 1 ))
      done
      echo ""
    }

    if [[ -t 0 ]]; then
      echo ""
      echo -e "  ${BOLD}${CYAN}── Positionnement dans l'addons_path ──${RESET}"

      local _ei
      for _ei in "${!_extra_ct[@]}"; do
        local _ct="${_extra_ct[$_ei]}"
        local _local="${_extra_local[$_ei]}"
        local _name; _name=$(basename "$_local")
        local _total=${#AP_PATHS[@]}

        _show_ap
        echo -e "  Placer : ${BOLD}${_name}${RESET}"
        echo -e "  Local  : ${_local}"
        echo -e "  Conteneur : ${_ct}"
        echo ""
        echo -e "  Entrez un numéro de position (1–$(( _total + 1 ))) ou ${DIM}[d]${RESET} pour dernier  ${DIM}(défaut)${RESET}"
        echo ""

        local _done=0
        while [[ $_done -eq 0 ]]; do
          printf "  > "
          local _choice; read -r _choice
          _choice="${_choice:-d}"

          if [[ "$_choice" == "d" || "$_choice" == "D" ]]; then
            AP_PATHS+=("$_ct")
            AP_LABELS+=("${_name}  [local]")
            _done=1
          elif [[ "$_choice" =~ ^[0-9]+$ ]]; then
            local _n="$_choice"
            local _max=$(( _total + 1 ))
            if [[ "$_n" -ge 1 && "$_n" -le "$_max" ]]; then
              local _b=$(( _n - 1 ))
              AP_PATHS=("${AP_PATHS[@]:0:$_b}" "$_ct" "${AP_PATHS[@]:$_b}")
              AP_LABELS=("${AP_LABELS[@]:0:$_b}" "${_name}  [local]" "${AP_LABELS[@]:$_b}")
              _done=1
            else
              echo "  Position invalide — entrez un numéro entre 1 et ${_max}"
            fi
          else
            echo "  Entrez un numéro ou 'd'"
          fi
        done
      done

      # Récapitulatif final
      _show_ap

    else
      # Mode non-interactif : ajout en fin de liste
      for _ei in "${!_extra_ct[@]}"; do
        AP_PATHS+=("${_extra_ct[$_ei]}")
        AP_LABELS+=("$(basename "${_extra_local[$_ei]}")  [local]")
      done
      _warn "Mode non-interactif : extras ajoutés en fin d'addons_path"
    fi
  fi

  # ── odoo.conf avec l'addons_path dans l'ordre choisi ─────────────────────
  local conf_file="${staging_dir}/odoo.conf"
  local full_addons_path=""
  for _p in "${AP_PATHS[@]}"; do
    full_addons_path="${full_addons_path:+${full_addons_path},}${_p}"
  done

  cat > "$conf_file" << CONF
[options]
db_host = db
db_port = 5432
db_user = odoo
db_password = odoo
${full_addons_path:+addons_path = ${full_addons_path}}
CONF
  _ok "odoo.conf généré"
  [[ -n "$full_addons_path" ]] && _log "addons_path : ${full_addons_path}"

  # Extract PostgreSQL major version from remote image tag
  local pg_ver="15"
  if [[ -n "$PG_IMAGE" ]]; then
    pg_ver=$(echo "$PG_IMAGE" | grep -oE '[0-9]+' | head -1 || echo "15")
  fi

  cat > "$compose_file" << COMPOSE
# Generated by: arpol odoo staging ${host}
# Date: $(date '+%Y-%m-%d %H:%M:%S')
# DO NOT EDIT — this file is regenerated on each run

services:

  db:
    image: postgres:${pg_ver}
    container_name: ${project}-db
    environment:
      POSTGRES_USER: odoo
      POSTGRES_PASSWORD: odoo
      POSTGRES_DB: postgres
    volumes:
      - db-data:/var/lib/postgresql/data
    networks:
      - staging-net
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U odoo"]
      interval: 5s
      timeout: 5s
      retries: 30

  odoo:
    image: ${IMAGE}
    container_name: ${project}-odoo
    depends_on:
      db:
        condition: service_healthy
    environment:
      HOST: db
      PORT: 5432
      USER: odoo
      PASSWORD: odoo
    ports:
      - "${local_port}:8069"
    volumes:
      - odoo-data:/var/lib/odoo
      - ${conf_file}:/etc/odoo/odoo.conf:ro
${addon_volumes}${extra_addon_volumes}    networks:
      - staging-net
    restart: "no"

volumes:
  db-data:
    name: ${project}-db-data
  odoo-data:
    name: ${project}-odoo-data

networks:
  staging-net:
    name: ${project}-net
COMPOSE

  _ok "Generated : ${compose_file}"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Dumping remote database '${DB_NAME}'"
  # ════════════════════════════════════════════════════════════════════════════

  if [[ $skip_dump -eq 1 && -f "$dump_file" ]]; then
    local dump_age dump_size
    dump_size=$(du -sh "$dump_file" 2>/dev/null | cut -f1 || echo "?")
    dump_age=$(date -r "$dump_file" '+%Y-%m-%d %H:%M' 2>/dev/null || true)
    _ok "Reusing existing dump (use --reload to force a fresh one)"
    _log "File : ${dump_file}"
    _log "Size : ${dump_size}  |  Date : ${dump_age}"
  else
    _log "Running pg_dump on '${PG_CONTAINER}' (format: custom compressed)..."
    _log "Database size may require several minutes — please wait."
    ssh -o BatchMode=yes "$host" \
      "${REMOTE_DOCKER} exec ${PG_CONTAINER} pg_dump -U ${DB_USER} -Fc ${DB_NAME}" \
      > "$dump_file" \
      || { rm -f "$dump_file"; _fail "pg_dump failed — verify DB name '${DB_NAME}' and credentials"; }
    local dump_size
    dump_size=$(du -sh "$dump_file" 2>/dev/null | cut -f1 || echo "?")
    _ok "Dump completed (${dump_size}) → ${dump_file}"
  fi

  # ════════════════════════════════════════════════════════════════════════════
  _step "Starting local PostgreSQL and restoring database"
  # ════════════════════════════════════════════════════════════════════════════

  _log "Starting database container..."
  docker compose -p "$project" -f "$compose_file" up -d db \
    || _fail "Failed to start local PostgreSQL"

  _log "Waiting for PostgreSQL to be ready..."
  local retries=40
  until docker exec "${project}-db" pg_isready -U odoo -q 2>/dev/null; do
    retries=$((retries - 1))
    [[ $retries -le 0 ]] && _fail "PostgreSQL did not become ready after 40 attempts"
    sleep 2
  done
  _ok "PostgreSQL is ready"

  # Drop and recreate a clean staging database
  _log "Preparing staging database '${staging_db}'..."
  docker exec "${project}-db" \
    psql -U odoo -c "DROP DATABASE IF EXISTS ${staging_db};" postgres \
    >/dev/null 2>&1 || true
  docker exec "${project}-db" \
    psql -U odoo -c "CREATE DATABASE ${staging_db} OWNER odoo;" postgres \
    >/dev/null || _fail "Failed to create local staging database '${staging_db}'"

  _log "Restoring dump into '${staging_db}' (this may take a while)..."
  docker exec -i "${project}-db" \
    pg_restore -U odoo -d "$staging_db" --no-owner --no-acl \
    < "$dump_file" \
    2>&1 | grep -iE "^(error|fatal)" | sed 's/^/  [pg_restore] /' || true
  _ok "Database '${staging_db}' restored"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Neutralizing database"
  # ════════════════════════════════════════════════════════════════════════════

  _log "Running Odoo neutralize on '${staging_db}'..."
  _log "(Disables crons, outgoing mail, payment providers, external services…)"

  # The container's entrypoint (typically /entrypoint.sh) handles the DB
  # connection via HOST/PORT/USER/PASSWORD env vars before launching odoo.
  docker run --rm \
    --network "${project}-net" \
    -e HOST="${project}-db" \
    -e PORT=5432 \
    -e USER=odoo \
    -e PASSWORD=odoo \
    "$IMAGE" \
    odoo --stop-after-init -d "$staging_db" --neutralize \
    2>&1 | grep -vE "^$|^INFO|Odoo server is running|HTTP service" \
         | head -30 | sed 's/^/  /' \
    || _warn "neutralize returned non-zero exit code — check output above"

  _ok "Database neutralized"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Starting staging Odoo"
  # ════════════════════════════════════════════════════════════════════════════

  _log "Bringing up Odoo container..."
  docker compose -p "$project" -f "$compose_file" up -d odoo \
    || _fail "Failed to start local Odoo container"

  # ── Summary ──────────────────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}${GREEN}━━━  Staging prêt  ━━━${RESET}"
  echo ""
  echo -e "  ${BOLD}URL :${RESET}      http://localhost:${local_port}"
  echo -e "  ${BOLD}Base :${RESET}     ${staging_db}  (neutralisée)"
  echo -e "  ${BOLD}Login :${RESET}    admin / admin"
  echo ""
  echo -e "  ${DIM}Logs :${RESET}    docker logs -f ${project}-odoo"
  echo -e "  ${DIM}Arrêt :${RESET}   docker compose -p ${project} -f ${compose_file} down"
  echo -e "  ${DIM}MAJ :${RESET}     arpol odoo staging ${host} --reload"
  echo ""
}
