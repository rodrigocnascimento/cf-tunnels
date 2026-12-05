#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# cftunnel — Per-User Uninstaller (CFTUNNEL-020 ROOT-047–050, v0.22.0)
# =============================================================================
# Invoked via `cftunnel uninstall [OPTIONS]` or `./uninstall.sh [OPTIONS]`.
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
REMOVE_RELEASES=false
ASSUME_YES=false
EXPLICIT_SCOPE=false

# Execution outcomes (persisted across the lock subshell via a private file)
UNINSTALL_OUTCOME_FILE=""
UNINSTALL_ABORTED=false
UNINSTALL_CLEANUP_RELEASES=false
UNINSTALL_DEP_OWNERSHIP=""
UNINSTALL_DEP_PATH=""
UNINSTALL_CLOUDFLARED_REMOVED=false
UNINSTALL_CONFIGS_REMOVED=false
UNINSTALL_AUTH_REMOVED=false
UNINSTALL_RELEASES_REMOVED=false
UNINSTALL_SAMPLE_YAML=""

uninstall_save_outcomes() {
	[[ -n "$UNINSTALL_OUTCOME_FILE" ]] || return 0
	jq -cn \
		--arg aborted "$UNINSTALL_ABORTED" \
		--arg cleanup_releases "$UNINSTALL_CLEANUP_RELEASES" \
		--arg dep_ownership "$UNINSTALL_DEP_OWNERSHIP" \
		--arg dep_path "$UNINSTALL_DEP_PATH" \
		--arg cloudflared_removed "$UNINSTALL_CLOUDFLARED_REMOVED" \
		--arg configs_removed "$UNINSTALL_CONFIGS_REMOVED" \
		--arg auth_removed "$UNINSTALL_AUTH_REMOVED" \
		--arg sample_yaml "$UNINSTALL_SAMPLE_YAML" \
		'{aborted:$aborted,cleanup_releases:$cleanup_releases,dep_ownership:$dep_ownership,dep_path:$dep_path,cloudflared_removed:$cloudflared_removed,configs_removed:$configs_removed,auth_removed:$auth_removed,sample_yaml:$sample_yaml}' \
		> "$UNINSTALL_OUTCOME_FILE"
}

uninstall_load_outcomes() {
	[[ -n "$UNINSTALL_OUTCOME_FILE" && -s "$UNINSTALL_OUTCOME_FILE" ]] || return 0
	UNINSTALL_ABORTED="$(jq -r '.aborted' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_CLEANUP_RELEASES="$(jq -r '.cleanup_releases' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_DEP_OWNERSHIP="$(jq -r '.dep_ownership' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_DEP_PATH="$(jq -r '.dep_path' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_CLOUDFLARED_REMOVED="$(jq -r '.cloudflared_removed' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_CONFIGS_REMOVED="$(jq -r '.configs_removed' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_AUTH_REMOVED="$(jq -r '.auth_removed' "$UNINSTALL_OUTCOME_FILE")"
	UNINSTALL_SAMPLE_YAML="$(jq -r '.sample_yaml' "$UNINSTALL_OUTCOME_FILE")"
}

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
    cftunnel uninstall [OPTIONS]
    ./uninstall.sh [OPTIONS]

Options:
    --all                   Full local cleanup: remove cftunnel, release bundles,
                            local state, managed ~/.local/bin/cloudflared, and
                            local ~/.cloudflared/ configs and credentials
                            (borrowed external binaries, remote Cloudflare
                            tunnels/DNS, and user lingering are never removed)
    --remove-cloudflared    Also remove the cftunnel-managed ~/.local/bin/cloudflared
                            (borrowed external binaries are never removed)
    --remove-auth           Also remove Cloudflare authentication pairs
                            (root cert.pem and per-zone cert.pem + zone.json)
    --remove-configs        Also remove ~/.cloudflared/ configurations and credentials
    --remove-releases       Also remove downloaded release bundles and local state
                            under ~/.local/share/cftunnel and ~/.local/state/cftunnel
    --yes, -y, --force      Skip interactive confirmation prompts (never bypasses
                            ownership or path safety checks; removes only cftunnel
                            artifacts unless --all or --remove-* flags are given)
    --help, -h              Show this help message

Without flags in an interactive terminal, uninstall lets you choose between
removing only cftunnel (preserving cloudflared and ~/.cloudflared/ for direct
use), a full local cleanup (--all), or choosing item by item.
HELP
}

parse_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--all)
			REMOVE_CLOUDFLARED=true
			REMOVE_AUTH=true
			REMOVE_CONFIGS=true
			REMOVE_RELEASES=true
			EXPLICIT_SCOPE=true
			;;
		--remove-cloudflared)
			REMOVE_CLOUDFLARED=true
			EXPLICIT_SCOPE=true
			;;
		--remove-auth)
			REMOVE_AUTH=true
			EXPLICIT_SCOPE=true
			;;
		--remove-configs)
			REMOVE_CONFIGS=true
			EXPLICIT_SCOPE=true
			;;
		--remove-releases)
			REMOVE_RELEASES=true
			EXPLICIT_SCOPE=true
			;;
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

uninstall_prompt_scope() {
	if [[ "$ASSUME_YES" == true || "$EXPLICIT_SCOPE" == true ]]; then
		return 0
	fi
	echo "Choose what to remove:"
	echo "  1) Only cftunnel (default — keeps cloudflared and ~/.cloudflared/ so you can run tunnels directly)"
	echo "  2) Everything (--all — removes cftunnel, releases/state, managed cloudflared, and local ~/.cloudflared/)"
	echo "  3) Custom (choose each item step by step)"
	echo "  4) Cancel"
	echo
	local choice=""
	read -r -p "Selection [1]: " choice || choice="4"
	choice="${choice:-1}"
	case "$choice" in
	1)
		REMOVE_CLOUDFLARED=false
		REMOVE_AUTH=false
		REMOVE_CONFIGS=false
		REMOVE_RELEASES=false
		;;
	2)
		REMOVE_CLOUDFLARED=true
		REMOVE_AUTH=true
		REMOVE_CONFIGS=true
		REMOVE_RELEASES=true
		;;
	3)
		if confirm "Remove cftunnel-managed ~/.local/bin/cloudflared? (borrowed binaries are never removed)"; then
			REMOVE_CLOUDFLARED=true
		fi
		if confirm "Remove ALL local tunnel configs & credentials in ~/.cloudflared/?"; then
			REMOVE_CONFIGS=true
			REMOVE_AUTH=true
		elif confirm "Remove only Cloudflare zone authentication pairs (cert.pem + zone.json) while keeping tunnel YAMLs?"; then
			REMOVE_AUTH=true
		fi
		if confirm "Remove downloaded release bundles and local state (~/.local/share/cftunnel, ~/.local/state/cftunnel)?"; then
			REMOVE_RELEASES=true
		fi
		;;
	4)
		log_warning "Uninstall aborted by user."
		UNINSTALL_ABORTED=true
		return 0
		;;
	*)
		log_warning "Invalid selection '$choice'; aborting uninstall."
		UNINSTALL_ABORTED=true
		return 0
		;;
	esac
}

# =============================================================================
# Core ownership-aware uninstall (executed under shared user install lock)
# =============================================================================

uninstall_find_sample_yaml() {
	local cf_dir="$CFTUNNEL_SERVICE_HOME/.cloudflared"
	[[ -d "$cf_dir/zones" && ! -L "$cf_dir/zones" ]] || return 0
	find "$cf_dir/zones" -mindepth 2 -maxdepth 2 -type f -name '*.yml' 2>/dev/null | sort | head -n 1 || true
}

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
	UNINSTALL_AUTH_REMOVED=true
	log_success "Cloudflare authentication files removed"
}

uninstall_remove_configs() {
	local cf_dir="$CFTUNNEL_SERVICE_HOME/.cloudflared"
	if [[ ! -d "$cf_dir" || -L "$cf_dir" ]]; then
		log_info "Config directory not found: $cf_dir"
		return 0
	fi
	if confirm "Remove ALL local tunnel configurations and credentials in $cf_dir? THIS CANNOT BE UNDONE."; then
		rm -rf -- "$cf_dir"
		UNINSTALL_CONFIGS_REMOVED=true
		UNINSTALL_AUTH_REMOVED=true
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
			UNINSTALL_ABORTED=true
			uninstall_save_outcomes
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
			UNINSTALL_ABORTED=true
			uninstall_save_outcomes
			return 0
		fi
	fi

	# Step 2: Remove only verified owned installation artifacts.
	local artifact path kind value art_state template_removed=false partial_fail=false
	UNINSTALL_DEP_OWNERSHIP="$(jq -r '.dependency.ownership' -- "$record")"
	UNINSTALL_DEP_PATH="$(jq -r '.dependency.path' -- "$record")"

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
			[[ "$path" != "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || UNINSTALL_CLOUDFLARED_REMOVED=true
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

	if [[ "$REMOVE_CLOUDFLARED" == true && "$UNINSTALL_DEP_OWNERSHIP" == borrowed ]]; then
		log_warning "preserving borrowed external cloudflared binary (not owned by cftunnel): $UNINSTALL_DEP_PATH"
	fi

	if [[ "$template_removed" == true && "$(service_manager_state)" == available ]]; then
		service_user_command daemon-reload >/dev/null 2>&1 || log_warning "could not reload user systemd manager after template removal"
	fi

	# Step 3: Remove ownership record only if no artifacts remain conflicted.
	if [[ "$partial_fail" == false ]]; then
		rm -f -- "$record"
		log_success "removed installation ownership record"
		if [[ "$REMOVE_RELEASES" == true ]]; then
			UNINSTALL_CLEANUP_RELEASES=true
		fi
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

	UNINSTALL_SAMPLE_YAML="$(uninstall_find_sample_yaml)"
	uninstall_save_outcomes

	[[ "$partial_fail" == false ]]
}

# Remove owned release bundles and local state directories after the install
# lock has been released. Never deletes a source git checkout directory.
uninstall_cleanup_releases_and_state() {
	local releases_dir="$CFTUNNEL_SERVICE_DATA_DIR/releases"
	if [[ -d "$releases_dir" && ! -L "$releases_dir" && "$(stat -c '%u' -- "$releases_dir" 2>/dev/null || true)" == "$EUID" ]]; then
		rm -rf -- "$releases_dir"
		log_success "removed downloaded release bundles: $releases_dir"
		UNINSTALL_RELEASES_REMOVED=true
	fi
	if [[ -d "$CFTUNNEL_SERVICE_DATA_DIR" && ! -L "$CFTUNNEL_SERVICE_DATA_DIR" ]]; then
		rmdir -- "$CFTUNNEL_SERVICE_DATA_DIR" 2>/dev/null || true
	fi
	local subdir
	for subdir in probe install logs; do
		if [[ -d "$CFTUNNEL_SERVICE_STATE_DIR/$subdir" && ! -L "$CFTUNNEL_SERVICE_STATE_DIR/$subdir" && "$(stat -c '%u' -- "$CFTUNNEL_SERVICE_STATE_DIR/$subdir" 2>/dev/null || true)" == "$EUID" ]]; then
			rm -rf -- "$CFTUNNEL_SERVICE_STATE_DIR/$subdir"
		fi
	done
	if [[ -d "$CFTUNNEL_SERVICE_STATE_DIR" && ! -L "$CFTUNNEL_SERVICE_STATE_DIR" ]]; then
		rmdir -- "$CFTUNNEL_SERVICE_STATE_DIR" 2>/dev/null || true
		log_success "removed local cftunnel state: $CFTUNNEL_SERVICE_STATE_DIR"
	fi
}

uninstall_print_next_steps() {
	local cf_dir="$CFTUNNEL_SERVICE_HOME/.cloudflared"
	local sample_yaml="${UNINSTALL_SAMPLE_YAML:-$cf_dir/zones/<domain>/<tunnel>.yml}"

	echo "Next steps & what was preserved:"
	echo

	if [[ "$UNINSTALL_CONFIGS_REMOVED" == true ]]; then
		echo "  • Local tunnel configs and credentials ($cf_dir) were removed."
		echo "  • Remote Cloudflare tunnels and DNS records were NOT deleted."
		echo "    Delete unused tunnels/CNAMEs in the Cloudflare dashboard if you no longer need them."
	elif [[ -d "$cf_dir" ]]; then
		echo "  • Local tunnel configs and credentials in $cf_dir were preserved."
		echo "    They are standard cloudflared files — you can run a tunnel directly without cftunnel:"
		echo "      cloudflared tunnel --config \"$sample_yaml\" run"
		echo "    (zone.json and .default_zone are harmless cftunnel metadata ignored by cloudflared.)"
		if [[ "$UNINSTALL_AUTH_REMOVED" == true ]]; then
			echo "  • Cloudflare zone auth pairs (cert.pem + zone.json) were removed."
			echo "    Existing tunnels still run via their <uuid>.json, but account/DNS commands need 'cloudflared tunnel login'."
		fi
	fi

	if [[ "$UNINSTALL_DEP_OWNERSHIP" == borrowed ]]; then
		echo "  • Borrowed external cloudflared was preserved at: $UNINSTALL_DEP_PATH"
		echo "    Remove it through your OS package manager if you no longer want it."
	elif [[ "$UNINSTALL_CLOUDFLARED_REMOVED" == true ]]; then
		echo "  • Managed cloudflared ($CFTUNNEL_SERVICE_BIN_DIR/cloudflared) was removed."
	elif [[ -n "$UNINSTALL_DEP_PATH" ]]; then
		echo "  • Managed cloudflared was preserved at: $UNINSTALL_DEP_PATH"
		echo "    Remove it later with: rm -f \"$UNINSTALL_DEP_PATH\""
	fi

	if [[ "$UNINSTALL_RELEASES_REMOVED" != true && -d "$CFTUNNEL_SERVICE_DATA_DIR/releases" ]]; then
		local releases_count
		releases_count="$(find "$CFTUNNEL_SERVICE_DATA_DIR/releases" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d '[:space:]')"
		if [[ "${releases_count:-0}" -gt 0 ]]; then
			echo "  • Retained $releases_count release bundle(s) under $CFTUNNEL_SERVICE_DATA_DIR/releases"
			echo "    Remove them later with: rm -rf \"$CFTUNNEL_SERVICE_DATA_DIR/releases\""
		fi
	fi

	echo "  • User lingering was left unchanged (shared across all your user systemd services)."
	echo "    To disable lingering if nothing else needs it: loginctl disable-linger \"\$USER\""
	echo "  • To reinstall cftunnel later:"
	echo "      curl -fsSL https://raw.githubusercontent.com/rodrigocnascimento/cf-tunnels/main/install-cftunnel.sh | bash"
	echo
}

main() {
	parse_args "$@"
	[[ $EUID -ne 0 ]] || die "run uninstall as your regular user, never as root or through sudo"
	service_ops_reject_wrong_user || die "run uninstall as your own user without a foreign RUN_USER"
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

	uninstall_prompt_scope
	if [[ "$UNINSTALL_ABORTED" == true ]]; then
		return 0
	fi

	echo "Selected options:"
	echo "  Remove managed cloudflared: $REMOVE_CLOUDFLARED"
	echo "  Remove auth pairs:          $REMOVE_AUTH"
	echo "  Remove configs:             $REMOVE_CONFIGS"
	echo "  Remove releases & state:    $REMOVE_RELEASES"
	echo "  Skip confirmation:          $ASSUME_YES"
	echo

	UNINSTALL_OUTCOME_FILE="$(mktemp "${TMPDIR:-/tmp}/cftunnel-uninstall.XXXXXX")" || die "could not create temporary outcome file"
	chmod 600 "$UNINSTALL_OUTCOME_FILE"
	trap 'rm -f -- "${UNINSTALL_OUTCOME_FILE:-}"' EXIT

	service_install_with_lock uninstall_execute_locked || exit $?
	uninstall_load_outcomes

	if [[ "$UNINSTALL_ABORTED" == true ]]; then
		return 0
	fi

	if [[ "$UNINSTALL_CLEANUP_RELEASES" == true ]]; then
		uninstall_cleanup_releases_and_state
	fi

	echo
	echo "════════════════════════════════════════════════════════════════"
	echo -e "              ${GREEN}UNINSTALL COMPLETE${NC}"
	echo "════════════════════════════════════════════════════════════════"
	echo
	uninstall_print_next_steps
	if [[ "$SCRIPT_DIR" != "$CFTUNNEL_SERVICE_DATA_DIR/releases/"* ]]; then
		log_info "The source checkout directory $SCRIPT_DIR was not deleted."
		echo
	fi
}

if [[ "${CFTUNNEL_UNINSTALLER_LIBRARY_ONLY:-false}" != "true" ]]; then
	main "$@"
fi
