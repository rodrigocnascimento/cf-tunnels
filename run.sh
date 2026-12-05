#!/usr/bin/env bash
set -euo pipefail

# cftunnel — per-subdomain tunnel manager (one YAML per tunnel)
# Source code lives in lib/*.sh — this file is the entry-point dispatcher.

# ===== Config ================================================================
# Current-user paths only (CFTUNNEL-020). Never borrow another user's home,
# runtime directory, or D-Bus session; cross-user RUN_USER is rejected.
HOME_DIR="${HOME:-}"
if [[ -z "$HOME_DIR" ]]; then
	HOME_DIR="$(getent passwd "$EUID" | cut -d: -f6 2>/dev/null || true)"
fi
CLOUDFLARED_BIN="$(command -v cloudflared || true)"
ZONE=""
BASE_DIR="$HOME_DIR/.cloudflared"
SYSTEMD_TPL="${XDG_CONFIG_HOME:-$HOME_DIR/.config}/systemd/user/cloudflared@.service"
DEFAULT_ZONE_FILE="$HOME_DIR/.cloudflared/.default_zone"

# ===== Source modules (dependency order) =====================================
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/dns.sh"
source "$SCRIPT_DIR/lib/cloudflared.sh"
source "$SCRIPT_DIR/lib/zone.sh"
source "$SCRIPT_DIR/lib/service.sh"
source "$SCRIPT_DIR/lib/service-install.sh"
source "$SCRIPT_DIR/lib/service-probe.sh"
source "$SCRIPT_DIR/lib/service-readiness.sh"
source "$SCRIPT_DIR/lib/service-launcher.sh"
source "$SCRIPT_DIR/lib/service-ops.sh"
source "$SCRIPT_DIR/lib/tunnel.sh"
source "$SCRIPT_DIR/lib/contracts.sh"
source "$SCRIPT_DIR/lib/health.sh"
source "$SCRIPT_DIR/lib/zone-remove.sh"
source "$SCRIPT_DIR/lib/tui-runtime.sh"
source "$SCRIPT_DIR/lib/upgrade.sh"

# Heavy publication/staging modules loaded lazily for cloudflared-update.
load_service_boundary() {
	source "$SCRIPT_DIR/lib/service-transaction.sh"
	source "$SCRIPT_DIR/lib/service-install-stage.sh"
	source "$SCRIPT_DIR/lib/service-update.sh"
}

# ===== Help text =============================================================
print_usage() {
	cat <<USAGE
Usage:
  $0 [global options] <command> [command options]

Global options:
  --zone NAME     Operate within a specific zone (can appear anywhere)
  --all-zones     Read local inventory across every registered zone (list/health only)
  --output FORMAT  Output format: text (default) or json
  --version       Show the cftunnel version and exit

Commands:
  add           --hostname FQDN --type (ssh|http|tcp) --service URL [--name NAME] [--origin-server-name NAME] [--no-tls-verify|--verify-tls] [--no-dns] [--plan|--yes]
  hostname remove --hostname FQDN [--plan|--yes]
  remove        --name NAME
  start|stop|status|logs   --name NAME
  list          List local hostname routes in the active zone (or all zones if none)
  health        Check local tunnel configuration, user systemd, and DNS state
  service check Check per-user systemd readiness [--refresh] [--output text|json]
  capabilities  Show supported machine-readable contract operations
  tui-dev       Launch the checkout's operational Ink/Bun TUI
  tui           Launch the installed production TUI (bundled runtime)
  log           Query local structured activity events
  version       Show the cftunnel version and exit
  upgrade       Update cftunnel itself to the latest release
  uninstall     Remove cftunnel from your user account (interactive or with flags)
  cloudflared-update  Update the managed cloudflared to the latest version (no sudo)
  zone          Manage persistent default zone and authentication

Zone commands:
	zone list             List registered local zones and their contract state
  zone use <name>     Register a zone and set it as the default (persistent)
  zone current        Show the current default zone
  zone unset          Clear the default zone
  zone login          Authenticate and bind a credential to the active zone
  zone remove <domain>  Delete a zone: tunnels, DNS, units, files, credentials
                      [--plan] previews it, otherwise type the zone name to
                      confirm, [--yes] skips only the confirmation

  You can also use: cftunnel --zone <name> --persist

Examples:
  cftunnel --zone example.com start --name example-com-http
  cftunnel start --name api --zone example.net
  cftunnel --zone example.com list
  cftunnel add --hostname ssh.example.com --type ssh --service ssh://localhost:22 --name ssh-config --zone example.com
  cftunnel --version
  cftunnel upgrade
  cftunnel cloudflared-update

  # Zone workflow
  cftunnel zone use example.com
  cftunnel zone login              # saves cert to zones/example.com/
  cftunnel list                    # uses example.com by default
  cftunnel --zone example.net list  # temporary override
USAGE
}

tui_dev_preflight() {
	command -v bun >/dev/null 2>&1 || die "TUI development requires Bun 1.3.0 or newer; install Bun and run 'bun install' in packages/tui"
	local bun_version
	bun_version="$(bun --version 2>/dev/null || true)"
	if [[ -z "$bun_version" || "$(printf '%s\n%s\n' "1.3.0" "$bun_version" | sort -V | head -n1)" != "1.3.0" ]]; then
		die "TUI development requires Bun 1.3.0 or newer (found '${bun_version:-unknown}')"
	fi

	local tui_dir="$SCRIPT_DIR/packages/tui" tui_entry="$SCRIPT_DIR/packages/tui/src/index.tsx"
	[[ -f "$tui_entry" && -f "$tui_dir/package.json" && -f "$tui_dir/bun.lock" ]] || die "TUI source package is incomplete; use a complete source checkout"
	[[ -f "$tui_dir/node_modules/ink/package.json" && -f "$tui_dir/node_modules/react/package.json" ]] || die "TUI dependencies are missing; run 'cd $tui_dir && bun install'"

	local cli_version tui_version
	cli_version="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")"
	tui_version="$(sed -nE 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$tui_dir/package.json" | head -n1)"
	[[ -n "$cli_version" && "$cli_version" == "$tui_version" ]] || die "TUI package version '${tui_version:-unknown}' does not match cftunnel '$cli_version'; update or reinstall the checkout"
	"$SCRIPT_DIR/run.sh" capabilities --output json >/dev/null 2>&1 || die "this cftunnel checkout does not provide a usable JSON contract for the TUI"

	if [[ "${CFTUNNEL_TUI_TEST_MODE:-}" != "1" ]]; then
		[[ -t 0 && -t 1 ]] || die "TUI development requires an interactive terminal; run 'cftunnel tui-dev' directly in a terminal"
		[[ "${TERM:-}" != "dumb" ]] || die "TUI development requires a terminal with ANSI screen support (TERM must not be dumb)"
		local columns
		columns="$(tput cols 2>/dev/null || printf 0)"
		if [[ "$columns" =~ ^[0-9]+$ && "$columns" -gt 0 && "$columns" -lt 60 ]]; then
			die "TUI development needs at least 60 terminal columns (found $columns)"
		fi
	fi
}

run_tui_runtime() {
	local runtime="$SCRIPT_DIR/packages/tui/dist/cftunnel-runtime"
	local mode="${1:-}" source_entry="$SCRIPT_DIR/packages/tui/src/index.tsx"
	# In a source checkout with no compiled artifact, allow local development to
	# exercise the logger through Bun. Release bundles always use the verified,
	# self-contained runtime, even when Bun happens to be installed on the host.
	if [[ "$mode" == "log" && ! -e "$runtime" && ! -L "$runtime" && ! -e "$runtime.manifest.json" && -e "$SCRIPT_DIR/.git" && -f "$source_entry" && -x "$(command -v bun 2>/dev/null || true)" && -f "$SCRIPT_DIR/packages/tui/node_modules/ink/package.json" && -f "$SCRIPT_DIR/packages/tui/node_modules/react/package.json" ]]; then
		shift
		CFTUNNEL_RUNTIME_MODE=log CFTUNNEL_BIN="$SCRIPT_DIR/run.sh" exec bun run "$source_entry" log "$@"
	fi
	verify_cftunnel_runtime "$SCRIPT_DIR" "$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")" || exit 1
	if [[ "$mode" == "tui" ]]; then
		[[ -t 0 && -t 1 ]] || die "the production TUI requires an interactive terminal; run 'cftunnel tui' directly in a terminal"
		[[ "${TERM:-}" != "dumb" ]] || die "the production TUI requires ANSI terminal support (TERM must not be dumb)"
		local columns
		columns="$(tput cols 2>/dev/null || printf 0)"
		if [[ "$columns" =~ ^[0-9]+$ && "$columns" -gt 0 && "$columns" -lt 60 ]]; then
			die "the production TUI needs at least 60 terminal columns (found $columns)"
		fi
		local capabilities
		capabilities="$("$SCRIPT_DIR/run.sh" capabilities --output json 2>/dev/null)" || die "this cftunnel installation cannot provide the TUI contract; reinstall the complete package"
		jq -e '.schema_version == 1 and .operation == "capabilities" and .ok == true and .data.operations["zone.list"].json == true and .data.operations["tunnel.list"].json == true and .data.operations["tunnel.health"].json == true' <<< "$capabilities" >/dev/null || die "this cftunnel installation has an incompatible TUI contract; upgrade cftunnel"
	fi
	CFTUNNEL_RUNTIME_MODE="$mode" CFTUNNEL_BIN="$SCRIPT_DIR/run.sh" exec "$runtime" "$@"
}

# ===== Argument parser =======================================================

# First pass: extract global options from anywhere in the command line.
ARGS=("$@")
PERSIST_ZONE=false
ALL_ZONES=false
OUTPUT_FORMAT="text"
OUTPUT_FORMAT_SET=false
current_default=""

declare -a CLEAN_ARGS=()
i=0
while [[ $i -lt ${#ARGS[@]} ]]; do
    arg="${ARGS[$i]}"
    case "$arg" in
        --zone)
            if [[ $((i+1)) -lt ${#ARGS[@]} ]]; then
                ZONE="${ARGS[$((i+1))]}"
                ((i+=2)) || true
            else
                die "--zone requires a value"
            fi
            ;;
        --persist)
            PERSIST_ZONE=true
            ((i++)) || true
            ;;
		--all-zones)
			ALL_ZONES=true
			((i++)) || true
			;;
        --output)
            if [[ $((i+1)) -lt ${#ARGS[@]} ]]; then
                OUTPUT_FORMAT="${ARGS[$((i+1))]}"
                OUTPUT_FORMAT_SET=true
                ((i+=2)) || true
            else
                die "--output requires a value"
            fi
            ;;
        *)
            CLEAN_ARGS+=("$arg")
            ((i++)) || true
            ;;
    esac
done

set -- "${CLEAN_ARGS[@]}"

case "$OUTPUT_FORMAT" in
text|json) ;;
*) die "--output must be 'text' or 'json'" ;;
esac

cmd="${1:-}"
shift || true

case "$cmd" in
version | --version)
	[[ $# -eq 0 ]] || die "'$cmd' does not accept arguments"
	print_cftunnel_version
	exit 0
	;;
upgrade)
	op_upgrade "$@"
	exit 0
	;;
uninstall)
	[[ -f "$SCRIPT_DIR/uninstall.sh" ]] || die "uninstall.sh is missing from this installation: $SCRIPT_DIR"
	exec bash "$SCRIPT_DIR/uninstall.sh" "$@"
	;;
	esac

case "$cmd" in
capabilities)
	[[ $# -eq 0 ]] || die "'capabilities' does not accept arguments"
	op_capabilities
	exit 0
	;;
service)
	[[ "${1:-}" == "check" ]] || die "Usage: cftunnel service check [--refresh] [--output text|json]"
	shift
	SERVICE_CHECK_REFRESH=false
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--refresh) SERVICE_CHECK_REFRESH=true ;;
		*) die "Usage: cftunnel service check [--refresh] [--output text|json]" ;;
		esac
		shift
	done
	op_service_check "$SERVICE_CHECK_REFRESH"
	exit 0
	;;
tui-dev)
	[[ $# -eq 0 ]] || die "'tui-dev' does not accept arguments"
	tui_dev_preflight
	tui_entry="$SCRIPT_DIR/packages/tui/src/index.tsx"
	[[ -f "$tui_entry" ]] || die "TUI development entry point is missing: $tui_entry"
	CFTUNNEL_RUNTIME_MODE=tui CFTUNNEL_BIN="$SCRIPT_DIR/run.sh" exec bun run "$tui_entry"
	;;
tui)
	[[ $# -eq 0 ]] || die "'tui' does not accept arguments"
	run_tui_runtime tui
	;;
log)
	# The first pass consumes these global flags; the logger needs the same
	# values for context/filtering and for an explicitly requested output format.
	[[ -z "$ZONE" ]] || set -- "$@" --zone "$ZONE"
	[[ "$OUTPUT_FORMAT_SET" == false ]] || set -- "$@" --output "$OUTPUT_FORMAT"
	run_tui_runtime log "$@"
	;;
esac

NAME=""
TUNNEL_HOSTNAME=""
TYPE=""
SERVICE=""
NO_DNS=false
ADD_PLAN=false
ADD_YES=false
ORIGIN_SERVER_NAME=""
TLS_VERIFY=true
TLS_VERIFY_SET=false
REMOVE_HOSTNAME=""
REMOVE_PLAN=false
REMOVE_YES=false

parse_add_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--hostname | --type | --service | --name | --origin-server-name)
			[[ $# -ge 2 ]] || die "$1 requires a value"
			case "$1" in
			--hostname) TUNNEL_HOSTNAME="$2" ;;
			--type) TYPE="$2" ;;
			--service) SERVICE="$2" ;;
			--name) NAME="$2" ;;
			--origin-server-name) ORIGIN_SERVER_NAME="$2" ;;
			esac
			shift 2
			;;
		--no-dns) NO_DNS=true; shift ;;
		--no-tls-verify) [[ "$TLS_VERIFY_SET" == false ]] || die "choose only one of --no-tls-verify or --verify-tls"; TLS_VERIFY=false; TLS_VERIFY_SET=true; shift ;;
		--verify-tls) [[ "$TLS_VERIFY_SET" == false ]] || die "choose only one of --no-tls-verify or --verify-tls"; TLS_VERIFY=true; TLS_VERIFY_SET=true; shift ;;
		--plan) ADD_PLAN=true; shift ;;
		--yes) ADD_YES=true; shift ;;
		-h | --help) print_usage; exit 0 ;;
		*) echo "unknown flag: $1"; print_usage; exit 1 ;;
		esac
	done
}

parse_hostname_remove_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--hostname) [[ $# -ge 2 ]] || die "--hostname requires a value"; REMOVE_HOSTNAME="$2"; shift 2 ;;
		--plan) REMOVE_PLAN=true; shift ;;
		--yes) REMOVE_YES=true; shift ;;
		-h | --help) print_usage; exit 0 ;;
		*) die "unknown hostname remove flag: $1" ;;
		esac
	done
}

if [[ -n "$ZONE" ]]; then
	ZONE="$(validate_zone_name "$ZONE")" || exit 1
fi

if [[ "$ALL_ZONES" == true && -n "$ZONE" ]]; then
	die "--all-zones cannot be combined with --zone"
fi
if [[ "$ALL_ZONES" == true && "$cmd" != list && "$cmd" != health ]]; then
	die "--all-zones is only supported by list and health"
fi

# Load default/persistent zone
if [[ -z "$ZONE" && "$ALL_ZONES" == false ]]; then
	DEFAULT="$(load_default_zone)" || exit 1
	if [[ -n "$DEFAULT" ]]; then
		ZONE="$DEFAULT"
	fi
fi

# Parse and validate add input before persistence prompts or any other
# external/privileged side effect.
if [[ "$cmd" == "add" ]]; then
	parse_add_args "$@"
	validate_add_input
fi

if [[ "$cmd" == "hostname" && "${1:-}" == "remove" ]]; then
	shift
	parse_hostname_remove_args "$@"
fi

if [[ -n "$ZONE" && "$PERSIST_ZONE" == true ]]; then
	current_default="$(load_default_zone)" || exit 1
	ZONE="$(register_zone "$ZONE")" || exit 1
	if [[ "$ZONE" != "$current_default" ]]; then
		echo "[+] Zone '$ZONE' is now the default (persistent)."
	fi
fi

if [[ -z "${cmd:-}" && "$PERSIST_ZONE" == true && -n "$ZONE" ]]; then
	echo "[+] Zone '$ZONE' is now the default (persistent)."
	echo "    All future commands without --zone will use this zone."
	exit 0
fi

[[ "${CFTUNNEL_SKIP_MAIN:-}" == "1" ]] && return 0

# Prefer the installed ownership-record cloudflared binary over interactive PATH
# (CFTUNNEL-020 §3.2) so CLI commands and the service launcher use the same binary.
if _recorded_cloudflared="$(service_ops_recorded_cloudflared 2>/dev/null)"; then
	CLOUDFLARED_BIN="$_recorded_cloudflared"
fi
unset _recorded_cloudflared

emit_operation_event() {
	local status="$1" event_level=success outcome="completed" operation="$cmd"
	case "$cmd" in
	add | remove | hostname | start | stop | zone | health) ;;
	*) return 0 ;;
	esac
	if [[ "$cmd" == "zone" ]]; then
		case "${CFTUNNEL_ZONE_ACTION:-}" in
		use|set|switch|unset|clear|remove|login) operation="zone.${CFTUNNEL_ZONE_ACTION}" ;;
		*) return 0 ;;
		esac
	fi
	[[ "$cmd" == "add" && "$ADD_PLAN" == true ]] && return 0
	[[ "$cmd" == "hostname" && "$REMOVE_PLAN" == true ]] && return 0
	# A plan is only a preview and an aborted confirmation changed nothing.
	[[ "$operation" == "zone.remove" && "$ZONE_REMOVE_PLAN" == true ]] && return 0
	[[ "$operation" == "zone.remove" && "$ZONE_REMOVE_ABORTED" == true ]] && return 0
	if [[ "$status" -ne 0 ]]; then event_level=error; outcome="failed (exit $status)"; fi
	local args=(log write --type activity --level "$event_level" --message "cftunnel $operation $outcome" --operation "$operation")
	local event_zone="$ZONE"
	[[ "$operation" != "zone.remove" || -z "${ZONE_REMOVE_TARGET:-}" ]] || event_zone="$ZONE_REMOVE_TARGET"
	[[ -z "$event_zone" ]] || args+=(--zone "$event_zone")
	local event_hostname="${TUNNEL_HOSTNAME:-${REMOVE_HOSTNAME:-}}"
	[[ -z "$event_hostname" ]] || args+=(--hostname "$event_hostname")
	if ! "$SCRIPT_DIR/run.sh" "${args[@]}" >/dev/null 2>&1; then
		if [[ "${CFTUNNEL_TUI_CONTEXT:-}" == "1" ]]; then
			echo "warning: operation $outcome, but its activity event could not be persisted" >&2
		fi
	fi
}

trap 'operation_status=$?; emit_operation_event "$operation_status"' EXIT

case "${cmd:-}" in
add)
	op_add
	;;
hostname)
	[[ -n "$ZONE" ]] || die "hostname removal requires an active --zone"
	op_hostname_remove
	;;
remove)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; shift 2 ;;
		-h | --help) print_usage; exit 0 ;;
		*) echo "unknown flag: $1"; print_usage; exit 1 ;;
		esac
	done
	op_remove
	;;
start)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; shift 2 ;;
		*) print_usage; exit 1 ;;
		esac
	done
	op_start
	;;
stop)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; shift 2 ;;
		*) print_usage; exit 1 ;;
		esac
	done
	op_stop
	;;
status)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; shift 2 ;;
		*) print_usage; exit 1 ;;
		esac
	done
	op_status
	;;
logs)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; shift 2 ;;
		*) print_usage; exit 1 ;;
		esac
	done
	op_logs
	;;
list) op_list ;;
health)
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name) NAME="${2:-}"; [[ -n "$NAME" ]] || die "--name requires a value"; shift 2 ;;
		-h | --help) print_usage; exit 0 ;;
		*) echo "unknown flag: $1"; print_usage; exit 1 ;;
		esac
	done
	json_enabled || die "health requires --output json"
	op_health
	;;
cloudflared-update)
	load_service_boundary
	op_cli_update
	;;
zone) op_zone "$@" ;;
-h | --help | "") print_usage ;;
*)
	echo "unknown command: $cmd"
	print_usage
	exit 1
	;;
esac
