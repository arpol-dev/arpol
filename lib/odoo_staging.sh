#!/usr/bin/env bash
# odoo_staging.sh — "arpol odoo staging" local orchestrator
# Sourced from odoo.sh — color variables from utils.sh are available.

# shellcheck source=lib/ssh_resolve.sh
source "$LIB_DIR/ssh_resolve.sh"

_odoo_staging_usage() {
  cat << EOF
${BOLD}arpol odoo staging${RESET} — Déploie en local une copie neutralisée d'un service Odoo distant

${BOLD}Usage:${RESET}
  arpol odoo staging <serveur> [options]

${BOLD}Argument:${RESET}
  <serveur>               Identifiant du serveur (alias SSH, FQDN, IP, sous-domaine)
                          Résolu automatiquement via ~/.ssh/config

${BOLD}Options:${RESET}
  -s, --service <nom>     Nom du service Docker compose distant
                          (par défaut: tente 'odoo', puis auto-détecte si absent)
  -d, --db <nom>          Nom de la DB à dumper (auto-détecté sinon)
  -p, --port <port>       Port local (défaut: <version>069, ex: 18069 pour v18)
      --odoo-dir <chemin> Répertoire local des dépôts Odoo (défaut: ~/Dev/Odoo)
      --addon <chemin>    Monter un addon local supplémentaire (répétable)
      --reload            Force un re-dump et recrée la DB (image et repos non touchés)
      --reload-image      Force le re-transfert de l'image Docker (dump non touché)
      --no-restore        Skip la restauration (DB déjà en place)
  -D, --debug             Active la trace bash (set -x) localement et sur le distant
  -h, --help              Affiche cette aide

${BOLD}Étapes:${RESET}
  1. Résolution du serveur dans ~/.ssh/config
  2. Inspection du service distant (image, addons_path, dépôts)
  3. Synchronisation locale des dépôts (clone bare + worktree)
  4. Vérification de l'image Docker (transfert si absente)
  5. Dump distant via 'vps odoo dump'
  6. Restauration neutralisée puis lancement Odoo en foreground
     (Ctrl+C pour arrêter — les logs s'affichent dans ce terminal)

${BOLD}Exemples:${RESET}
  arpol odoo staging arpol --service demeter
  arpol odoo staging arpol.fr --service demeter
  arpol odoo staging demeter.arpol.fr --service demeter --port 18170
  arpol odoo staging arpol --service demeter --reload
  arpol odoo staging arpol --service demeter --addon ~/Dev/Odoo/mon-module/18.0
EOF
}

odoo_staging() {
  local input=""
  local service_name=""
  local db_name_override=""
  local local_port=""
  local force_reload=0
  local force_reload_image=0
  local no_restore=0
  local debug=0
  local odoo_dir="$HOME/Dev/Odoo"
  local compose_dir="$HOME/Dev"
  local -a extra_addons=()

  # Service compose dédié au staging arpol (cf. ~/Dev/compose.yml).
  # Son image est figée à `arpol-staging:current`, et arpol re-pointe ce tag
  # sur l'image téléchargée du serveur avant chaque `compose run`.
  local arpol_compose_service="odoo-arpol-staging"
  local arpol_local_tag="arpol-staging:current"
  # compose-core construit un wrapper du charm (cache/charm/<charm>:<hash>) où
  # <hash> = md5 du nom du tag. Donc constant pour `arpol-staging:current`.
  # Si on stagings deux serveurs avec des Odoo différents, le wrapper du 1er
  # run est réutilisé pour le 2e, sur la mauvaise image. → on doit l'invalider
  # quand l'image sous-jacente change.
  local arpol_wrapper_image="cache/charm/odoo-tecnativa:$(printf '%s\n' "$arpol_local_tag" | md5sum | cut -d' ' -f1)"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --service|-s)   service_name="$2"; shift 2 ;;
      --db|-d)        db_name_override="$2"; shift 2 ;;
      --port|-p)      local_port="$2"; shift 2 ;;
      --odoo-dir)     odoo_dir="$2"; shift 2 ;;
      --addon)        extra_addons+=("$(realpath "$2")"); shift 2 ;;
      --reload)       force_reload=1; shift ;;
      --reload-image) force_reload_image=1; shift ;;
      --no-restore)   no_restore=1; shift ;;
      --debug|-D)     debug=1; shift ;;
      --help|-h)      _odoo_staging_usage; return 0 ;;
      -*)             error "Option inconnue : $1"; exit 1 ;;
      *)              input="$1"; shift ;;
    esac
  done

  [[ -z "$input" ]] && { error "Argument <serveur> requis."; _odoo_staging_usage; exit 1; }
  require_cmd ssh
  require_cmd docker
  require_cmd git
  require_cmd compose

  if (( debug )); then
    PS4=$'\033[35m+ DEBUG\033[0m  '
    set -x
  fi

  # ── Step / log helpers ──────────────────────────────────────────────────────
  local STEP=0
  local TOTAL=6

  _step() {
    STEP=$((STEP+1))
    echo ""
    echo -e "${BOLD}${CYAN}[${STEP}/${TOTAL}]${RESET}  ${BOLD}$*${RESET}"
  }
  _log()  { echo -e "  ${DIM}→${RESET}  $*"; }
  _ok()   { echo -e "  ${GREEN}✓${RESET}  $*"; }
  _warn() { echo -e "  ${YELLOW}⚠${RESET}  $*"; }

  # Re-tague l'image distante sur arpol-staging:current, et invalide le wrapper
  # du charm + ses fichiers de cache si :
  #   1. L'image sous-jacente a changé (re-tag pointe sur un Id différent), OU
  #   2. Le wrapper a disparu (sinon compose-core fait confiance à ses caches
  #      sans vérifier l'existence du wrapper et plante avec
  #      "No such image: cache/charm/...").
  # Caches à invalider :
  #   - service_ensure_image_ready.cache.<service>.*  (référence le wrapper)
  #   - run_service_acquire_images.cache.*            (court-circuite TOUTE
  #     l'étape "acquire charm's images" si présent ; sans le purger, compose
  #     ne reconstruit jamais le wrapper)
  _arpol_retag_and_invalidate() {
    local prev_id new_id
    prev_id=$(docker image inspect "$arpol_local_tag" --format '{{.Id}}' 2>/dev/null || echo "")
    docker tag "$IMAGE" "$arpol_local_tag" >/dev/null
    new_id=$(docker image inspect "$arpol_local_tag" --format '{{.Id}}' 2>/dev/null || echo "")
    if [[ "$prev_id" != "$new_id" ]] \
       || ! docker image inspect "$arpol_wrapper_image" --format '{{.Id}}' >/dev/null 2>&1; then
      docker image rm "$arpol_wrapper_image" 2>/dev/null || true
      rm -f "$HOME/.cache/compose/service_ensure_image_ready.cache.${arpol_compose_service}."* 2>/dev/null
      rm -f "$HOME/.cache/compose/run_service_acquire_images.cache."* 2>/dev/null
    fi
  }
  _fail() { echo -e "\n  ${RED}✗  ERREUR :${RESET}  $*" >&2; exit 1; }

  local USE_PV=0
  command -v pv &>/dev/null && USE_PV=1

  # ── Header ──────────────────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}${CYAN}━━━  arpol odoo staging  ━━━${RESET}"
  echo -e "  Input :   ${BOLD}${input}${RESET}"
  if [[ -n "$service_name" ]]; then
    echo -e "  Service : ${BOLD}${service_name}${RESET}"
  else
    echo -e "  Service : ${DIM}(auto-détection)${RESET}"
  fi

  # ════════════════════════════════════════════════════════════════════════════
  _step "Résolution du serveur"
  # ════════════════════════════════════════════════════════════════════════════
  local host
  host=$(resolve_ssh_host "$input") || _fail "Résolution SSH échouée pour '${input}'"
  _ok "Alias SSH : ${BOLD}${host}${RESET}"

  _log "Test de connexion SSH..."
  check_ssh_connection "$host"
  _ok "Connecté à '${host}'"

  # Setup staging dir
  local host_slug
  host_slug=$(echo "$host" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/-\+/-/g; s/^-\|-$//g')
  local staging_dir="$HOME/.local/share/arpol/staging/${host_slug}"
  mkdir -p "$staging_dir"
  local dump_zip="${staging_dir}/dump.zip"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Inspection du service distant"
  # ════════════════════════════════════════════════════════════════════════════
  _run_remote_inspect() {
    local svc="$1"
    local -a remote_args=("$svc")
    (( debug )) && remote_args+=(--debug)
    ssh -o BatchMode=yes "$host" bash -s -- "${remote_args[@]}" \
      < "$LIB_DIR/odoo_staging_info.sh"
  }

  _log "Exécution du script d'inspection sur '${host}'..."
  local info
  # Note : on ne propage pas l'exit code via `||` car le script distant peut
  # retourner ERROR=... avec code 1 — message qu'on veut conserver pour _fail.
  info=$(_run_remote_inspect "$service_name") || true
  if [[ -z "$info" ]]; then
    _fail "Script d'inspection distant échoué — vérifie SSH et Docker sur '${host}'"
  fi

  # Plusieurs services Odoo détectés à distance : choix interactif local
  local multi
  multi=$(echo "$info" | grep "^MULTIPLE_CANDIDATES=" | cut -d= -f2- || true)
  if [[ -n "$multi" ]]; then
    local -a cand_arr
    IFS=',' read -ra cand_arr <<< "$multi"
    if [[ ! -t 0 || ! -t 1 ]]; then
      _fail "Plusieurs services Odoo détectés (${multi}) — précise --service en mode non-interactif."
    fi
    {
      echo ""
      echo -e "  ${BOLD}Plusieurs services Odoo détectés sur '${host}' :${RESET}"
      local n=1
      for c in "${cand_arr[@]}"; do
        printf "    ${DIM}[%d]${RESET}  %s\n" "$n" "$c"
        n=$((n+1))
      done
      echo ""
    } >&2
    local choice
    while true; do
      printf "  Choix (1-%d) : " "${#cand_arr[@]}" >&2
      read -r choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#cand_arr[@]} )); then
        service_name="${cand_arr[$((choice-1))]}"
        break
      fi
      echo "  Entrée invalide." >&2
    done
    _ok "Service choisi : ${BOLD}${service_name}${RESET}"
    info=$(_run_remote_inspect "$service_name") || true
    if [[ -z "$info" ]]; then
      _fail "Script d'inspection distant échoué (2e tentative pour service '${service_name}')"
    fi
  fi

  # Service auto-détecté à distance (un seul candidat)
  local auto_detected
  auto_detected=$(echo "$info" | grep "^AUTO_DETECTED_SERVICE=" | cut -d= -f2- || true)
  if [[ -n "$auto_detected" ]]; then
    service_name="$auto_detected"
    _ok "Service détecté automatiquement : ${BOLD}${service_name}${RESET}"
  fi

  local remote_error
  remote_error=$(echo "$info" | grep "^ERROR=" | cut -d= -f2- || true)
  [[ -n "$remote_error" ]] && _fail "$remote_error"

  _gv() { echo "$info" | grep "^$1=" | head -1 | cut -d= -f2-; }

  local IMAGE IMAGE_ID LAYERS_HASH DB_NAME REPO_COUNT REMOTE_ADDONS_PATH
  IMAGE=$(_gv IMAGE)
  IMAGE_ID=$(_gv IMAGE_ID)
  LAYERS_HASH=$(_gv LAYERS_HASH)
  DB_NAME=$(_gv DB_NAME)
  REPO_COUNT=$(_gv REPO_COUNT); REPO_COUNT=${REPO_COUNT:-0}
  REMOTE_ADDONS_PATH=$(_gv ADDONS_PATH)

  [[ -n "$db_name_override" ]] && DB_NAME="$db_name_override"

  [[ -z "$IMAGE" ]]   && _fail "Image Odoo introuvable depuis le distant."
  [[ -z "$DB_NAME" ]] && _fail "Nom de DB introuvable. Précise --db <nom>."

  _ok "Image :   ${IMAGE}"
  _ok "DB :      ${DB_NAME}"
  _ok "Addons :  ${REPO_COUNT} dépôt(s) git"

  # Détermine le port local depuis la version Odoo dans l'image
  if [[ -z "$local_port" ]]; then
    local version
    version=$(echo "$IMAGE" | grep -oE '[0-9]+\.0' | head -1 | cut -d. -f1)
    if [[ -n "$version" ]]; then
      local_port="${version}069"
    else
      local_port="18069"
    fi
  fi
  _ok "Port :    ${local_port}"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Synchronisation locale des dépôts (${odoo_dir})"
  # ════════════════════════════════════════════════════════════════════════════
  mkdir -p "$odoo_dir"

  # Normalise une URL git en "host/path" (sans .git, sans schéma, sans user/token).
  # Gère :
  #   https://github.com/x/y.git
  #   https://user:token@github.com/x/y.git    (token GitHub intégré)
  #   git@github.com:x/y.git                   (SSH)
  #   ssh://git@github.com/x/y.git
  _normalize_git_url() {
    local u="$1"
    u="${u%.git}"
    # https?:// — strip optionnel user[:pass]@ avant le host
    if [[ "$u" =~ ^https?://([^/]+)/(.+)$ ]]; then
      local host_part="${BASH_REMATCH[1]}"
      local path_part="${BASH_REMATCH[2]}"
      # Supprime tout avant un éventuel '@' (user[:pass]@host)
      host_part="${host_part##*@}"
      echo "${host_part}/${path_part}"
    elif [[ "$u" =~ ^ssh://(.+)$ ]]; then
      local rest="${BASH_REMATCH[1]}"
      rest="${rest##*@}"  # strip user@
      # rest = "host/path" ou "host:port/path" → on veut "host/path"
      if [[ "$rest" =~ ^([^:/]+):[0-9]+/(.+)$ ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
      else
        echo "$rest"
      fi
    elif [[ "$u" =~ ^[^@]+@([^:]+):(.+)$ ]]; then
      # SCP-like : user@host:path
      echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    else
      echo "$u"
    fi
  }

  # Recherche d'un repo bare local dont l'origin matche (HTTPS ou SSH équivalents).
  # Convention : ~/Dev/Odoo/<name>/.git/ contient le bare repo.
  _find_local_repo_dir() {
    local target_remote="$1"
    local target_norm
    target_norm=$(_normalize_git_url "$target_remote")
    local d
    for d in "$odoo_dir"/*/.git; do
      [[ -d "$d" ]] || continue
      local ru ru_norm
      ru=$(git -C "$d" remote get-url origin 2>/dev/null) || continue
      ru_norm=$(_normalize_git_url "$ru")
      if [[ "$ru_norm" == "$target_norm" ]]; then
        echo "${d%/.git}"
        return 0
      fi
    done
    return 1
  }

  # Map repo_dest (server) → local_repo_dir (host) pour réécrire l'addons_path
  local repo_map_file="${staging_dir}/repo_dest_map.tmp"
  > "$repo_map_file"

  local i
  for (( i=0; i<REPO_COUNT; i++ )); do
    local r_remote r_branch r_name r_dest r_commit r_upstream
    r_remote=$(_gv "REPO_${i}_REMOTE")
    r_branch=$(_gv "REPO_${i}_BRANCH")
    r_name=$(_gv "REPO_${i}_NAME")
    r_dest=$(_gv "REPO_${i}_DEST")
    r_commit=$(_gv "REPO_${i}_COMMIT")
    r_upstream=$(_gv "REPO_${i}_UPSTREAM")
    [[ -z "$r_remote" ]] && continue

    _log "[$((i+1))/${REPO_COUNT}]  ${BOLD}${r_name}${RESET}  (branche: ${r_branch})"
    _log "         Remote : ${r_remote}"

    # 1. Recherche existante par origin URL
    local local_repo
    local local_name
    if local_repo=$(_find_local_repo_dir "$r_remote"); then
      local_name=$(basename "$local_repo")
      if [[ "$local_name" == "$r_name" ]]; then
        _ok "         Trouvé : ${local_repo}"
      else
        _ok "         Trouvé sous nom local '${local_name}' (serveur: '${r_name}') — addons_path adapté"
      fi
    else
      # 2. Clone neuf — on respecte la structure <name>/.git
      local_repo="${odoo_dir}/${r_name}"
      local_name="$r_name"
      if [[ -e "${local_repo}/.git" ]]; then
        _fail "Conflit : '${local_repo}/.git' existe mais ne matche pas l'origin distante. Vérifie ce dépôt manuellement."
      fi
      _log "         Clone bare → ${local_repo}/.git"
      mkdir -p "$local_repo"
      if ! git clone --bare --quiet "$r_remote" "${local_repo}/.git" 2>/dev/null; then
        # Fallback SSH pour les URLs github.com (utile pour les repos privés)
        local r_ssh=""
        if [[ "$r_remote" =~ ^https://github\.com/([^/]+)/(.+)$ ]]; then
          r_ssh="git@github.com:${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
        elif [[ "$r_remote" =~ ^https://([^/]+)/(.+)$ ]]; then
          r_ssh="git@${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
        fi
        if [[ -n "$r_ssh" ]]; then
          _warn "         Clone HTTPS échoué — tentative SSH : ${r_ssh}"
          if ! git clone --bare --quiet "$r_ssh" "${local_repo}/.git"; then
            rmdir "$local_repo" 2>/dev/null || true
            _fail "Clone échoué (HTTPS et SSH) : ${r_remote}"
          fi
        else
          rmdir "$local_repo" 2>/dev/null || true
          _fail "Clone échoué : ${r_remote}"
        fi
      fi
      _ok "         Cloné"
    fi

    local git_dir="${local_repo}/.git"

    # 3. Upstream
    if [[ -n "$r_upstream" && "$r_upstream" != "$r_remote" ]]; then
      local existing_upstream
      existing_upstream=$(git -C "$git_dir" remote get-url upstream 2>/dev/null || true)
      if [[ -z "$existing_upstream" ]]; then
        git -C "$git_dir" remote add upstream "$r_upstream" \
          && _ok "         Upstream ajouté : ${r_upstream}"
      elif [[ "$existing_upstream" != "$r_upstream" ]]; then
        _warn "         Upstream local (${existing_upstream}) ≠ distant (${r_upstream})"
      fi
    fi

    # 4. Fetch
    _log "         Fetch..."
    git -C "$git_dir" fetch --all --prune --quiet 2>/dev/null \
      || _warn "         Fetch échoué — on continue avec l'état local"

    # 5. Worktree
    local worktree_path="${local_repo}/${r_branch}"
    local wt_exists=0
    if git -C "$git_dir" worktree list --porcelain 2>/dev/null \
        | grep -qF "worktree ${worktree_path}"; then
      wt_exists=1
    elif [[ -d "$worktree_path" && -e "${worktree_path}/.git" ]]; then
      wt_exists=1
    fi

    if [[ $wt_exists -eq 0 ]]; then
      _log "         Création worktree ${r_branch}..."
      git -C "$git_dir" worktree add "$worktree_path" "$r_branch" 2>/dev/null \
        || git -C "$git_dir" worktree add "$worktree_path" "origin/${r_branch}" 2>/dev/null \
        || _fail "Création worktree '${r_branch}' impossible dans ${git_dir} — la branche existe-t-elle ?"
      _ok "         Worktree créé : ${worktree_path}"
    fi

    # 6. Vérification du commit
    if [[ -n "$r_commit" ]]; then
      local local_commit
      local_commit=$(git -C "$worktree_path" rev-parse HEAD 2>/dev/null || echo "")
      if [[ "$local_commit" == "$r_commit" ]]; then
        _ok "         Commit OK (${r_commit:0:8})"
      else
        # Modifs locales en cours ? → ABORT
        local dirty
        dirty=$(git -C "$worktree_path" status --porcelain 2>/dev/null || echo "")
        if [[ -n "$dirty" ]]; then
          echo "" >&2
          echo -e "  ${RED}✗  Modifications locales détectées dans :${RESET}" >&2
          echo "       ${worktree_path}" >&2
          echo "" >&2
          echo "  Le serveur est sur le commit ${r_commit:0:8} mais le worktree local a des" >&2
          echo "  modifications non commitées. Stash ou commit ces changements puis relance :" >&2
          echo "" >&2
          echo "    cd ${worktree_path}" >&2
          echo "    git status" >&2
          echo "    git stash       # ou git commit -am '...'" >&2
          echo "" >&2
          exit 1
        fi
        _log "         Commit local ${local_commit:0:8} ≠ distant ${r_commit:0:8} — checkout..."
        if git -C "$worktree_path" reset --hard "$r_commit" --quiet 2>/dev/null; then
          _ok "         Checkout OK (${r_commit:0:8})"
        else
          _warn "         Commit ${r_commit:0:8} introuvable localement (même après fetch)"
          _warn "         Le staging tournera sur un code différent du serveur"
        fi
      fi
    fi

    # Mémorise le mapping pour réécrire l'addons_path
    # Format : <r_dest>|<r_name>|<local_name>|<r_branch>
    echo "${r_dest}|${r_name}|${local_name}|${r_branch}" >> "$repo_map_file"
  done

  [[ $REPO_COUNT -eq 0 ]] && _warn "Aucun dépôt d'addons sur le distant — Odoo utilisera ses addons built-in"

  # ════════════════════════════════════════════════════════════════════════════
  _step "Vérification de l'image Docker"
  # ════════════════════════════════════════════════════════════════════════════
  local local_id
  local_id=$(docker image inspect "$IMAGE" --format '{{.Id}}' 2>/dev/null || true)

  _transfer_image() {
    local label="$1"
    local img_bytes
    img_bytes=$(ssh -o BatchMode=yes "$host" \
      "docker image inspect ${IMAGE} --format '{{.Size}}'" 2>/dev/null || echo "0")
    if [[ $USE_PV -eq 1 ]]; then
      ssh -o BatchMode=yes "$host" "docker save ${IMAGE} | gzip -1" \
        | pv -trb -N "image" ${img_bytes:+-s "$img_bytes"} \
        | docker load \
        || _fail "Transfert d'image échoué"
    else
      ssh -o BatchMode=yes "$host" "docker save ${IMAGE} | gzip -1" \
        | docker load \
        || _fail "Transfert d'image échoué"
    fi
    _ok "$label"
  }

  if [[ -z "$local_id" ]]; then
    _log "Image '${IMAGE}' absente localement — téléchargement depuis '${host}'..."
    _transfer_image "Image '${IMAGE}' chargée"
  elif [[ $force_reload_image -eq 1 ]]; then
    _log "Re-transfert forcé (--reload-image) depuis '${host}'..."
    _transfer_image "Image '${IMAGE}' mise à jour"
  else
    # Comparaison via le hash agrégé des layers (RootFS) — stable à travers
    # `docker save`/`load`, contrairement à .Id qui est recalculé après load.
    local local_layers_hash
    local_layers_hash=$(docker image inspect "$IMAGE" \
      --format '{{range .RootFS.Layers}}{{.}}{{"\n"}}{{end}}' 2>/dev/null \
      | md5sum | cut -d' ' -f1)
    if [[ -n "$LAYERS_HASH" && "$local_layers_hash" == "$LAYERS_HASH" ]]; then
      _ok "Image '${IMAGE}' à jour (contenu identique)"
    else
      _ok "Image '${IMAGE}' présente localement"
      _warn "Image locale ≠ distante (--reload-image pour synchroniser)"
    fi
  fi

  # ════════════════════════════════════════════════════════════════════════════
  _step "Dump distant via 'vps odoo dump'"
  # ════════════════════════════════════════════════════════════════════════════
  if [[ $force_reload -eq 0 && -f "$dump_zip" ]]; then
    local dump_size dump_age
    dump_size=$(du -sh "$dump_zip" 2>/dev/null | cut -f1 || echo "?")
    dump_age=$(date -r "$dump_zip" '+%Y-%m-%d %H:%M' 2>/dev/null || true)
    _ok "Dump existant réutilisé (--reload pour forcer)"
    _log "Fichier : ${dump_zip}"
    _log "Taille  : ${dump_size}  |  Date : ${dump_age}"
  else
    local _vps_dump_cmd="vps odoo dump <tmpfile>${service_name:+ -s ${service_name}} -d ${DB_NAME}"
    _log "Exécution sur '${host}' : ${_vps_dump_cmd}"
    _log "(BDD + filestore — peut prendre plusieurs minutes)"
    # vps odoo dump exige un fichier en argument (pas de stream).
    # On crée un tmp distant, on dump, on cat le contenu vers stdout, on rm.
    # Les logs de vps sont redirigés vers stderr pour ne pas polluer le ZIP.
    local remote_cmd
    remote_cmd="set -e; TMP=\$(mktemp -u /tmp/arpol-staging-XXXXXX.zip); \
trap 'rm -f \"\$TMP\"' EXIT; \
vps odoo dump \"\$TMP\" ${service_name:+-s ${service_name}} -d ${DB_NAME} >&2; \
cat \"\$TMP\""
    if [[ $USE_PV -eq 1 ]]; then
      ssh -o BatchMode=yes "$host" "$remote_cmd" \
        | pv -trb -N "backup" \
        > "$dump_zip" \
        || { rm -f "$dump_zip"; _fail "vps odoo dump a échoué — vérifie le service '${service_name}'"; }
    else
      ssh -o BatchMode=yes "$host" "$remote_cmd" \
        > "$dump_zip" \
        || { rm -f "$dump_zip"; _fail "vps odoo dump a échoué — vérifie le service '${service_name}'"; }
    fi
    local dump_size
    dump_size=$(du -sh "$dump_zip" 2>/dev/null | cut -f1 || echo "?")
    _ok "Dump téléchargé (${dump_size}) → ${dump_zip}"
  fi

  # ════════════════════════════════════════════════════════════════════════════
  _step "Restauration neutralisée + lancement Odoo"
  # ════════════════════════════════════════════════════════════════════════════

  # Construit l'addons_path local à partir du distant + remappage repos
  # Local : la structure est ~/Dev/Odoo/<repo>/<branch>/, donc pour chaque
  # chemin distant qui correspond à un repo, on injecte la branche dans le path.
  # Ex: serveur "/opt/odoo/auto/dev/Enterprise" → local "/opt/odoo/auto/dev/Enterprise/18.0"
  local -a AP_PATHS=()
  if [[ -n "$REMOTE_ADDONS_PATH" ]]; then
    local _p
    while IFS= read -r _p; do
      _p="${_p// /}"
      [[ -z "$_p" ]] && continue
      local mapped="$_p"
      if [[ -s "$repo_map_file" ]]; then
        local m_dest m_name m_local m_branch
        while IFS='|' read -r m_dest m_name m_local m_branch; do
          [[ -z "$m_dest" || -z "$m_name" || -z "$m_local" ]] && continue
          # m_dest est le path serveur (ex: /opt/odoo/auto/dev/Enterprise).
          # Sur le serveur le repo n'a pas de sous-dossier branche
          # (mount direct du worktree). En local on a <repo>/<branch>/.
          if [[ "$_p" == "$m_dest" || "$_p" == "$m_dest"/* ]]; then
            local rest="${_p#${m_dest}}"
            # En local les repos sont toujours ~/Dev/Odoo/<local>/<branch>/ (worktree).
            # On ignore le préfixe serveur (qui peut différer) et on reconstruit
            # depuis la base container locale /opt/odoo/auto/dev.
            # Si rest commence déjà par /<branch> (serveur utilise worktrees dans son path),
            # on le garde tel quel ; sinon on ajoute /<branch> avant rest.
            if [[ "$rest" == "/${m_branch}" || "$rest" == "/${m_branch}/"* ]]; then
              mapped="/opt/odoo/auto/dev/${m_local}${rest}"
            else
              mapped="/opt/odoo/auto/dev/${m_local}/${m_branch}${rest}"
            fi
            break
          fi
        done < "$repo_map_file"
      fi
      AP_PATHS+=("$mapped")
    done < <(tr ',' '\n' <<< "$REMOTE_ADDONS_PATH")
  fi

  # Ajout des --addon extra (placement interactif)
  local -a _extra_ct=()
  local -a _extra_local=()
  for addon_path in "${extra_addons[@]+"${extra_addons[@]}"}"; do
    if [[ ! -d "$addon_path" ]]; then
      _warn "--addon : '${addon_path}' n'existe pas, ignoré"
      continue
    fi
    local _name; _name=$(basename "$addon_path")
    # Pour le compose run, l'addon doit être accessible dans le conteneur.
    # Le mount existant ~/Dev/Odoo:/opt/odoo/auto/dev couvre les addons sous ~/Dev/Odoo.
    # Pour un addon hors de ~/Dev/Odoo, on demande à l'utilisateur de l'ajouter à compose.yml.
    local rel
    if [[ "$addon_path" == "$odoo_dir"/* ]]; then
      rel="${addon_path#${odoo_dir}/}"
      _extra_ct+=("/opt/odoo/auto/dev/${rel}")
    else
      _warn "--addon '${addon_path}' est hors de ${odoo_dir}"
      _warn "  Il ne sera pas accessible dans le conteneur sans modification de ${compose_dir}/compose.yml"
      continue
    fi
    _extra_local+=("$addon_path")
  done

  if [[ ${#_extra_ct[@]} -gt 0 && -t 0 && -t 1 ]]; then
    _show_ap() {
      echo ""
      echo -e "  ${BOLD}addons_path actuel :${RESET}"
      local _n=1
      for _p in "${AP_PATHS[@]}"; do
        printf "    ${DIM}[%d]${RESET}  %s\n" "$_n" "$_p"
        _n=$((_n + 1))
      done
      echo ""
    }

    echo ""
    echo -e "  ${BOLD}${CYAN}── Positionnement des addons supplémentaires ──${RESET}"
    local _ei
    for _ei in "${!_extra_ct[@]}"; do
      local _ct="${_extra_ct[$_ei]}"
      local _local="${_extra_local[$_ei]}"
      local _name; _name=$(basename "$_local")
      local _total=${#AP_PATHS[@]}

      _show_ap
      echo -e "  Placer : ${BOLD}${_name}${RESET}"
      echo -e "  Conteneur : ${_ct}"
      echo ""
      echo -e "  Position (1-$((_total + 1))) ou ${DIM}[d]${RESET} pour la fin (défaut)"
      echo ""

      local _done=0
      while [[ $_done -eq 0 ]]; do
        printf "  > "
        local _choice; read -r _choice
        _choice="${_choice:-d}"
        if [[ "$_choice" == "d" || "$_choice" == "D" ]]; then
          AP_PATHS+=("$_ct")
          _done=1
        elif [[ "$_choice" =~ ^[0-9]+$ ]]; then
          local _n="$_choice"
          local _max=$(( _total + 1 ))
          if (( _n >= 1 && _n <= _max )); then
            local _b=$((_n - 1))
            AP_PATHS=("${AP_PATHS[@]:0:$_b}" "$_ct" "${AP_PATHS[@]:$_b}")
            _done=1
          else
            echo "  Position invalide (1-${_max})"
          fi
        else
          echo "  Entre un numéro ou 'd'"
        fi
      done
    done
  elif [[ ${#_extra_ct[@]} -gt 0 ]]; then
    for _ei in "${!_extra_ct[@]}"; do
      AP_PATHS+=("${_extra_ct[$_ei]}")
    done
    _warn "Mode non-interactif : addons extra ajoutés en fin"
  fi

  # Concatène l'addons_path
  local full_addons_path=""
  for _p in "${AP_PATHS[@]+"${AP_PATHS[@]}"}"; do
    full_addons_path="${full_addons_path:+${full_addons_path},}${_p}"
  done

  _ok "addons_path : ${full_addons_path}"

  # Restauration : psql/pg_restore direct sur dev-postgres-1 (compose load reste
  # bloqué après le POST 200 du restore HTTP, vps n'a pas kal-shlib-core en local).
  if [[ $no_restore -eq 0 ]]; then
    require_cmd unzip

    local pg_container="dev-postgres-1"

    # 1. Postgres up si pas déjà
    if ! docker ps --format '{{.Names}}' | grep -q "^${pg_container}$"; then
      _log "Postgres absent, démarrage via 'compose up -d postgres'..."
      (
        cd "$compose_dir" || exit 1
        compose up -d postgres 2>&1 | sed 's/^/  /'
      ) || _fail "compose up postgres a échoué"
      # Attente courte que le container soit prêt
      local retries=20
      until docker exec "$pg_container" pg_isready -U postgres -q 2>/dev/null; do
        retries=$((retries - 1))
        [[ $retries -le 0 ]] && _fail "Postgres pas prêt après 20 tentatives"
        sleep 2
      done
    fi
    _ok "Postgres '${pg_container}' OK"

    # 2. Vérifie si la DB existe déjà (réutilisation ou recréation forcée)
    local _db_exists=0
    docker exec "$pg_container" psql -U postgres -Atc \
      "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" 2>/dev/null \
      | grep -q '^1$' && _db_exists=1 || true

    if [[ $_db_exists -eq 1 && $force_reload -eq 0 ]]; then
      _ok "DB '${DB_NAME}' existante réutilisée (--reload pour recréer)"
    else

    # 3. Drop + recreate la DB
    # WITH (FORCE) coupe les connexions actives avant le drop (PG13+).
    _log "Drop + create DB '${DB_NAME}'..."
    docker exec -i "$pg_container" psql -U postgres -c \
      "DROP DATABASE IF EXISTS \"${DB_NAME}\" WITH (FORCE);" >/dev/null 2>&1 || true
    docker exec -i "$pg_container" psql -U postgres -c \
      "CREATE DATABASE \"${DB_NAME}\" OWNER odoo;" >/dev/null \
      || _fail "Création de la DB '${DB_NAME}' a échoué"
    _ok "DB '${DB_NAME}' créée"

    # 4. Détecte le format du dump dans le ZIP
    local dump_entry
    dump_entry=$(unzip -l "$dump_zip" 2>/dev/null \
      | awk 'NF>=4 {print $NF}' \
      | grep -E '\.(sql|pgdump|dump)$' \
      | head -1)
    [[ -z "$dump_entry" ]] && _fail "Aucun fichier de dump trouvé dans '${dump_zip}' (.sql ou .pgdump attendu)"
    _log "Format dump : ${dump_entry}"

    # 4. Restore — en tant que `odoo` (owner de la DB), sinon Odoo runtime n'aura
    # pas les permissions sur les tables.
    _log "Restauration en cours (peut prendre plusieurs minutes)..."
    if [[ "$dump_entry" == *.pgdump || "$dump_entry" == *.dump ]]; then
      if [[ $USE_PV -eq 1 ]]; then
        local zip_size
        zip_size=$(stat -c %s "$dump_zip" 2>/dev/null || echo "0")
        unzip -p "$dump_zip" "$dump_entry" \
          | pv -trb -N "restore" ${zip_size:+-s "$zip_size"} \
          | docker exec -i "$pg_container" \
              pg_restore -U odoo -d "$DB_NAME" --no-owner --no-acl \
          2>&1 | grep -iE "^(error|fatal)" | sed 's/^/  [pg_restore] /' || true
      else
        unzip -p "$dump_zip" "$dump_entry" \
          | docker exec -i "$pg_container" \
              pg_restore -U odoo -d "$DB_NAME" --no-owner --no-acl \
          2>&1 | grep -iE "^(error|fatal)" | sed 's/^/  [pg_restore] /' || true
      fi
    else
      unzip -p "$dump_zip" "$dump_entry" \
        | docker exec -i "$pg_container" \
            psql -U odoo -d "$DB_NAME" -q \
        2>&1 | grep -iE "^(error|fatal)" | sed 's/^/  [psql] /' || true
    fi
    _ok "DB '${DB_NAME}' restaurée"

    # 5. Initialisation du charm (crée l'user postgres du service)
    # Nécessaire avant le GRANT et la recherche du filestore.
    local odoo_container
    odoo_container=$(docker ps -a --format '{{.Names}}' \
      --filter "label=com.docker.compose.service=${arpol_compose_service}" \
      --filter "label=com.docker.compose.project=dev" | head -1)
    if [[ -z "$odoo_container" ]]; then
      _log "Initialisation du charm '${arpol_compose_service}' (compose up --no-start)..."
      _arpol_retag_and_invalidate
      (
        cd "$compose_dir" || exit 1
        compose up --no-start --no-deps "$arpol_compose_service" 2>&1 | sed 's/^/  /'
      ) || _warn "compose up --no-start ${arpol_compose_service} a échoué"
      odoo_container=$(docker ps -a --format '{{.Names}}' \
        --filter "label=com.docker.compose.service=${arpol_compose_service}" \
        --filter "label=com.docker.compose.project=dev" | head -1)
    fi

    # 6. GRANT : l'user postgres du charm n'est pas propriétaire des tables restaurées.
    # Les tables du dump sont owned par 'odoo' (user du serveur distant), mais le charm
    # se connecte comme 'odoo-arpol-staging'. Sans ce GRANT, neutralize et le run final
    # échouent avec "permission denied".
    _log "GRANT privileges sur '${DB_NAME}' à '${arpol_compose_service}'..."
    local _grant_sql
    _grant_sql="GRANT ALL PRIVILEGES ON DATABASE \"${DB_NAME}\" TO \"${arpol_compose_service}\";"
    _grant_sql+=" GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO \"${arpol_compose_service}\";"
    _grant_sql+=" GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO \"${arpol_compose_service}\";"
    _grant_sql+=" GRANT ALL PRIVILEGES ON ALL FUNCTIONS IN SCHEMA public TO \"${arpol_compose_service}\";"
    docker exec -i "$pg_container" psql -U postgres -d "$DB_NAME" -c "$_grant_sql" >/dev/null 2>&1 \
      && _ok "Droits accordés à '${arpol_compose_service}'" \
      || _warn "GRANT incomplet (user '${arpol_compose_service}' peut-être absent)"

    # 7. Suppression des séquences de signaling présentes dans le dump de prod.
    # Odoo les crée via CREATE SEQUENCE (sans IF NOT EXISTS) au démarrage — si elles
    # existent déjà, il crashe avec CRITICAL DuplicateTable et la DB n'est pas chargée.
    docker exec -i "$pg_container" psql -U postgres -d "$DB_NAME" -c \
      "DROP SEQUENCE IF EXISTS base_registry_signaling; DROP SEQUENCE IF EXISTS base_cache_signaling;" \
      >/dev/null 2>&1 || true

    # 8. Filestore : extraire dans le mount /var/lib/odoo (bind ou volume).
    # On utilise `grep -c` au lieu de `grep -q` pour éviter SIGPIPE sur unzip
    # (avec `set -o pipefail`, SIGPIPE = exit 141 fait échouer le pipe).
    local has_filestore
    has_filestore=$(unzip -l "$dump_zip" 2>/dev/null | grep -c "filestore/" || true)
    if [[ "${has_filestore:-0}" -gt 0 ]]; then
      _log "Extraction du filestore..."

      local fs_dir=""
      local fs_volume=""
      if [[ -n "$odoo_container" ]]; then
        fs_dir=$(docker inspect "$odoo_container" \
          --format '{{range .Mounts}}{{if and (eq .Type "bind") (eq .Destination "/var/lib/odoo")}}{{.Source}}{{end}}{{end}}' 2>/dev/null)
        if [[ -z "$fs_dir" ]]; then
          fs_volume=$(docker inspect "$odoo_container" \
            --format '{{range .Mounts}}{{if and (eq .Type "volume") (eq .Destination "/var/lib/odoo")}}{{.Name}}{{end}}{{end}}' 2>/dev/null)
        fi
      fi

      if [[ -n "$fs_dir" && -d "$fs_dir" && -w "$fs_dir" ]]; then
        # Le dump stocke filestore/<hash>/... mais Odoo attend filestore/<db>/<hash>/...
        local _fs_target="${fs_dir}/filestore/${DB_NAME}"
        mkdir -p "$_fs_target"
        (
          cd "$_fs_target" || exit 1
          unzip -o "$dump_zip" "filestore/*" >/dev/null 2>&1
          if [[ -d filestore ]]; then
            cp -rp filestore/. .
            rm -rf filestore
          fi
        ) && _ok "Filestore extrait dans ${_fs_target}" \
          || _warn "Extraction filestore a échoué"
      elif [[ -n "$fs_volume" ]]; then
        docker run --rm \
          -v "${fs_volume}:/dest" \
          -v "${dump_zip}:/dump.zip:ro" \
          alpine sh -c "mkdir -p /dest/filestore/${DB_NAME} && cd /dest/filestore/${DB_NAME} && unzip -o /dump.zip 'filestore/*' && if [ -d filestore ]; then cp -rp filestore/. . && rm -rf filestore; fi" \
          >/dev/null 2>&1 \
          && _ok "Filestore extrait dans le volume '${fs_volume}' (${DB_NAME})" \
          || _warn "Extraction filestore via container temporaire a échoué"
      else
        _warn "Mount /var/lib/odoo introuvable — filestore non extrait"
      fi
    fi

    # 9. Neutralisation : odoo a une sous-commande dédiée 'odoo neutralize -d <db>'
    # Le doodba entrypoint n'ajoute pas 'odoo' devant — on doit le passer explicitement.
    _log "Neutralisation : 'compose run --rm ${arpol_compose_service} odoo neutralize -d ${DB_NAME}'..."
    _arpol_retag_and_invalidate
    local _neutralize_rc=0
    (
      cd "$compose_dir" || exit 1
      compose run --rm "$arpol_compose_service" odoo neutralize -d "$DB_NAME" 2>&1 \
        | grep -vE 'INFO odoo|^[[:space:]]*$' \
        | sed 's/^/  /'
    ) || _neutralize_rc=$?
    if [[ $_neutralize_rc -ne 0 ]]; then
      _warn "Neutralisation : code de sortie non zéro (vérifie les logs)"
    else
      _ok "DB '${DB_NAME}' neutralisée"
    fi

    fi # end if db not reused

    # list_dbs() filtre par datdba=current_user : sans ce ALTER, seul 'odoo-arpol-staging'
    # (DB créée par le charm) est visible → monodb erroné → 500 sur toutes les routes.
    docker exec -i "$pg_container" psql -U postgres -c \
      "ALTER DATABASE \"${DB_NAME}\" OWNER TO \"${arpol_compose_service}\";" \
      >/dev/null 2>&1 \
      && _ok "Propriétaire DB '${DB_NAME}' → '${arpol_compose_service}'" \
      || _warn "ALTER DATABASE OWNER a échoué"

  else
    _log "Skip restauration (--no-restore)"
  fi

  # ── Récap avant le run final ────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}${GREEN}━━━  Staging prêt — démarrage Odoo  ━━━${RESET}"
  echo ""
  echo -e "  ${BOLD}URL :${RESET}        http://localhost:${local_port}"
  echo -e "  ${BOLD}DB :${RESET}         ${DB_NAME}  (neutralisée)"
  echo -e "  ${DIM}Ctrl+C pour arrêter Odoo et libérer le port${RESET}"
  echo ""
  echo -e "${BOLD}${CYAN}── Logs Odoo ──${RESET}"
  echo ""

  # Libère le port si un conteneur l'occupe déjà.
  local _port_owner
  _port_owner=$(docker ps --format '{{.Names}}\t{{.Ports}}' \
    | awk -v p="0.0.0.0:${local_port}->" '$0 ~ p {print $1}' | head -1)
  if [[ -n "$_port_owner" ]]; then
    _log "Port ${local_port} occupé par '${_port_owner}' — arrêt..."
    docker stop "$_port_owner" >/dev/null 2>&1 \
      && _ok "Conteneur '${_port_owner}' arrêté" \
      || _warn "Impossible d'arrêter '${_port_owner}'"
  fi

  # Lancement Odoo en mode attaché : les logs s'affichent directement dans
  # ce terminal et Ctrl+C arrête le container (compose run --rm le retire).
  cd "$compose_dir" || _fail "Impossible de cd dans ${compose_dir}"
  _arpol_retag_and_invalidate
  exec compose run --rm --remove-orphans \
    -p "${local_port}:8069" \
    "$arpol_compose_service" \
    --addons-path="${full_addons_path}" \
    --log-level=debug \
    --dev=xml,qweb,werkzeug,reload \
    --db-filter="^${DB_NAME}$" \
    -d "${DB_NAME}"
}
