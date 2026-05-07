#!/usr/bin/env bash
# ssh_resolve.sh — Résolution d'un identifiant serveur en alias SSH
# Sourced from odoo_staging.sh — utilise les couleurs/log de utils.sh.

# resolve_ssh_host <input>
#   Résout n'importe quel format (alias, FQDN, IP, sous-domaine) en alias
#   défini dans ~/.ssh/config. Si plusieurs candidats, demande à l'utilisateur.
#   Imprime l'alias retenu sur stdout.
#   Retourne 1 si aucun candidat trouvé.
resolve_ssh_host() {
  local input="$1"
  local cfg="$HOME/.ssh/config"

  [[ -z "$input" ]] && return 1
  [[ -f "$cfg" ]] || { echo "${RED}✗${RESET}  ~/.ssh/config introuvable" >&2; return 1; }

  # Parse les blocs Host/HostName : "alias|hostname"
  local pairs
  pairs=$(awk '
    BEGIN { IGNORECASE=1 }
    /^[[:space:]]*Host[[:space:]]/ {
      for (i=2; i<=NF; i++) {
        if ($i !~ /[*?!]/) {
          for (j=0; j<n_aliases; j++) print aliases[j] "|" hostname
          n_aliases=0
          delete aliases
        }
      }
      n_aliases=0
      for (i=2; i<=NF; i++) if ($i !~ /[*?!]/) aliases[n_aliases++]=$i
      hostname=""
      next
    }
    /^[[:space:]]*HostName[[:space:]]/ {
      hostname=$2
      next
    }
    END {
      for (j=0; j<n_aliases; j++) print aliases[j] "|" hostname
    }
  ' "$cfg")

  # Construction de la liste de candidats
  local -a exact_alias=()
  local -a exact_host=()
  local -a suffix_host=()
  local -a ip_match=()

  local input_ip=""
  if [[ "$input" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    input_ip="$input"
  fi

  local input_lc="${input,,}"

  while IFS='|' read -r alias hostname; do
    [[ -z "$alias" ]] && continue
    local alias_lc="${alias,,}"
    local host_lc="${hostname,,}"

    # 1. Match alias exact
    if [[ "$alias_lc" == "$input_lc" ]]; then
      exact_alias+=("$alias")
      continue
    fi

    # 2. Match HostName exact
    if [[ -n "$hostname" && "$host_lc" == "$input_lc" ]]; then
      exact_host+=("$alias")
      continue
    fi

    # 3. HostName en suffixe (sous-domaine)
    #    "demeter.arpol.fr" matche un Host avec HostName="arpol.fr"
    if [[ -n "$hostname" && "$input_lc" == *.${host_lc} ]]; then
      suffix_host+=("$alias")
      continue
    fi

    # 4. IP match : si input est une IP, résoud le HostName et compare
    if [[ -n "$input_ip" && -n "$hostname" ]]; then
      local resolved
      resolved=$(getent hosts "$hostname" 2>/dev/null | awk '{print $1; exit}')
      if [[ "$resolved" == "$input_ip" ]]; then
        ip_match+=("$alias")
      fi
    fi
  done <<< "$pairs"

  # Sélection par ordre de priorité
  local -a candidates=()
  if [[ ${#exact_alias[@]} -gt 0 ]]; then
    candidates=("${exact_alias[@]}")
  elif [[ ${#exact_host[@]} -gt 0 ]]; then
    candidates=("${exact_host[@]}")
  elif [[ ${#suffix_host[@]} -gt 0 ]]; then
    candidates=("${suffix_host[@]}")
  elif [[ ${#ip_match[@]} -gt 0 ]]; then
    candidates=("${ip_match[@]}")
  fi

  # Aucun candidat
  if [[ ${#candidates[@]} -eq 0 ]]; then
    {
      echo -e "${RED}✗${RESET}  Aucun Host correspondant à '${input}' trouvé dans ~/.ssh/config."
      echo ""
      echo "  Hosts définis :"
      awk 'BEGIN{IGNORECASE=1} /^[[:space:]]*Host[[:space:]]/ {for (i=2;i<=NF;i++) if ($i !~ /[*?!]/) print "    • " $i}' "$cfg" \
        | sort -u | head -30
    } >&2
    return 1
  fi

  # Un seul candidat
  if [[ ${#candidates[@]} -eq 1 ]]; then
    echo "${candidates[0]}"
    return 0
  fi

  # Plusieurs candidats : demande interactive
  if [[ ! -t 0 || ! -t 1 ]]; then
    {
      echo -e "${RED}✗${RESET}  Plusieurs Hosts matchent '${input}' :"
      printf "    • %s\n" "${candidates[@]}"
      echo "  (Mode non-interactif — impossible de choisir.)"
    } >&2
    return 1
  fi

  {
    echo ""
    echo -e "  ${BOLD}Plusieurs Hosts matchent '${input}' :${RESET}"
    local n=1
    for c in "${candidates[@]}"; do
      printf "    ${DIM}[%d]${RESET}  %s\n" "$n" "$c"
      n=$((n+1))
    done
    echo ""
  } >&2

  local choice
  while true; do
    printf "  Choix (1-%d) : " "${#candidates[@]}" >&2
    read -r choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#candidates[@]} )); then
      echo "${candidates[$((choice-1))]}"
      return 0
    fi
    echo "  Entrée invalide." >&2
  done
}
