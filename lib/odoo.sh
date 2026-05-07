#!/usr/bin/env bash
# odoo.sh — "arpol odoo" subcommand

cmd_odoo() {
  local subcmd="${1:-}"
  case "$subcmd" in
    describe) shift; odoo_describe "$@" ;;
    staging)
      shift
      # shellcheck source=lib/odoo_staging.sh
      source "$LIB_DIR/odoo_staging.sh"
      odoo_staging "$@"
      ;;
    --help|-h|"") _odoo_usage ;;
    *)
      error "Unknown odoo subcommand: '$subcmd'"
      _odoo_usage >&2
      exit 1
      ;;
  esac
}

_odoo_usage() {
  cat << EOF
${BOLD}arpol odoo${RESET} — Inspect and manage Odoo services on remote servers

${BOLD}Usage:${RESET}
  arpol odoo <subcommand> [options]

${BOLD}Subcommands:${RESET}
  describe <host>    Describe the complete Odoo installation on a remote SSH host
  staging  <input>   Déploie en local une copie neutralisée d'un service Odoo distant
                     <input> = alias SSH / FQDN / IP / sous-domaine (résolu via ~/.ssh/config)

Run ${BOLD}arpol odoo <subcommand> --help${RESET} for details.
EOF
}

_odoo_describe_usage() {
  cat << EOF
${BOLD}arpol odoo describe${RESET} — Describe a remote Odoo installation

${BOLD}Usage:${RESET}
  arpol odoo describe <ssh-host> [options]

${BOLD}Arguments:${RESET}
  <ssh-host>              SSH host alias (from ~/.ssh/config) or user@hostname

${BOLD}Options:${RESET}
  -s, --service <name>    Docker service/container name to target
                          (default: tries 'odoo', then auto-detects if absent)
  -c, --compact           Compact report: OS, hostname, RAM, container info, addon repos
  -o, --output <file>     Save the report to a plain-text file (ANSI codes stripped)
  -h, --help              Show this help

${BOLD}What is collected (full report):${RESET}
  • Server: OS, kernel, CPU, RAM, disk
  • Docker Engine and Compose versions
  • Odoo container: image, ports, volumes, environment, resource limits
  • Docker Compose project file
  • Odoo configuration (odoo.conf from inside the container)
  • Git repositories in addon bind-mount directories
  • PostgreSQL container and version
  • Reverse proxy (Nginx / Traefik) configuration
  • SSL certificates

${BOLD}Examples:${RESET}
  arpol odoo describe my-server
  arpol odoo describe my-server --service odoo16
  arpol odoo describe my-server --compact
  arpol odoo describe prod --output arch-prod.txt
EOF
}

odoo_describe() {
  local host=""
  local service_name=""
  local output_file=""
  local compact=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --service|-s) service_name="$2"; shift 2 ;;
      --output|-o)  output_file="$2";  shift 2 ;;
      --compact|-c) compact=1;         shift ;;
      --help|-h)    _odoo_describe_usage; return 0 ;;
      -*)           error "Unknown option: $1"; exit 1 ;;
      *)            host="$1"; shift ;;
    esac
  done

  if [[ -z "$host" ]]; then
    error "SSH host is required."
    _odoo_describe_usage
    exit 1
  fi

  require_cmd ssh

  info "Checking SSH connection to '${host}'..."
  check_ssh_connection "$host"
  success "Connected to '${host}'"

  local remote_script
  local svc_label="${service_name:-${DIM}(auto-detect)${RESET}}"
  if [[ $compact -eq 1 ]]; then
    remote_script="$LIB_DIR/odoo_describe_compact.sh"
    info "Gathering compact report (service: ${BOLD}${svc_label}${RESET})..."
  else
    remote_script="$LIB_DIR/odoo_describe.sh"
    info "Gathering full architecture report (service: ${BOLD}${svc_label}${RESET})..."
  fi
  echo ""

  if [[ ! -f "$remote_script" ]]; then
    error "Remote script not found: $remote_script"
    exit 1
  fi

  if [[ -n "$output_file" ]]; then
    ssh -o BatchMode=yes "$host" bash -s -- "$service_name" < "$remote_script" \
      | tee >(sed 's/\x1B\[[0-9;]*[mK]//g; s/\x1B\[[0-9;]*m//g' > "$output_file")
    echo ""
    success "Report saved to: ${output_file}"
  else
    ssh -o BatchMode=yes "$host" bash -s -- "$service_name" < "$remote_script"
  fi
}
