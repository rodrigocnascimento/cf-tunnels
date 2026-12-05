#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# cftunnel installer — per-user installation (CFTUNNEL-020)
#
# Everything is installed inside the invoking user's own directories:
#
#   <data>/cftunnel/releases/<version>-<hash>    release target (from install-cftunnel.sh)
#   <data>/cftunnel/current  -> <target>         active installation pointer
#   <config>/systemd/user/cloudflared@.service   user unit template
#   ~/.local/bin/cftunnel    -> <current>/run.sh entry link
#   ~/.local/bin/cloudflared                     managed dependency (unless borrowed)
#
# The installer never escalates privileges: it does not invoke sudo/su/doas/
# pkexec, never writes /etc or /usr/local, and refuses to run as root. The
# previous installation remains selected unless the transactional publication
# succeeds.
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
source "$SCRIPT_DIR/lib/service-launcher.sh"
source "$SCRIPT_DIR/lib/service-transaction.sh"
source "$SCRIPT_DIR/lib/service-install-stage.sh"
source "$SCRIPT_DIR/lib/tui-runtime.sh"

SKIP_CLOUDFLARED=false
SKIP_SYMLINK=false
FORCE=false

INSTALL_DEP=""
INSTALL_BIN_HASH=""
INSTALL_PAYLOADS=""
INSTALL_WORK=""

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

need() {
	command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# Non-fatal: dig/host are optional, but without them cftunnel cannot verify DNS
# ownership before creating a tunnel, nor inspect the CNAME from `health`.
check_dns_tools() {
	if command -v dig >/dev/null 2>&1 || command -v host >/dev/null 2>&1; then
		return 0
	fi
	local os_ids pkg="dnsutils"
	os_ids="$(. /etc/os-release 2>/dev/null && printf '%s %s' "${ID:-}" "${ID_LIKE:-}")" || os_ids=""
	case "$os_ids" in
	*fedora* | *rhel* | *centos* | *rocky* | *almalinux* | *suse*) pkg="bind-utils" ;;
	*arch*) pkg="bind" ;;
	*alpine*) pkg="bind-tools" ;;
	esac
	log_warning "dig/host not found: DNS verification during 'cftunnel add' and DNS checks in 'cftunnel health' will be limited."
	log_warning "Install the '${pkg}' package (or the equivalent for your distro) to enable them."
	return 0
}

# =============================================================================
# Arguments
# =============================================================================

show_help() {
	cat <<'HELP'
Install cftunnel into your own user account — no sudo, no system directories.

Usage:
    ./install.sh [OPTIONS]

Options:
    --skip-cloudflared    Borrow the cloudflared already on your PATH instead of
                          installing a managed copy at ~/.local/bin/cloudflared
    --skip-symlink        Do not create/update ~/.local/bin/cftunnel
    --force               Replace conflicting user-owned files (the originals are
                          moved to a private backup); never touches root-owned or
                          global files
    --help, -h            Show this help message

Authentication is per zone: run `cftunnel zone login` after installing.
HELP
}

parse_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--skip-cloudflared) SKIP_CLOUDFLARED=true ;;
		--skip-symlink) SKIP_SYMLINK=true ;;
		--force) FORCE=true ;;
		--help | -h)
			show_help
			exit 0
			;;
		*) die "unknown option: $1" ;;
		esac
		shift
	done
}

# =============================================================================
# Installation kind, runtime, paths
# =============================================================================

# A release target is exactly one component directly under
# <data>/cftunnel/releases; anything else is treated as a source checkout.
install_detect_kind() {
	local target="$1" rest
	case "$target" in
	"$CFTUNNEL_SERVICE_DATA_DIR/releases/"*)
		rest="${target#"$CFTUNNEL_SERVICE_DATA_DIR/releases/"}"
		if [[ -n "$rest" && "$rest" != */* ]]; then
			printf 'release\n'
			return 0
		fi
		;;
	esac
	printf 'source\n'
}

install_ensure_runtime() {
	local root="$1" version="$2" rebuild=false
	local runtime="$root/packages/tui/dist/cftunnel-runtime"
	if [[ -f "$runtime" && ! -L "$runtime" ]]; then
		if verify_cftunnel_runtime "$root" "$version"; then
			log_success "verified the bundled TUI runtime"
			return 0
		fi
		[[ "$FORCE" == true ]] || die "the bundled TUI runtime failed verification; rerun with --force to rebuild it with Bun"
		rebuild=true
	elif [[ "$FORCE" == true ]]; then
		rebuild=true
	else
		if command -v bun >/dev/null 2>&1; then
			die "this source checkout has no bundled TUI runtime; rerun with --force to build it with Bun"
		fi
		die "this source checkout has no bundled TUI runtime; install the cftunnel release archive for your Linux architecture"
	fi
	[[ "$rebuild" == true ]] || return 0
	command -v bun >/dev/null 2>&1 || die "--force requires Bun to build the TUI runtime"
	log_info "building the bundled TUI runtime with Bun"
	(cd "$root/packages/tui" && bun install --frozen-lockfile && bun run build) || die "failed to build the cftunnel runtime"
	verify_cftunnel_runtime "$root" "$version" || die "the build did not produce a valid cftunnel runtime"
}

# =============================================================================
# Dependency staging
# =============================================================================

install_download_cloudflared() {
	local destination="$1" arch url attempt=0
	case "$(uname -m)" in
	x86_64 | amd64) arch=amd64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) die "unsupported architecture for cloudflared: $(uname -m)" ;;
	esac
	url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch"
	if command -v curl >/dev/null 2>&1; then
		while (( attempt < 5 )); do
			((attempt++)) || true
			if curl -fSL --http1.1 --retry 3 --retry-delay 10 "$url" -o "$destination"; then
				break
			fi
			rm -f -- "$destination"
			if (( attempt < 5 )); then
				log_warning "download attempt $attempt/5 failed; retrying in 10s"
				sleep 10
			fi
		done
		[[ -s "$destination" ]] || die "failed to download cloudflared after 5 attempts"
	elif command -v wget >/dev/null 2>&1; then
		wget -q "$url" -O "$destination" || { rm -f -- "$destination"; die "failed to download cloudflared"; }
	else
		die "curl or wget is required to download cloudflared"
	fi
	[[ -s "$destination" ]] || { rm -f -- "$destination"; die "the downloaded cloudflared is empty"; }
	chmod 700 -- "$destination" || die "could not make the downloaded cloudflared executable"
}

# Managed: publish a private content-addressed copy of a validated executable.
install_dependency_managed() {
	local source="" output
	if [[ -f "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" && ! -L "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" && -x "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]]; then
		source="$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
		log_info "keeping the managed cloudflared at $source"
	elif source="$(type -P cloudflared 2>/dev/null)" && [[ -n "$source" ]]; then
		log_info "staging a managed copy of $source"
	else
		source="$INSTALL_WORK/cloudflared"
		log_info "downloading cloudflared"
		install_download_cloudflared "$source"
	fi
	output="$(service_stage_dependency_managed "$source" "$INSTALL_PAYLOADS")" || die "cloudflared failed validation"
	INSTALL_DEP="$(jq -c .dependency <<< "$output")" || die "could not stage the cloudflared dependency"
	INSTALL_BIN_HASH="$(jq -r .artifact.value <<< "$output")" || die "could not stage the cloudflared payload"
}

# Borrowed: validate the explicitly available user executable in place.
install_dependency_borrowed() {
	local path output
	path="$(type -P cloudflared 2>/dev/null)" || path=""
	[[ -n "$path" ]] || die "--skip-cloudflared requires a cloudflared executable on your PATH"
	if [[ "$path" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]]; then
		die "--skip-cloudflared cannot borrow the managed binary at $path; rerun without --skip-cloudflared"
	fi
	output="$(service_stage_dependency_borrowed "$path" "$INSTALL_PAYLOADS")" || return 1
	INSTALL_DEP="$(jq -c .dependency <<< "$output")"
	INSTALL_BIN_HASH=""
}

# =============================================================================
# Conflicting user-owned artifacts (--force)
# =============================================================================

install_conflict_scan() {
	local candidate="$1" record="" path owner backup name
	if [[ -f "$(service_install_record_path)" ]]; then
		record="$(service_install_record_path)"
	fi
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		if [[ ! -e "$path" && ! -L "$path" ]]; then
			continue
		fi
		if [[ -n "$record" ]] && jq -e --arg p "$path" 'any(.artifacts[]; .path == $p)' -- "$record" >/dev/null; then
			continue # owned by this installation; the transaction validates integrity
		fi
		owner="$(stat -c '%u' -- "$path" 2>/dev/null || true)"
		if [[ "$owner" != "$EUID" ]]; then
			die "$path already exists and is not owned by you; remove it manually before installing"
		fi
		[[ "$FORCE" == true ]] || die "$path already exists; rerun with --force to replace it (the original is backed up privately)"
		backup="$(service_stage_install_directory)/replaced"
		[[ -d "$backup" ]] || { umask 077; mkdir -p -- "$backup"; }
		service_stage_private_directory "$backup" || die "could not prepare the private replacement directory"
		name="$(printf '%s' "${path#/}" | tr '/' '_')"
		mv -- "$path" "$backup/$name" || die "could not move the conflicting $path aside"
		log_warning "moved the existing $path to $backup/$name"
	done < <(jq -r '.artifacts[].path' -- "$candidate")
}

# =============================================================================
# Post-publication steps
# =============================================================================

install_reload_user_manager() {
	if service_user_command daemon-reload; then
		log_success "reloaded the user systemd manager"
	else
		log_warning "could not reload the user systemd manager; run 'systemctl --user daemon-reload' before creating tunnels"
	fi
}

install_run_hardening_probe() {
	log_info "verifying effective user-service hardening and own-user journal"
	if service_probe_run; then
		local h_state j_state
		h_state="$(service_probe_hardening_state_cached 2>/dev/null || printf unknown)"
		j_state="$(service_probe_journal_state_cached 2>/dev/null || printf unknown)"
		if [[ "$h_state" == supported && "$j_state" == available ]]; then
			log_success "verified effective hardening and own-user journal"
		elif [[ "$h_state" == unknown ]] && ! command -v python3 >/dev/null 2>&1; then
			log_warning "hardening probe could not verify socket/realtime restrictions because python3 is not installed; install python3 and run 'cftunnel service check --refresh'"
		else
			log_warning "host readiness check reported hardening=$h_state, journal=$j_state; run 'cftunnel service check' for details"
		fi
	else
		log_warning "could not complete the effective hardening/journal probe; run 'cftunnel service check --refresh' to inspect or retry"
	fi
}

install_report_path() {
	local state guidance
	state="$(service_stage_path_state)" || return 0
	guidance="$(jq -r .guidance <<< "$state")"
	if [[ -n "$guidance" ]]; then
		log_warning "PATH: $guidance"
	fi
}

install_summary() {
	local kind="$1" target="$2" ownership
	ownership="$(jq -r .ownership <<< "$INSTALL_DEP")"
	echo
	echo "════════════════════════════════════════════════════════════════"
	echo -e "                 ${GREEN}INSTALLATION COMPLETE${NC}"
	echo "════════════════════════════════════════════════════════════════"
	echo
	echo "  Install kind:   $kind"
	echo "  Active target:  $target"
	echo "  cloudflared:    $ownership"
	echo "  Entry link:     $([[ "$SKIP_SYMLINK" == true ]] && echo 'unchanged (--skip-symlink)' || echo "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	echo
	echo "Next steps:"
	echo "  1. Authenticate a Cloudflare zone:  cftunnel zone use example.com && cftunnel zone login"
	echo "  2. Create an HTTP tunnel:           cftunnel add --hostname app.example.com --type http --service http://localhost:3000"
	echo "  3. List local routes in the zone:   cftunnel list"
	echo "  4. Open the dashboard:              cftunnel tui"
	echo
	echo -e "${BLUE}Documentation:${NC} https://github.com/rodrigocnascimento/cf-tunnels/wiki"
	echo
}

# =============================================================================
# Main
# =============================================================================

install_cleanup() {
	local rc=$?
	trap - EXIT HUP INT TERM
	[[ -z "$INSTALL_PAYLOADS" || ! -e "$INSTALL_PAYLOADS" ]] || rm -rf -- "$INSTALL_PAYLOADS"
	[[ -z "$INSTALL_WORK" || ! -e "$INSTALL_WORK" ]] || rm -rf -- "$INSTALL_WORK"
	exit "$rc"
}

main() {
	echo
	echo "════════════════════════════════════════════════════════════════"
	echo -e "        ${BLUE}cftunnel installer (user account)${NC}"
	echo "════════════════════════════════════════════════════════════════"
	echo

	parse_args "$@"
	[[ $EUID -ne 0 ]] || die "run the installer as your regular user, never as root or through sudo"
	check_dns_tools

	need jq
	need sha256sum
	need stat
	need mktemp

	service_resolve_paths >/dev/null || die "could not resolve safe user installation paths; ensure \$HOME and your XDG data/config/state directories are owned by you, not writable by others, and are not unexpected symlinks"

	log_info "checking for a legacy system-wide installation"
	local legacy legacy_present
	legacy="$(service_stage_legacy_state)" || die "could not complete the read-only legacy inventory"
	legacy_present="$(jq -r .legacy_present <<< "$legacy")"
	if [[ "$legacy_present" == true ]]; then
		log_error "a system-wide cftunnel installation is present:"
		echo "    cftunnel link:     $(jq -r .cftunnel_link <<< "$legacy")"
		echo "    system template:   $(jq -r .system_template <<< "$legacy") ($(jq -r .system_template_path <<< "$legacy"))"
		echo "    system units:      $(jq -r .system_units <<< "$legacy")"
		die "automatic migration is not performed by the installer; retire the global installation explicitly first"
	fi

	if case "$(service_manager_state)" in available) true ;; *) false ;; esac; then
		log_success "user systemd manager is available"
	else
		die "no usable user systemd manager for UID $EUID; cftunnel runs tunnels as user services"
	fi

	log_info "ensuring lingering is enabled for UID $EUID (no password prompt, no elevated fallback)"
	service_linger_enable || die "lingering is required and could not be enabled for UID $EUID"

	# Clear an interrupted publication before staging anything new.
	service_install_recover || die "a previous installation transaction needs recovery before installing"

	local target kind app_version runtime_version
	target="$(cd "$SCRIPT_DIR" && pwd -P)" || die "could not resolve the installation directory"
	[[ -f "$target/run.sh" && -f "$target/libexec/run-tunnel.sh" ]] || die "the installation directory is missing cftunnel files: $target"
	kind="$(install_detect_kind "$target")"
	app_version="$(tr -d '[:space:]' < "$target/VERSION")" || die "could not read the application version"
	[[ "$app_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.-]+)?$ ]] || die "invalid application version: $app_version"
	runtime_version="$app_version"
	log_info "installing $app_version as a $kind installation from $target"

	install_ensure_runtime "$target" "$app_version"

	umask 077
	local install_state
	install_state="$(service_stage_install_directory)" || die "could not prepare the private install state directory"
	INSTALL_PAYLOADS="$(mktemp -d "$install_state/payloads.XXXXXX")" || die "could not create the payload directory"
	INSTALL_WORK="$(mktemp -d "$install_state/work.XXXXXX")" || die "could not create the staging directory"
	trap install_cleanup EXIT HUP INT TERM

	if [[ "$SKIP_CLOUDFLARED" == true ]]; then
		install_dependency_borrowed || die "could not borrow the existing cloudflared"
	else
		install_dependency_managed || die "could not stage cloudflared"
	fi

	local link_mode=link
	if [[ "$SKIP_SYMLINK" == true ]]; then
		link_mode=no-link
	fi

	local candidate
	candidate="$(service_stage_candidate_path)" || die "could not resolve the candidate record path"
	if ! service_stage_candidate "$candidate" "$INSTALL_PAYLOADS" "$kind" "$target" "$app_version" "$runtime_version" "$INSTALL_DEP" "$link_mode" "$INSTALL_BIN_HASH" >/dev/null; then
		die "could not stage the installation candidate"
	fi

	install_conflict_scan "$candidate"

	local old_template="" new_template
	if [[ -f "$(service_install_record_path)" ]]; then
		old_template="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '(.artifacts[]? | select(.path == $p) | .value) // ""' -- "$(service_install_record_path)")"
	fi
	new_template="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $p) | .value' -- "$candidate")"

	log_info "publishing the installation transaction"
	service_install_publish "$candidate" "$INSTALL_PAYLOADS" || die "failed to publish the installation"

	chmod 755 -- "$target/run.sh" "$target/libexec/run-tunnel.sh" 2>/dev/null || true

	if [[ "$old_template" != "$new_template" ]]; then
		install_reload_user_manager
	fi

	install_run_hardening_probe

	install_report_path
	install_summary "$kind" "$target"
}

if [[ "${CFTUNNEL_INSTALLER_LIBRARY_ONLY:-false}" != "true" ]]; then
	main "$@"
fi
