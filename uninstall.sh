#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# cftunnel — Per-User Uninstaller (CFTUNNEL-020 ROOT-047–050)
# =============================================================================
# Removes only recorded user-owned cftunnel installation artifacts and exact
# recorded user systemd units. Never invokes sudo/su/doas/pkexec, never touches
# /etc or /usr/local, never stops wildcard cloudflared@* units, never removes
# borrowed binaries, and never disables user lingering.
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/lib/common.sh"
source "$SCRIPT_DIR/lib/zone.sh"
source "$SCRIPT_DIR/lib/service.sh"
source "$SCRIPT_DIR/lib/service-install.sh"
source "$SCRIPT_DIR/lib/service-probe.sh"
source "$SCRIPT_DIR/lib/service-readiness.sh"
source "$SCRIPT_DIR/lib/service-ops.sh"

# Flags
REMOVE_CLOUDFLARED=false
REMOVE_AUTH=false
REMOVE_CONFIGS=false
ASSUME_YES=false

# =============================================================================
# Output
# =============================================================================

log_info() { printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "$*"; }
log_success() { printf '%b[✓]%b %s\n' "$GREEN" "$NC" "$*"; }
log_warning() { printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*"; }
log_error() { printf '%b[✗]%b %s\n' "$RED" "$NC" "$*" >&2; }

die() {
	log_error "$*"
	exit 1
}

# =============================================================================
# Arguments
# =============================================================================

show_help() {
	cat <<'HELP'
cftunnel — Per-User Uninstaller (no sudo)

Usage:
    ./uninstall.sh [OPTIONS]

Options:
    --remove-cloudflared    Also remove the cftunnel-managed ~/.local/bin/cloudflared
                            (borrowed external binaries are never removed)
    --remove-auth           Also remove Cloudflare authentication pairs
                            (root cert.pem and per-zone cert.pem + zone.json)
    --remove-configs        Also remove ~/.cloudflared/ configurations
    --yes, -y, --force      Skip interactive confirmation prompts (never bypasses
                            ownership or path safety checks)
    --help, -h              Show this help message

By default, uninstall keeps cloudflared, ~/.cloudflared/ configs/credentials,
activity logs, release directories, and user lingering (lingering is shared
with all user services and is never disabled).
HELP
}

parse_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--remove-cloudflared) REMOVE_CLOUDFLARED=true ;;
		--remove-auth) REMOVE_AUTH=true ;;
		--remove-configs) REMOVE_CONFIGS=true ;;
		--yes | -y | --force) ASSUME_YES=true ;;
		--help | -h)
			show_help
			exit 0
			;;
		*)
			log_error "Unknown option: $1"
			show_help
			exit 1
			;;
		esac
		shift
	done
}

confirm() {
	if [[ "$ASSUME_YES" == true ]]; then
		return 0
	fi
	local prompt="${1:-Continue?}"
	read -p "$prompt [y/N] " -n 1 -r || true
	echo
	[[ "${REPLY:-}" =~ ^[Yy]$ ]]
}

# =============================================================================
# Core ownership-aware uninstall (executed under shared user install lock)
# =============================================================================

uninstall_remove_auth_pairs() {
	local cf_dir="$CFTUNNEL_SERVICE_HOME/.cloudflared"
	local -a inventory=()
	local zdir cert meta txn

	[[ -d "$cf_dir" && ! -L "$cf_dir" ]] || { log_info "No ~/.cloudflared directory found; no auth files to remove"; return 0; }

	if [[ -f "$cf_dir/cert.pem" && ! -L "$cf_dir/cert.pem" ]]; then
		inventory+=("$cf_dir/cert.pem")
	fi
	if [[ -d "$cf_dir/zones" && ! -L "$cf_dir/zones" ]]; then
		while IFS= read -r -d '' zdir; do
			[[ ! -L "$zdir" ]] || continue
			cert="$zdir/cert.pem"
			meta="$zdir/zone.json"
			txn="$zdir/.credential-transaction"
			if [[ -e "$cert" || -L "$cert" || -e "$meta" || -L "$meta" || -e "$txn" || -L "$txn" ]]; then
				inventory+=("$zdir")
			fi
		done < <(find "$cf_dir/zones" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null | sort -z)
	fi

	if [[ ${#inventory[@]} -eq 0 ]]; then
		log_info "No Cloudflare authentication files found"
		return 0
	fi

	log_info "Authentication inventory to remove:"
	local item
	for item in "${inventory[@]}"; do
		if [[ -d "$item" ]]; then
			echo "  - zone credential pair/transaction in $item"
		else
			echo "  - $item"
		fi
	done

	if ! confirm "Remove these Cloudflare authentication files? You will need to log in again."; then
		log_warning "Keeping Cloudflare authentication files"
		return 0
	fi

	for item in "${inventory[@]}"; do
		if [[ -d "$item" ]]; then
			# Remove complete pair + transaction state together; never leave a half-pair.
			rm -f -- "$item/cert.pem" "$item/zone.json"
			rm -rf -- "$item/.credential-transaction"
		else
			rm -f -- "$item"
		fi
	done
	log_success "Cloudflare authentication files removed"
}

uninstall_remove_configs() {
	local cf_dir="$CFTUNNEL_SERVICE_HOME/.cloudflared"
	if [[ ! -d "$cf_dir" || -L "$cf_dir" ]]; then
		log_info "Config directory not found: $cf_dir"
		return 0
	fi
	if confirm "Remove ALL tunnel configurations in $cf_dir? THIS CANNOT BE UNDONE."; then
		rm -rf -- "$cf_dir"
		log_success "Configurations removed: $cf_dir"
	else
		log_warning "Keeping configurations: $cf_dir"
	fi
}

uninstall_execute_locked() {
	[[ "${CFTUNNEL_INSTALL_LOCK_PID:-}" == "$BASHPID" ]] || { service_error lock_required; return 1; }
	local record
	record="$(service_install_record_path)" || return 1
	[[ -f "$record" && ! -L "$record" ]] || die "no user installation ownership record found at $record; nothing was removed"
	service_install_record_validate "$record" || die "installation ownership record at $record is corrupt; refusing destructive cleanup"

	local -a units=() failed_units=() remaining=()
	local unit state
	while IFS= read -r unit; do
		[[ -n "$unit" ]] || continue
		units+=("$unit")
	done < <(jq -r '.units[].unit' -- "$record")

	# Step 1: Stop and disable every exact recorded unit BEFORE removing any
	# file required by a running connector (template, current pointer, binary).
	if ((${#units[@]} > 0)); then
		if [[ "$(service_manager_state)" != available ]]; then
			log_error "user systemd manager is unavailable; cannot safely stop recorded units:"
			printf '  - %s\n' "${units[@]}" >&2
			log_error "Template, launcher pointer, binary, and ownership record were preserved."
			return 1
		fi
		if ! confirm "Stop and disable ${#units[@]} recorded user tunnel service(s) and remove cftunnel?"; then
			log_warning "Uninstall aborted by user."
			return 0
		fi
		for unit in "${units[@]}"; do
			state="$(service_install_unit_effective_state "$unit" "$CFTUNNEL_SERVICE_TEMPLATE" 2>/dev/null || printf unknown)"
			case "$state" in
			owned | missing)
				log_info "stopping and disabling owned user unit: $unit"
				if ! service_ops_stop_and_disable_unit "$unit"; then
					log_error "failed to verify stop/disable for $unit"
					failed_units+=("$unit")
				fi
				;;
			*)
				log_error "unit '$unit' is not cleanly owned (state: $state); refusing to modify it"
				failed_units+=("$unit")
				;;
			esac
		done
		if ((${#failed_units[@]} > 0)); then
			log_error "Partial stop failure: the following units could not be confirmed stopped:"
			printf '  - %s\n' "${failed_units[@]}" >&2
			log_error "Preserving template, active pointer, managed cloudflared, configs, and ownership record so running processes are not broken."
			return 1
		fi
		log_success "all recorded user tunnel units stopped and disabled"
	else
		if ! confirm "Remove cftunnel user installation artifacts?"; then
			log_warning "Uninstall aborted by user."
			return 0
		fi
	fi

	# Step 2: Remove only verified owned installation artifacts.
	local artifact path kind value art_state template_removed=false partial_fail=false
	local dep_ownership dep_path
	dep_ownership="$(jq -r '.dependency.ownership' -- "$record")"
	dep_path="$(jq -r '.dependency.path' -- "$record")"

	while IFS= read -r artifact; do
		path="$(jq -r '.path' <<< "$artifact")"
		kind="$(jq -r '.kind' <<< "$artifact")"
		value="$(jq -r '.value' <<< "$artifact")"

		# Only remove managed cloudflared when explicitly requested.
		if [[ "$path" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]]; then
			if [[ "$REMOVE_CLOUDFLARED" != true ]]; then
				log_info "keeping managed cloudflared: $path"
				continue
			fi
		fi

		art_state="$(service_install_artifact_state "$path" "$kind" "$value" 2>/dev/null || printf conflicting)"
		case "$art_state" in
		owned)
			rm -f -- "$path" || { log_error "could not remove $path"; remaining+=("$path"); partial_fail=true; continue; }
			log_success "removed owned artifact: $path"
			[[ "$path" != "$CFTUNNEL_SERVICE_TEMPLATE" ]] || template_removed=true
			;;
		missing)
			log_info "artifact already absent: $path"
			;;
		*)
			log_warning "preserving conflicting/modified artifact (not owned): $path"
			remaining+=("$path")
			partial_fail=true
			;;
		esac
	done < <(jq -c '.artifacts[]' -- "$record")

	if [[ "$REMOVE_CLOUDFLARED" == true && "$dep_ownership" == borrowed ]]; then
		log_warning "preserving borrowed external cloudflared binary (not owned by cftunnel): $dep_path"
	fi

	if [[ "$template_removed" == true && "$(service_manager_state)" == available ]]; then
		service_user_command daemon-reload >/dev/null 2>&1 || log_warning "could not reload user systemd manager after template removal"
	fi

	# Step 3: Remove ownership record only if no artifacts remain conflicted.
	if [[ "$partial_fail" == false ]]; then
		rm -f -- "$record"
		log_success "removed installation ownership record"
	else
		log_error "Some artifacts could not be removed and were preserved:"
		printf '  - %s\n' "${remaining[@]}" >&2
	fi

	# Step 4: Optional user-data removal (kept by default).
	if [[ "$REMOVE_CONFIGS" == true ]]; then
		uninstall_remove_configs
	elif [[ "$REMOVE_AUTH" == true ]]; then
		uninstall_remove_auth_pairs
	fi

	# Report retained release directories and shared lingering without modifying them.
	if [[ -d "$CFTUNNEL_SERVICE_DATA_DIR/releases" ]]; then
		local releases_count
		releases_count="$(find "$CFTUNNEL_SERVICE_DATA_DIR/releases" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d '[:space:]')"
		if [[ "${releases_count:-0}" -gt 0 ]]; then
			log_info "retained $releases_count release directory(ies) under $CFTUNNEL_SERVICE_DATA_DIR/releases (remove manually if no longer needed)"
		fi
	fi
	log_info "user lingering was left unchanged (shared across all user services)"

	[[ "$partial_fail" == false ]]
}

main() {
	parse_args "$@"
	[[ $EUID -ne 0 ]] || die "run uninstall.sh as your regular user, never as root or through sudo"
	service_ops_reject_wrong_user || die "run uninstall.sh as your own user without a foreign RUN_USER"
	need jq
	need stat
	need sha256sum
	need flock

	service_resolve_paths >/dev/null || die "could not resolve safe user installation paths"

	echo
	echo "════════════════════════════════════════════════════════════════"
	echo -e "       ${YELLOW}cftunnel — Per-User Uninstaller (no sudo)${NC}"
	echo "════════════════════════════════════════════════════════════════"
	echo
	echo "Selected options:"
	echo "  Remove managed cloudflared: $REMOVE_CLOUDFLARED"
	echo "  Remove auth pairs:          $REMOVE_AUTH"
	echo "  Remove configs:             $REMOVE_CONFIGS"
	echo "  Skip confirmation:          $ASSUME_YES"
	echo

	service_install_with_lock uninstall_execute_locked || exit $?

	echo
	echo "════════════════════════════════════════════════════════════════"
	echo -e "              ${GREEN}UNINSTALL COMPLETE${NC}"
	echo "════════════════════════════════════════════════════════════════"
	echo
	log_info "The directory $SCRIPT_DIR was not deleted."
	echo
}

if [[ "${CFTUNNEL_UNINSTALLER_LIBRARY_ONLY:-false}" != "true" ]]; then
	main "$@"
fi
