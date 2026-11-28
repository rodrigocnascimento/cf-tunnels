#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_UPDATE_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_UPDATE_LOADED=1

# CFTUNNEL-020: `cftunnel cli-update` replaces the managed cloudflared binary
# through the same staging/publication boundary as the installer. It is an
# atomic, lock-protected and recoverable operation that never escalates
# privileges, never restarts running units and never reloads the manager: a
# binary-only change does not alter any unit definition, so a reload would be
# unnecessary. Running tunnels keep the previous binary until the operator
# restarts them, which is reported here, not performed.
#
# Requires, already sourced: common.sh (die/need), service.sh, service-install.sh,
# service-launcher.sh, service-transaction.sh and service-install-stage.sh.

service_update_download_url() {
	local arch
	case "$(uname -m)" in
	x86_64 | amd64) arch=amd64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) service_error unsupported_architecture; return 1 ;;
	esac
	printf 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-%s\n' "$arch"
}

# Bounded download into a caller-provided private file. A failed, partial or
# empty download is always removed and never accepted. Overridable seam for tests.
service_update_fetch_latest() {
	local destination="${1:-}" url attempt=0
	[[ -n "$destination" && "$destination" == /* ]] || { service_error unsafe_dependency; return 1; }
	url="$(service_update_download_url)" || return 1
	if command -v curl >/dev/null 2>&1; then
		while (( attempt < 5 )); do
			((attempt+=1)) || true
			if curl -fSL --http1.1 --retry 3 --retry-delay 5 "$url" -o "$destination" >/dev/null 2>&1; then
				break
			fi
			rm -f -- "$destination"
		done
	elif command -v wget >/dev/null 2>&1; then
		wget -q "$url" -O "$destination" >/dev/null 2>&1 || true
	else
		service_error dependency_missing
		return 1
	fi
	[[ -s "$destination" ]] || { rm -f -- "$destination"; service_error download_failed; return 1; }
	chmod 700 -- "$destination" || { rm -f -- "$destination"; return 1; }
}

# Read-only: units that are currently active and therefore still running the
# previous binary. `show` succeeds even for an unknown/inactive unit, so a
# non-zero exit means the manager could not be queried; that is reported as
# `unknown`, never as absence.
service_update_active_units() {
	local record="$1" unit state
	while IFS= read -r unit; do
		[[ -n "$unit" ]] || continue
		if state="$(service_user_command show --property=ActiveState --value -- "$unit" 2>/dev/null)"; then
			[[ "$state" == active ]] || continue
		else
			printf 'unknown\n'
			continue
		fi
		printf '%s\n' "$unit"
	done < <(jq -r '.units[].unit' -- "$record")
}

service_update_report_restarts() {
	local record="$1" unit unknown=false
	local -a active=()
	while IFS= read -r unit; do
		[[ -n "$unit" ]] || continue
		case "$unit" in
		unknown) unknown=true ;;
		*) active+=("$unit") ;;
		esac
	done < <(service_update_active_units "$record")
	if ((${#active[@]} > 0)); then
		printf '[!] cloudflared was updated; restart these running tunnels to use it:\n'
		printf '    systemctl --user restart %s\n' "${active[@]}"
	fi
	[[ "$unknown" == false ]] || printf '[!] could not query the user manager; restart any running tunnel to use the new cloudflared\n'
}

service_update_cleanup() {
	local rc=$?
	trap - EXIT HUP INT TERM
	[[ -z "${CFTUNNEL_UPDATE_PAYLOADS:-}" || ! -e "$CFTUNNEL_UPDATE_PAYLOADS" ]] || rm -rf -- "$CFTUNNEL_UPDATE_PAYLOADS"
	[[ -z "${CFTUNNEL_UPDATE_WORK:-}" || ! -e "$CFTUNNEL_UPDATE_WORK" ]] || rm -rf -- "$CFTUNNEL_UPDATE_WORK"
	exit "$rc"
}

op_cli_update() {
	[[ $EUID -ne 0 ]] || die "run cli-update as your regular user, never as root or through sudo"
	need jq
	need stat
	need sha256sum
	need mktemp
	command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || die "curl or wget is required to download cloudflared"

	service_resolve_paths >/dev/null || die "could not resolve safe user installation paths; ensure \$HOME and your XDG data/config/state directories are owned by you and not writable by others"

	local record
	record="$(service_install_record_path)" || die "cftunnel is not installed for this user; run ./install.sh first"
	[[ -f "$record" ]] || die "cftunnel is not installed for this user (no ownership record at $record); run ./install.sh first"
	service_install_record_validate "$record" || die "the cftunnel installation record is corrupt; reinstall cftunnel"
	[[ "$(jq -r .dependency.ownership -- "$record")" == managed ]] || \
		die "the cloudflared in use is borrowed from $(jq -r .dependency.path -- "$record"); cli-update only updates a cloudflared copy installed by cftunnel"

	# Clear an interrupted publication before staging anything new.
	service_install_recover || die "a previous installation transaction needs recovery before updating"

	local install_state current
	install_state="$(service_stage_install_directory)" || die "could not prepare the private install state directory"
	current="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '(.artifacts[] | select(.path == $p) | .value) // ""' -- "$record")"

	umask 077
	CFTUNNEL_UPDATE_PAYLOADS="$(mktemp -d "$install_state/payloads.XXXXXX")" || die "could not create the payload directory"
	CFTUNNEL_UPDATE_WORK="$(mktemp -d "$install_state/work.XXXXXX")" || die "could not create the staging directory"
	trap service_update_cleanup EXIT HUP INT TERM

	printf '[+] downloading the latest cloudflared\n'
	service_update_fetch_latest "$CFTUNNEL_UPDATE_WORK/cloudflared" || die "failed to download cloudflared"

	local output dependency bin_hash
	output="$(service_stage_dependency_managed "$CFTUNNEL_UPDATE_WORK/cloudflared" "$CFTUNNEL_UPDATE_PAYLOADS")" || die "the downloaded cloudflared failed validation"
	dependency="$(jq -c .dependency <<< "$output")"
	bin_hash="$(jq -r .artifact.value <<< "$output")"

	if [[ -n "$current" && "$bin_hash" == "$current" ]]; then
		printf '[✓] cloudflared is already the latest managed version\n'
		return 0
	fi

	local candidate
	candidate="$(service_stage_candidate_path)" || die "could not resolve the candidate record path"
	service_stage_candidate "$candidate" "$CFTUNNEL_UPDATE_PAYLOADS" \
		"$(jq -r .install_kind -- "$record")" "$(jq -r .active_target -- "$record")" \
		"$(jq -r .application_version -- "$record")" "$(jq -r .runtime_version -- "$record")" \
		"$dependency" no-link "$bin_hash" >/dev/null || die "could not stage the cloudflared update"

	printf '[+] publishing the cloudflared update\n'
	service_install_publish "$candidate" "$CFTUNNEL_UPDATE_PAYLOADS" || die "failed to publish the cloudflared update"

	printf '[✓] cloudflared updated (%s)\n' "$("$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --version 2>/dev/null | head -1 || printf 'version unknown')"
	service_update_report_restarts "$record"
}
